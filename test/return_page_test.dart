// 退货页（`ReturnPage`）的 widget 测试 —— §BI R2。
//
// 与 `purchase_page_test.dart` 同款：临时库走真实路径（真实建库、真实开原单、
// 真实退货落库）。覆盖两条主路径：
// ① 挂账退货 e2e（数量自动带出累计比例法金额 → 确认对话框 → 落库）；
// ② 拒收（fullReturn 预填全部可退量 → 保存 → 原送货单 cancelled，裁定 2）。
//
// 运行：`flutter test`（本机由用户执行）
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/return_page.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';

void main() {
  useLocalSqlite();

  late Directory box;
  late Db db;
  late RuleEngine engine;
  late QueryDao queries;
  late ProductDao productDao;
  late StockLedgerDao stock;
  late PartyLedgerDao partyLedger;
  late DocumentDao documents;
  late ReturnService returns;
  late String productId;
  late String accountId;
  late String customerId;

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_return_page_');
    db = Db.open(p.join(box.path, 'shensuanzi.db'));
    engine = RuleEngine(db);
    queries = QueryDao(db);
    productDao = ProductDao(db);
    stock = StockLedgerDao(db);
    partyLedger = PartyLedgerDao(db);
    documents = DocumentDao(db);
    returns = ReturnService(engine: engine, queries: queries);

    final int t = DateTime.now().millisecondsSinceEpoch;
    final Product product = Product(
      id: newId(),
      code: 'P001',
      name: '蒙牛纯牛奶',
      unit: '瓶',
      packageUnit: '箱',
      packageSize: 12,
      sellPrice: 250,
      createdAt: t,
      updatedAt: t,
    );
    productDao.insert(product);
    productId = product.id;

    final Account cash = Account(
      id: newId(),
      name: '现金',
      type: AccountType.cash,
      createdAt: t,
      updatedAt: t,
    );
    AccountDao(db).insert(cash);
    accountId = cash.id;

    final Party customer = Party(
      id: newId(),
      name: '客户甲',
      roles: const <PartyRole>[PartyRole.customer],
      createdAt: t,
      updatedAt: t,
    );
    PartyDao(db).insert(customer);
    customerId = customer.id;
  });

  tearDown(() {
    db.close();
    try {
      box.deleteSync(recursive: true);
    } catch (_) {
      // 删不掉不影响结论
    }
  });

  String idOf(String docNo) =>
      db.raw.select('SELECT id FROM documents WHERE doc_no = ?', <Object?>[
            docNo,
          ]).first['id']!
          as String;

  /// 夹具：卖 3 箱（36 瓶 × 派生价，合计 ¥750）给客户甲，全款。
  Document sell3Boxes() {
    final SaleService sales = SaleService(engine: engine, queries: queries);
    final SaleSaved saved = sales.create(
      SaleDraft(
        partyId: customerId,
        partyName: '客户甲',
        date: '2026-10-04',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: productId,
            productName: '蒙牛纯牛奶',
            quantity: '3',
            unitPrice: '250',
            entryUnit: '箱',
            baseUnit: '瓶',
            packageUnit: '箱',
            packageSize: 12,
          ),
        ],
        payments: <SalePaymentDraft>[
          SalePaymentDraft(
            accountId: accountId,
            accountName: '现金',
            amount: '750',
          ),
        ],
      ),
    );
    return documents.findById(idOf(saved.docNo))!;
  }

  int bookQuantity() => stock
      .ofProduct(productId)
      .fold(0, (int sum, StockLedger e) => sum + e.quantity);

  Widget page(
    Document original, {
    bool fullReturn = false,
    ReturnService? serviceOverride,
    void Function(Object error, StackTrace stack)? onStorageFailure,
    double textScale = 1.0,
  }) => MaterialApp(
    // 极窄护栏用：缩放走 `textScaler`（与真实「界面大小 = 超大」同一条路）
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    // ⚠️ 不能拿 ReturnPage 当 home（唯一路由）：保存成功后会 pop 回上一页，
    // pop 完没有底层 Scaffold ⇒ SnackBar 无处安放、找不到「退货单」（§BI·二·补 6）。
    // 垫一个「单据页」占位，与真实 App 的「详情页 → 退货页」结构一致。
    routes: <String, WidgetBuilder>{
      '/': (_) => const Scaffold(body: SizedBox.shrink()),
      '/return': (_) => ReturnPage(
        original: original,
        service: serviceOverride ?? returns,
        fullReturn: fullReturn,
        onStorageFailure: onStorageFailure,
      ),
    },
    initialRoute: '/return',
  );

  testWidgets('整单拒收使用包装数量', (t) async {
    final orig = DeliveryService(engine: engine, queries: queries).create(
      DeliveryDraft(
        partyId: customerId,
        partyName: '合成客户',
        date: '2026-10-01',
        lines: [
          DeliveryLineDraft(
            productId: productId,
            productName: '样品',
            quantity: '3',
            unitPrice: '25',
            entryUnit: '箱',
            baseUnit: '瓶',
            packageUnit: '箱',
            packageSize: 12,
          ),
        ],
      ),
    );
    final doc = documents.findById(idOf(orig.docNo))!;
    await t.pumpWidget(page(doc, fullReturn: true));
    final f = find.byKey(Key('return-qty-$productId'));
    final qty = t.widget<TextField>(f).controller!.text;
    final button = find.byKey(const Key('return-save'));
    await t.scrollUntilVisible(
      button,
      150,
      scrollable: find.byType(Scrollable).first,
    );
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('return-confirm')));
    await t.pumpAndSettle();
    final status = documents.findById(doc.id)!.status;
    expect(qty, '3');
    expect(status, DocStatus.cancelled);
  });
  testWidgets('只填写第二种商品且额度超出', (t) async {
    const id2 = 'qa-second-product';
    final now = DateTime.now().millisecondsSinceEpoch;
    productDao.insert(
      Product(
        id: id2,
        code: 'P-QA2',
        name: '合成商品乙',
        unit: '件',
        sellPrice: 250,
        createdAt: now,
        updatedAt: now,
      ),
    );
    final save = SaleService(engine: engine, queries: queries).create(
      SaleDraft(
        partyId: customerId,
        partyName: '合成客户',
        date: '2026-10-04',
        lines: [
          SaleLineDraft.fromProduct(
            productDao.findById(productId)!,
            quantity: '1',
          ),
          SaleLineDraft.fromProduct(productDao.findById(id2)!, quantity: '1'),
        ],
      ),
    );
    final doc = documents.findById(idOf(save.docNo))!;
    await t.pumpWidget(page(doc));
    final second = returns
        .quotasFor(refDocId: doc.id, returnType: DocType.saleReturn)
        .keys
        .last;
    final field = find.byKey(Key('return-qty-$second'));
    await t.scrollUntilVisible(
      field,
      140,
      scrollable: find.byType(Scrollable).first,
    );
    await t.pumpAndSettle();
    await t.enterText(field, '2');
    await t.pumpAndSettle();
    final button = find.byKey(const Key('return-save'));
    await t.scrollUntilVisible(
      button,
      140,
      scrollable: find.byType(Scrollable).first,
    );
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('return-confirm')));
    await t.pumpAndSettle();
    final error = t.takeException();
    expect(error, isNull);
    expect(
      t.widget<TextField>(field).decoration!.errorText,
      contains('超过可退数量'),
    );
  });

  testWidgets('挂账退货 e2e：数量一填金额自动带出 → 确认对话框 → 落库', (WidgetTester tester) async {
    final Document original = sell3Boxes();

    await tester.pumpWidget(page(original));

    // 配额显示按**最小单位**（瓶），箱换算单独一行说清 ——
    // §BI·二·补 3 回归：曾把瓶数缀「箱」（原量 120 箱），用户被误导填 120
    expect(
      find.textContaining('原量 36 瓶 / 已退 0 瓶 / 可退 36 瓶'),
      findsOneWidget,
      reason: '三个数统一缀最小单位（瓶）',
    );
    expect(
      find.textContaining('退货数量按「箱」填写：1 箱 = 12 瓶，最多可退 3 箱'),
      findsOneWidget,
    );

    // 填数量 ⇒ 金额自动带出（累计比例法：75000 × 12/36 = 25000）
    await tester.enterText(find.byKey(Key('return-qty-$productId')), '1');
    await tester.pumpAndSettle();
    expect(
      (tester
          .widget<TextField>(find.byKey(Key('return-amount-$productId')))
          .controller!
          .text),
      '250.00',
      reason: '金额默认 = 累计比例法（裁定 1：不用派生单价）',
    );
    // 实时换算亮出来：填 1 箱 = 12 瓶（金额与库存口径都以瓶为准）
    expect(find.textContaining('填 1 箱 = 12 瓶'), findsOneWidget);
    // 退款金额自动合计（§BI·二·补 4）：未手改时跟随行金额合计
    expect(
      (tester
          .widget<TextField>(find.byKey(const Key('return-refund-amount')))
          .controller!
          .text),
      '250.00',
      reason: '退款金额 = 行金额合计（只在没手改时自动填）',
    );

    // 保存 → 确认对话框（裁定 4：重大操作必须确认）
    await tester.scrollUntilVisible(
      find.byKey(const Key('return-save')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-save')));
    await tester.pumpAndSettle();
    expect(find.text('确认退货？'), findsOneWidget);
    expect(find.textContaining('¥250.00'), findsWidgets);

    await tester.tap(find.byKey(const Key('return-confirm')));
    await tester.pumpAndSettle();

    // 用户裁定 2026-10-30 ⑤：退货页**不再自己弹提示**，而是把结果交回详情页，
    // 由详情页用服务层算好的方向给一句明确的欠款结论（「客户还欠你 ¥X」）。
    expect(
      find.byType(SnackBar),
      findsNothing,
      reason: '两条提示会打架；结论只能有一条，且必须由拿到结果的那一页给',
    );
    // 落库：销售出库 −36、退货入库 +12 ⇒ 账面 −24
    expect(bookQuantity(), -(36 - 12));
    // 往来：销售**已全款收清**（+750 应收 − 750 收款 = 0），
    // 退货挂账冲减 −250.00 ⇒ 余额 −250.00（负 = 我欠客户）
    expect(partyLedger.balanceOf(customerId), -25000);
  });

  // 2026-12-02（真机复测）：只剩 6 瓶、1 箱 = 12 瓶 ⇒ 用户不该能选「箱」。
  // 判据三条：默认停在瓶 / 箱 chip 点不了 / 有橙色说明。
  testWidgets('剩余不足一整箱 ⇒ 「箱」不可点，并给橙色说明', (WidgetTester tester) async {
    final Document original = sell3Boxes();
    // 先退 30 瓶（原单 36），剩 6 瓶
    returns.create(
      ReturnDraft(
        refDocId: original.id,
        originalDocType: original.docType,
        partyId: original.partyId,
        partyName: '',
        lines: <ReturnLineDraft>[
          ReturnLineDraft(
            productId: productId,
            productName: '蒙牛纯牛奶',
            quantity: '30',
            amount: '625.00',
            entryUnit: '瓶',
            baseUnit: '瓶',
            packageUnit: '箱',
            packageSize: 12,
            originalQuantity: 36,
            originalAmountCents: 75000,
            originalEntryQuantity: 3,
          ),
        ],
        refunds: const <ReturnRefundDraft>[],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ReturnPage(original: original, service: returns),
      ),
    );
    await tester.pumpAndSettle();

    // ① 默认停在「瓶」（箱点不了，别让用户先停在箱上）
    final ChoiceChip baseChip = tester.widget<ChoiceChip>(
      find.byKey(Key('return-unit-base-$productId')),
    );
    expect(baseChip.selected, isTrue);
    // ② 「箱」不可点
    final ChoiceChip pkgChip = tester.widget<ChoiceChip>(
      find.byKey(Key('return-unit-package-$productId')),
    );
    expect(pkgChip.onSelected, isNull, reason: '不足一箱就不该让他点进去填');
    // ③ 有橙色说明（真机复测：这条曾经因为 size 判据依赖当前单位而永不显示）
    expect(
      find.byKey(Key('return-package-blocked-$productId')),
      findsOneWidget,
      reason: '必须当面说清「按瓶退」，不能只把按钮变灰',
    );
    expect(find.textContaining('不足 1 箱'), findsOneWidget, reason: '文案要能看懂');
  });

  // 2026-12-02（真机 P0）：切到「箱」后提示仍按原单单位算 ⇒ 「填 60 箱 = 60 瓶」。
  // 判据用**屏幕上的字**：必须是 720。
  testWidgets('切到「箱」后换算提示按当前单位算（60 箱 = 720 瓶）', (WidgetTester tester) async {
    final Document original = sell3Boxes();
    await tester.pumpWidget(
      MaterialApp(
        home: ReturnPage(original: original, service: returns),
      ),
    );
    await tester.pumpAndSettle();

    // 原单就是按箱录的 ⇒ 默认已在「箱」；先确保选的是箱
    await tester.tap(find.byKey(Key('return-unit-package-$productId')).first);
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(Key('return-qty-$productId')), '60');
    await tester.pumpAndSettle();

    expect(
      find.textContaining('填 60 箱 = 720 瓶'),
      findsOneWidget,
      reason: '60 箱 × 12 瓶 = 720 瓶；提示回 60 就是那个真机 bug',
    );
  });

  testWidgets('保存成功后**把结果交回上一页**（ReturnSaved，不是 void）', (
    WidgetTester tester,
  ) async {
    // 这是 ⑤ 的契约：详情页要拿到退货金额才能算「现在欠多少」。
    // 从前 pop() 不带值，调用方只能猜。
    final Document original = sell3Boxes();
    ReturnSaved? received;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (BuildContext context) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () async {
                  received = await Navigator.of(context).push<ReturnSaved>(
                    MaterialPageRoute<ReturnSaved>(
                      builder: (BuildContext context) =>
                          ReturnPage(original: original, service: returns),
                    ),
                  );
                },
                child: const Text('去退货'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('去退货'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(Key('return-qty-$productId')), '1');
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('return-save')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-confirm')));
    await tester.pumpAndSettle();

    expect(received, isNotNull, reason: '详情页要拿它算「现在欠多少」');
    expect(received!.totalCents, 25000, reason: '1 箱 = ¥250');
    expect(received!.docNo, isNotEmpty);
  });

  testWidgets('已签收但一分未收的送货单 ⇒ **不显示退款输入框**（⑥）', (WidgetTester tester) async {
    // 用户裁定 2026-10-30 ⑥：这是「会造错账」的入口 —— 货送到了、钱没收，
    // 从前照样能填退款金额，提交后生成一张 payment 单，账上凭空多一笔支出。
    final DeliveryService deliveries = DeliveryService(
      engine: engine,
      queries: queries,
    );
    final DeliverySaved saved = deliveries.create(
      DeliveryDraft(
        partyId: customerId,
        partyName: '客户甲',
        date: '2026-10-04',
        lines: <DeliveryLineDraft>[
          DeliveryLineDraft.fromProduct(
            productDao.findById(productId)!,
            quantity: '12',
          ),
        ],
      ),
    );
    final String deliveryId = idOf(saved.docNo);
    deliveries.markDelivered(deliveryId);
    final Document doc = documents.findById(deliveryId)!;
    expect(doc.status, DocStatus.delivered, reason: '夹具前提：已签收');

    await tester.pumpWidget(page(doc));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('return-refund-amount')),
      findsNothing,
      reason: '一分钱没收到，退什么款',
    );
    expect(
      find.byKey(const Key('return-no-refundable')),
      findsOneWidget,
      reason: '不能只是藏起来，要说清「为什么没有」和「以后怎么退」',
    );
    expect(find.textContaining('还没收到过钱'), findsOneWidget);
  });

  testWidgets('钱已经全部退完 ⇒ 说「已经全部退完」，不许说「还没收到过钱」（⑥ UI 二态）', (
    WidgetTester tester,
  ) async {
    // 用户审查 2026-10-30（P2）：可退 = 0 有**两种完全不同的原因** ——
    // 「一分钱没收过」和「收过的钱已经全退完了」。同一句文案会误导：
    // 后者的用户会以为系统把他收到的钱弄丢了。
    final SaleService sales = SaleService(engine: engine, queries: queries);
    final SaleSaved saved = sales.create(
      SaleDraft(
        partyId: customerId,
        partyName: '客户甲',
        date: '2026-10-04',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: productId,
            productName: '蒙牛纯牛奶',
            quantity: '3',
            unitPrice: '250',
            entryUnit: '箱',
            baseUnit: '瓶',
            packageUnit: '箱',
            packageSize: 12,
          ),
        ],
        // 3 箱共 ¥750，只收了 ¥250
        payments: <SalePaymentDraft>[
          SalePaymentDraft(
            accountId: accountId,
            accountName: '现金',
            amount: '250',
          ),
        ],
      ),
    );
    final String saleId = idOf(saved.docNo);

    // 退 1 箱（12 瓶）并立即退 ¥250 ⇒ 收过的钱全退完了，额度归零
    returns.create(
      ReturnDraft(
        refDocId: saleId,
        originalDocType: DocType.sale,
        partyId: customerId,
        partyName: '客户甲',
        lines: <ReturnLineDraft>[
          ReturnLineDraft(
            productId: productId,
            productName: '蒙牛纯牛奶',
            quantity: '12',
            amount: '250.00',
            originalQuantity: 36,
            originalAmountCents: 75000,
          ),
        ],
        refunds: <ReturnRefundDraft>[
          ReturnRefundDraft(
            accountId: accountId,
            accountName: '现金',
            amount: '250',
          ),
        ],
      ),
    );
    expect(returns.refundableCentsOf(saleId), 0, reason: '夹具前提：额度已用光');

    await tester.pumpWidget(page(documents.findById(saleId)!));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('return-no-refundable')), findsOneWidget);
    expect(
      find.textContaining('已经全部退完'),
      findsOneWidget,
      reason: '钱是收到过的，只是退完了 —— 要说清是哪一种',
    );
    expect(
      find.textContaining('还没收到过钱'),
      findsNothing,
      reason: '说成「没收到过」会让用户以为收款记录丢了',
    );
  });

  testWidgets('拒收（fullReturn）：预填全部可退量，保存后原送货单 cancelled', (
    WidgetTester tester,
  ) async {
    final DeliveryService deliveries = DeliveryService(
      engine: engine,
      queries: queries,
    );
    final DeliverySaved signed = deliveries.create(
      DeliveryDraft(
        partyId: customerId,
        partyName: '客户甲',
        date: '2026-10-04',
        lines: <DeliveryLineDraft>[
          DeliveryLineDraft.fromProduct(
            productDao.findById(productId)!,
            quantity: '12',
          ),
        ],
      ),
    );
    final Document deliveryDoc = documents.findById(idOf(signed.docNo))!;
    expect(deliveryDoc.status, DocStatus.inTransit);

    await tester.pumpWidget(page(deliveryDoc, fullReturn: true));

    // 预填全部可退量：数量 12、金额 30.00（¥2.50/瓶 × 12）
    expect(
      (tester
          .widget<TextField>(find.byKey(Key('return-qty-$productId')))
          .controller!
          .text),
      '12',
    );
    expect(
      (tester
          .widget<TextField>(find.byKey(Key('return-amount-$productId')))
          .controller!
          .text),
      '30.00',
    );

    await tester.scrollUntilVisible(
      find.byKey(const Key('return-save')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-confirm')));
    await tester.pumpAndSettle();

    // 裁定 2：拒收收口 —— 原送货单 cancelled（否则在途视图永远算它）
    expect(documents.findById(deliveryDoc.id)!.status, DocStatus.cancelled);
    // 库存：送货 −12、拒收退回 +12 ⇒ 回到发货前的 0
    expect(bookQuantity(), 0);
  });

  testWidgets('选退款账户：下拉选择后页面不炸（回归：build 内查库 ⇒ value/items 不同源）', (
    WidgetTester tester,
  ) async {
    final Document original = sell3Boxes();
    await tester.pumpWidget(page(original));

    // 退款区在保存按钮附近；滚到退款金额框可见
    await tester.scrollUntilVisible(
      find.byKey(const Key('return-refund-amount')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    // 展开下拉 → 选「现金」（菜单在 overlay 顶层 ⇒ .last）
    await tester.tap(find.byType(DropdownButton<Account>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('现金').last);
    await tester.pumpAndSettle();

    // 回归断言（真机踩过 2026-10-04）：旧代码在 build 里调 activeAccounts()，
    // 每次重建查库产出新 Account 实例 ⇒ 选中的旧实例在 items 里匹配不上 ⇒
    // DropdownButton 断言炸、整页卡死。修复后账户列表在 initState 查一次，
    // value 与 items 永远同源。
    final DropdownButton<Account> dropdown = tester
        .widget<DropdownButton<Account>>(find.byType(DropdownButton<Account>));
    expect(dropdown.value, isNotNull, reason: '已选中「现金」');
    expect(
      dropdown.items!.where(
        (DropdownMenuItem<Account> item) => item.value == dropdown.value,
      ),
      hasLength(1),
      reason: 'value 必须能在 items 里恰好匹配一次（对象同一性）',
    );
    expect(tester.takeException(), isNull);
  });

  // ===== #23（2026-10-17 裁定甲）：业务拒绝的 UI 出口（RuleRejected 分支）=====
  //
  // 顺序钉（裁定⑤）：`on RuleRejected` 必须在通用 catch **之前**——
  // 若被挪到后面，本用例会看到「请再试一次」而红。
  testWidgets('#23：规则拒绝 ⇒ SnackBar 显示 reason（非「请再试一次」）、不走 storage 通道、草稿保留', (
    WidgetTester tester,
  ) async {
    final Document original = sell3Boxes();
    final List<Object> storageLogged = <Object>[];

    await tester.pumpWidget(
      page(
        original,
        serviceOverride: _RuleRejectingService(
          engine: engine,
          queries: queries,
        ),
        onStorageFailure: (Object error, StackTrace stack) =>
            storageLogged.add(error),
      ),
    );
    await tester.pumpAndSettle();

    // 填一个合法数量再保存（走到服务层才被拒）；保存有确认对话框（裁定 4）
    await tester.enterText(find.byKey(Key('return-qty-$productId')), '1');
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const Key('return-save')),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-save')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('return-confirm')));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('测试拒绝：本次退货超出了原单数量'),
      findsOneWidget,
      reason: '#23：业务拒绝显示规则层文案（写「怎么办」）',
    );
    expect(
      find.textContaining('请再试一次'),
      findsNothing,
      reason: '#23 的洞：通用 catch 的「请再试一次」对业务拒绝是死路',
    );
    expect(storageLogged, isEmpty, reason: '业务拒绝不是内部错误 ⇒ 不走 onStorageFailure');
    // 草稿保留：页面还开着（没 pop），已填的数量还在
    expect(find.byKey(const Key('return-save')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(Key('return-qty-$productId')))
          .controller!
          .text,
      '1',
      reason: '#23：业务拒绝后草稿保留（改完能直接再交）',
    );
  });
  // 附录 B（`docs/ui-review-2026-10-21.md`）：退货页 原先**没有**大字号断言。
  // 批 3 第 18 条：尺寸改造的机械护栏 —— 先立护栏再动尺寸。
  testWidgets('大字号（2.0）：退货页不溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final Document original = sell3Boxes();
    await tester.pumpWidget(page(original));
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '退货页在 2.0 档下溢出（附录 B 点名的结构：固定宽度 / 固定断点 / 顶部 Row）',
    );
  });

  // ------------------------------------------------------------ 极窄窗口护栏（2026-11-18）
  //
  // 与销售页 `F18-4` 同款。退货页只有两块（退货明细 / 退款），但
  // 「可退 36 瓶 / 已退 0 瓶」这类**一长串不可断行的数**在 108 宽 + 2 倍字号下最容易炸。
  group('极窄窗口（内容区 108）+ 超大字号', () {
    testWidgets('整页不许有 RenderFlex 溢出', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(108, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(page(sell3Boxes(), textScale: 2.0));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: '108 宽 + 2 倍字号');

      final Finder list = find.byType(Scrollable).first;
      for (int i = 0; i < 12; i++) {
        await tester.drag(list, const Offset(0, -260));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '滚到第 $i 屏时溢出');
      }
    });
  });
}

/// #23 测试桩：保存时恒抛 `RuleRejected`（业务拒绝）—— 钉 UI 的
/// 「`on RuleRejected` 分支在通用 catch **之前**」这一顺序（裁定⑤）：
/// 若分支被挪到通用 catch 之后，本测试会看到「请再试一次」而红。
class _RuleRejectingService extends ReturnService {
  _RuleRejectingService({required super.engine, required super.queries});

  @override
  ReturnSaved create(ReturnDraft draft, {int? now}) =>
      throw const RuleRejected('测试拒绝：本次退货超出了原单数量，请改小');
}

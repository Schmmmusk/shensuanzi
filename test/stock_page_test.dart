// 库存查询页（`StockPage`）的 widget 测试。
//
// 覆盖：三档颜色语义（负红 / 低橙 / 正常无色，§AA AA-3）/ 在店可售主列 /
// 排序（在店可售降序，遗漏 4）/ 零流水隐藏与「显示全部」开关（遗漏 5）/
// 成本（均价）列的 tooltip（AA-4）/ 导出按钮（§AF：含停用、在途、单位）。
//
// ⚠️ 必须 `useLocalSqlite()`（§N）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/document_detail_page.dart';
import 'package:shensuanzi/src/ui/opening_stock_page.dart';
import 'package:shensuanzi/src/ui/stock_flow_page.dart';
import 'package:shensuanzi/src/ui/stock_page.dart';
import 'package:shensuanzi/src/ui/wide_table.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';

import 'support/fake_export.dart';

void main() {
  useLocalSqlite();

  /// 统一的"搭页面"入口（2026-12-03，提案 66 阶段 2 引入）。
  ///
  /// 宽屏（≥ 720）走表格、窄屏走卡片；本文件原有用例都在测**卡片**语义，
  /// 而默认窗口 800×600 会落进表格分支 ⇒ 统一给窄窗口 600×1600。
  /// 高度给足，否则列表懒加载不 build 首屏之外的行，`find.text` 会扑空。
  Future<void> pumpPage(
    WidgetTester tester,
    Widget page, {
    double width = 600,
    double height = 1600,
  }) async {
    await tester.binding.setSurfaceSize(Size(width, height));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(page);
    await tester.pumpAndSettle();
  }

  late Directory box;
  late Db db;
  late ProductService products;
  late QueryDao queries;
  late PurchaseService purchases;
  late SaleService sales;
  late String productId;
  late String accountId;

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_stock_page_');
    db = Db.open(p.join(box.path, 'shensuanzi.db'));
    products = ProductService(db);
    queries = QueryDao(db);
    purchases = PurchaseService(engine: RuleEngine(db), queries: queries);
    sales = SaleService(engine: RuleEngine(db), queries: queries);

    final int t = 1700000000000;
    final Product product = Product(
      id: newId(),
      code: 'P0001',
      name: '红富士苹果',
      safetyStock: 5,
      createdAt: t,
      updatedAt: t,
    );
    ProductDao(db).insert(product);
    productId = product.id;

    final Account account = Account(
      id: newId(),
      name: '现金',
      type: AccountType.cash,
      createdAt: t,
      updatedAt: t,
    );
    AccountDao(db).insert(account);
    accountId = account.id;

    PartyDao(db).insert(
      Party(
        id: newId(),
        name: '王老板',
        roles: const <PartyRole>[PartyRole.supplier],
        createdAt: t,
        updatedAt: t,
      ),
    );
    PartyDao(db).insert(
      Party(
        id: newId(),
        name: '李姐',
        roles: const <PartyRole>[PartyRole.customer],
        createdAt: t,
        updatedAt: t,
      ),
    );
  });

  tearDown(() {
    db.close();
    try {
      box.deleteSync(recursive: true);
    } catch (_) {
      // 删不掉不影响结论
    }
  });

  /// 采购 [qty] 件（3.50 进），立即付款
  void buy(int qty) {
    purchases.create(
      PurchaseDraft(
        date: '2026-09-28',
        lines: <PurchaseLineDraft>[
          PurchaseLineDraft(
            productId: productId,
            productName: '红富士苹果',
            quantity: '$qty',
            unitPrice: '3.50',
          ),
        ],
        payments: <PurchasePaymentDraft>[
          PurchasePaymentDraft(
            accountId: accountId,
            amount: Money.format(qty * 350),
          ),
        ],
      ),
      now: 1700000000000,
    );
  }

  /// 卖给「李姐」（散客也要结清，统一走客户）
  /// 卖出 [qty] 件（4.00 出），立即收款
  void sell(int qty) {
    final String customerId = PartyDao(
      db,
    ).findAll(role: PartyRole.customer).first.id;
    sales.create(
      SaleDraft(
        partyId: customerId,
        date: '2026-09-28',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: productId,
            productName: '红富士苹果',
            quantity: '$qty',
            unitPrice: '4.00',
          ),
        ],
        payments: <SalePaymentDraft>[
          SalePaymentDraft(
            accountId: accountId,
            amount: Money.format(qty * 400),
          ),
        ],
      ),
      now: 1700000000000,
    );
  }

  Widget page({
    ExportSink? exports,
    StockDelta? stockDelta,
    PendingMarks? pendingMarks,
    StockLedgerDao? stockFlow,
    SettlementService? settlements,
    DeliveryService? deliveries,
    MasterDataSink? masterDataSink,
    DocumentSink? documentSink,
    bool canCreateProducts = false,
    bool mobileShell = false,
    String? dbPath,
  }) => MaterialApp(
    home: Scaffold(
      body: StockPage(
        engine: RuleEngine(db),
        products: products,
        queries: queries,
        exports: exports,
        stockDelta: stockDelta,
        // F17-b T7：期初待同步（`createMasterData.opening_quantity`）
        pendingMarks: pendingMarks,
        // #27 批 2：商品流水 + 新建商品补充入口（手机壳 = 镜像实例化，
        // 测试里主库/镜像同库模拟「同源接线」）
        stockFlow: stockFlow,
        settlements: settlements,
        // 2026-11-11（第六次真机）：流水 → 送货单详情 → 签收要用它
        deliveries: deliveries,
        masterDataSink: masterDataSink,
        documentSink: documentSink,
        canCreateProducts: canCreateProducts,
        mobileShell: mobileShell,
        dbPath: dbPath,
      ),
    ),
  );

  /// 一条入队条目（payload = createDocument wire 形状）。
  ///
  /// [docType] 决定库存影响方向（`stock_delta.dart:52` 的符号表）：
  /// `sale` / `delivery` / `purchase_return` 记 −，`purchase` / `sale_return` 记 +。
  /// F17-b 的 T6 需要**同时**存在两种方向，所以这个助手要能造任意单据类型。
  void enqueueDoc(String id, String productId, int quantity, String docType) {
    SyncQueueDao(db).enqueue(
      SyncQueueEntry(
        id: id,
        entity: Schema.documents,
        entityId: 'd-$id',
        operation: SyncOpType.createDocument,
        payload: <String, Object?>{
          'document': <String, Object?>{
            'id': 'd-$id',
            'doc_no': '${Document.pendingDocNoPrefix}$id',
            'doc_type': docType,
            'status': 'confirmed',
            'occurred_at': 1700000000000,
          },
          'lines': <Object?>[
            <String, Object?>{
              'id': 'l-$id',
              'document_id': 'd-$id',
              'product_id': productId,
              'quantity': quantity,
              'unit_price': 500,
              'amount': quantity * 500,
            },
          ],
        },
        createdAt: 1700000000000,
      ),
    );
  }

  /// 一条「卖出 [quantity] 件」的入队条目
  void enqueueSale(String id, String productId, int quantity) =>
      enqueueDoc(id, productId, quantity, 'sale');

  testWidgets('M14：**只有本地未同步影响**的商品，默认列表里也要看得到', (WidgetTester tester) async {
    // 手机端场景：刚在手机上卖了 1 件，权威账面仍是 0（还没推给电脑）
    final Product onlyLocal = Product(
      id: 'p-only-local',
      code: 'P9999',
      name: '只在手机上卖过的货',
      costPrice: 300,
      sellPrice: 500,
      createdAt: 1700000000000,
      updatedAt: 1700000000000,
    );
    ProductDao(db).insert(onlyLocal);
    enqueueSale('q-m14', onlyLocal.id, 1);

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    // M14（2026-10-08）：本地那一笔也是流水 —— 只按权威过滤会把它**藏起来**，
    // 负库存风险反而看不见（报告实测：勾「显示全部」才看得到「估算 −1」）
    expect(
      find.text('只在手机上卖过的货'),
      findsOneWidget,
      reason: '默认列表必须含「只有本地未同步影响」的商品',
    );
  });

  // F17（2026-10-25 复跑）：断网开了 1 袋大米，进库存页大米还是 1、账面 1、
  // 在途 0，**没有任何「≈ 估算」标注** —— 用户以为还有货。
  // 这条把复跑现场搬进测试：账面 1 + 离线卖 1 ⇒ 必须显示「≈ 台账 1 + 未同步 -1 = 0」。
  testWidgets('F17：离线单必须影响库存显示（≈ 台账 + 未同步）', (WidgetTester tester) async {
    buy(1); // 账面 1
    enqueueSale('q-f17', productId, 1); // 离线卖了 1，还没推给电脑

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('≈ 台账 1 + 未同步 -1'),
      findsOneWidget,
      reason: 'F17：离线单必须体现在库存上，否则用户以为还有 1 件',
    );
    // ⚠️ `_signed(0)` 输出 `+0` 而不是 `0` —— 断言必须照实现写
    expect(
      find.textContaining('= +0'),
      findsOneWidget,
      reason: '合计 = 台账 1 + 未同步 -1 = 0（显示为 +0）',
    );
  });

  // ------------------------------------------- F17-b（裁定「甲」，2026-10-26）
  //
  // 手机壳的行内**大字**改成 `账面 + 未同步 − 在途`（`effectiveInStoreOf`），
  // 有未同步（或期初未同步）时带 `≈`。三处消费者必须同口径：大字 / 判定 / 排序，
  // 外加叠加行的算式 —— 少一处就自相矛盾（用户 `docs/reply.md` 的原话：
  // 「这四处如果不统一步伐，用户会觉得软件彻底疯了」）。

  /// 行内大字原文（按 Key 取 —— 两个商品显示同一个数时按文本找不到）
  String bigNumberOf(WidgetTester tester, String id) =>
      tester.widget<Text>(find.byKey(Key('stock-instore-$id'))).data!;

  testWidgets('F17-b T1：手机壳大字 = 账面 + 未同步 − 在途，并带 ≈', (
    WidgetTester tester,
  ) async {
    buy(5); // 账面 5
    enqueueSale('q-t1', productId, 2); // 离线卖 2

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      bigNumberOf(tester, productId),
      '≈ 3',
      reason: '5 + (-2) - 0 = 3，且是估算 ⇒ 必须带 ≈',
    );
    expect(
      find.text('账面 5 · 在途 0'),
      findsOneWidget,
      reason: '小字仍是权威原值 —— 它是"这个数怎么来的"的依据',
    );
  });

  testWidgets('F17-b T2：桌面（stockDelta 为 null）零回归 —— 大字 5、不带 ≈', (
    WidgetTester tester,
  ) async {
    buy(5);
    enqueueSale('q-t2', productId, 2); // 桌面上本不该有队列；造一条证明它不被看见

    await pumpPage(tester, page()); // 不传 stockDelta = 桌面
    await tester.pumpAndSettle();

    expect(
      bigNumberOf(tester, productId),
      '5',
      reason: '桌面 unsynced 恒 0 ⇒ 与旧口径 book - inTransit 逐字相同',
    );
    expect(find.textContaining('≈'), findsNothing, reason: '桌面不显示任何估算标记');
  });

  testWidgets('F17-b T3：低库存判定跟**合计**走（账面 6、安全 5、离线卖 2）', (
    WidgetTester tester,
  ) async {
    buy(6);
    enqueueSale('q-t3', productId, 2);

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(bigNumberOf(tester, productId), '≈ 4');
    expect(
      find.text('低于安全库存 5，该补货了'),
      findsOneWidget,
      reason: '只改大字不改判定 ⇒ 大字 4 却仍是黑色、不报补货',
    );
  });

  testWidgets('F17-b T4：排序跟**合计**走（卖光的 A 排到 B 后面）', (
    WidgetTester tester,
  ) async {
    // A = 红富士：账面 10，离线卖光 10 ⇒ 合计 0
    buy(10);
    enqueueSale('q-t4a', productId, 10);
    // B = 另一件：账面 0，但离线进了 1 件 ⇒ 合计 1
    final Product other = Product(
      id: 'p-t4-other',
      code: 'P0002',
      name: '离线进的那件货',
      costPrice: 300,
      sellPrice: 500,
      createdAt: 1700000000000,
      updatedAt: 1700000000000,
    );
    ProductDao(db).insert(other);
    enqueueDoc('q-t4b', other.id, 1, 'purchase');

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(bigNumberOf(tester, productId), '≈ 0');
    expect(bigNumberOf(tester, other.id), '≈ 1');
    expect(
      tester.getTopLeft(find.byKey(Key('stock-instore-${other.id}'))).dy,
      lessThan(
        tester.getTopLeft(find.byKey(Key('stock-instore-$productId'))).dy,
      ),
      reason: '合计 1 的 B 必须排在合计 0 的 A 前面（只改大字不改排序就会反过来）',
    );
  });

  testWidgets('F17-b T5：叠加行算式含「− 在途」，且合计 = 大字', (WidgetTester tester) async {
    buy(5); // 账面 5
    // 送货 2 件（未签收 ⇒ 在途 2；RULE-003 创建即扣账面 ⇒ 账面 3）
    final String customerId = PartyDao(
      db,
    ).findAll(role: PartyRole.customer).first.id;
    DeliveryService(engine: RuleEngine(db), queries: queries).create(
      DeliveryDraft(
        partyId: customerId,
        date: '2026-10-26',
        lines: <DeliveryLineDraft>[
          DeliveryLineDraft(
            productId: productId,
            productName: '红富士苹果',
            quantity: '2',
            unitPrice: '4.00',
          ),
        ],
      ),
      now: 1700000000000,
    );
    enqueueSale('q-t5', productId, 1); // 离线再卖 1

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    // 账面 3、未同步 −1、在途 2 ⇒ 3 − 1 − 2 = 0
    expect(bigNumberOf(tester, productId), '≈ 0');
    expect(
      find.textContaining('≈ 台账 3 + 未同步 -1 − 在途 2 = +0'),
      findsOneWidget,
      reason: '旧文案漏了「− 在途」⇒ 大字 0、算式算 2，同一行两个数对不上',
    );
  });

  testWidgets('F17-b T6：多条队列条目（卖 1 + 进 5）能正确叠加', (WidgetTester tester) async {
    buy(10); // 账面 10
    enqueueSale('q-t6a', productId, 1); // −1
    enqueueDoc('q-t6b', productId, 5, 'purchase'); // +5

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      bigNumberOf(tester, productId),
      '≈ 14',
      reason: '10 + (-1 + 5) - 0 = 14 —— 两个方向必须相加，不是只取最后一个',
    );
    expect(
      find.textContaining('未同步 +4'),
      findsOneWidget,
      reason: '−1 与 +5 合并成 +4',
    );
  });

  testWidgets('F17-b T7：期初未同步（unsynced 仍为 0）也要带 ≈ + 说明', (
    WidgetTester tester,
  ) async {
    buy(5);
    // 手机「新建商品」带当前库存 ⇒ `createMasterData` + `opening_quantity`。
    // ⚠️ 它的 `doc_type` 不是单据，`StockDelta.deltaOf` 直接返回 {} ⇒
    // `unsynced == 0`，但那 10 件**确实没进这个数字**（stocktake 的差额
    // 客户端算不出，见 `stock_delta.dart:39`）。
    SyncQueueDao(db).enqueue(
      SyncQueueEntry(
        id: 'q-t7',
        entity: Schema.products,
        entityId: productId,
        operation: SyncOpType.createMasterData,
        payload: <String, Object?>{'opening_quantity': 10},
        createdAt: 1700000000000,
      ),
    );

    await pumpPage(
      tester,
      page(
        stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
        pendingMarks: PendingMarks(SyncQueueDao(db)),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      bigNumberOf(tester, productId),
      '≈ 5',
      reason: '数字不变（算不出），但**必须**标成估算 —— 否则用户问「我录的期初去哪了」',
    );
    expect(
      find.byTooltip('期初录入还没传到电脑，这个数字还不含期初的 10（件）。'),
      findsOneWidget,
      reason: '估算态要说清缺的是什么（点一下才显示，不占版面）',
    );
    expect(
      find.byKey(Key('opening-pending-$productId')),
      findsOneWidget,
      reason: '原有那条「期初 N（件）待同步」提示照旧',
    );
  });

  testWidgets('空库给「怎么办」：两段式空态（§AD-6）+ 首次入口文案（遗漏 2）', (
    WidgetTester tester,
  ) async {
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(find.text('还没有库存记录'), findsOneWidget);
    expect(find.textContaining('店里已经有货'), findsOneWidget);
    expect(find.textContaining('以后新进的货'), findsOneWidget);
    // 首次（无任何流水）→「录入现有货物」；有流水后同位置变「重新清点」
    expect(find.text('录入现有货物'), findsOneWidget);
    expect(find.text('重新清点'), findsNothing);
  });

  testWidgets('入口文案切换：有流水后变「重新清点」（§AD 遗漏 2）', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page(), width: 1916, height: 790);
    await tester.pumpAndSettle();

    expect(find.text('重新清点'), findsOneWidget);
    expect(find.text('录入现有货物'), findsNothing, reason: '用户录过之后看到同一文案会以为没录上');
  });

  testWidgets('期初录入过 → 成本列「待校准」而不是 ¥0.00（§AD 遗漏 1）', (
    WidgetTester tester,
  ) async {
    StocktakeService(engine: RuleEngine(db), queries: queries).create(
      StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(
            productId: productId,
            productName: '红富士苹果',
            quantity: '8',
          ),
        ],
      ),
      now: 1700000000000,
    );
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(find.text('待校准'), findsOneWidget);
    expect(find.text('¥ 0.00'), findsNothing, reason: '成本 0 ≠ 没有成本口径');

    // 之后采购 3 件（3.50）→ 成本校准为 10.50，恢复正常金额显示
    buy(3);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.text('待校准'), findsNothing);
    // ③乙：主数字是**均价**（10.50 ÷ 11 件 ≈ 0.95），总额降为小字
    expect(find.text('¥ 0.95'), findsOneWidget);
    expect(find.text('共 ¥ 10.50'), findsOneWidget);
  });

  testWidgets('采购 10 件 → 在店可售 10（主列）；账面 10；成本（均价）出现', (
    WidgetTester tester,
  ) async {
    buy(10);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(find.text('10'), findsOneWidget, reason: '在店可售主列');
    expect(find.text('账面 10 · 在途 0'), findsOneWidget);
    expect(find.textContaining('成本（均价）'), findsOneWidget);
    // ③乙（用户裁定，业务审查 §4.2）：主数字是**均价**（35.00 ÷ 10 = 3.50）——
    // 旧显示把**总额** ¥35.00 当均价，用户会以为「一件成本 35 元」而错定价；
    // 总额不丢，降为小字补充。
    expect(
      find.text('¥ 3.50'),
      findsOneWidget,
      reason: '主数字必须是均价 —— 用户关心「一件多少钱」',
    );
    expect(find.text('共 ¥ 35.00'), findsOneWidget, reason: '总额作小字补充，不丢信息');
  });

  // Q5 点击区（`docs/proposals/P2两项-对比度与点击区-方案.md`，用户裁定 ③甲）：
  // 「成本（均价）+ ⓘ」这一行原先只有约 22px 高（14px 图标 + 1.6 行高），
  // 低于 `ui_principles.md` §二「按钮最小点击区 44×44」。Tooltip 是 tap 触发，
  // 点不中就等于「口径说明不存在」。
  testWidgets('Q5 点击区：成本口径 ⓘ 行 ≥ 44 高', (WidgetTester tester) async {
    buy(10);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    final Size size = tester.getSize(find.byKey(const Key('stock-cost-info')));
    expect(
      size.height,
      greaterThanOrEqualTo(44),
      reason: 'ⓘ 点击区高 ${size.height}px < 44',
    );
  });

  testWidgets('三档颜色：卖到低于安全库存 → 橙提示；超卖 → 红提示', (WidgetTester tester) async {
    buy(10); // 安全库存 5
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // 卖 6 件 → 在店可售 4 ≤ 安全库存 5 → 橙「低于安全库存 5」
    sell(6);
    // ⚠️ 页面只在 build 时读库 —— 测试里改了数据要**重新挂载**才会看到
    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.textContaining('低于安全库存 5'), findsOneWidget);

    // 再卖 5 件 → 在店可售 -1 → 红「已超卖」（橙色提示消失）
    sell(5);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.textContaining('已超卖'), findsOneWidget);
    expect(find.textContaining('低于安全库存'), findsNothing);
  });

  testWidgets('零流水商品默认隐藏，「显示全部」后出现（遗漏 5）', (WidgetTester tester) async {
    // 再建一个没流水的商品
    final int t = 1700000000000;
    ProductDao(db).insert(
      Product(
        id: newId(),
        code: 'P0002',
        name: '没进过货的商品',
        createdAt: t,
        updatedAt: t,
      ),
    );

    buy(3);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // 2026-11-01（用户裁定 A1）：压货榜搬到库存页顶部后，
    // 同一个商品名会**出现两次**（榜上一行 + 列表一行）——
    // 这里只关心「它出现了」，不关心出现几次。
    expect(find.text('红富士苹果'), findsAtLeastNWidgets(1));
    expect(find.text('没进过货的商品'), findsNothing);
    expect(find.textContaining('已隐藏 1 个'), findsOneWidget);

    await tester.tap(find.text('显示全部（含没进过货的商品）'));
    await tester.pumpAndSettle();
    expect(find.text('没进过货的商品'), findsOneWidget);
  });

  // ---------------------------------------------------------------- 导出（§AF）

  testWidgets('导出按钮：列含单位与在途、**含停用**、行口径与页面一致（AF-9 / AF-12）', (
    WidgetTester tester,
  ) async {
    buy(10);
    // 再造一件**停用但有库存**的商品：页面上看不到，但导出的账里不能少。
    // ⚠️ 走真实路径（建档 → 采购入库 → 停用），不手插流水 ——
    // 手插会绕开外键与不变量，测出来的东西不算数
    final int t = 1700000000000;
    ProductDao(db).insert(
      Product(
        id: 'p-stopped',
        code: 'P0002',
        name: '停用但有货',
        unit: '箱',
        createdAt: t,
        updatedAt: t,
      ),
    );
    purchases.create(
      PurchaseDraft(
        date: '2026-09-28',
        lines: <PurchaseLineDraft>[
          PurchaseLineDraft(
            productId: 'p-stopped',
            productName: '停用但有货',
            quantity: '4',
            unitPrice: '1.00',
          ),
        ],
        payments: <PurchasePaymentDraft>[
          PurchasePaymentDraft(accountId: accountId, amount: '4.00'),
        ],
      ),
      now: 1700000000000,
    );
    products.setActive('p-stopped', false, now: 1700000000000);

    final FakeExport fake = FakeExport();
    await pumpPage(tester, page(exports: fake));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('export-stock')), findsOneWidget);
    expect(find.text('导出库存'), findsOneWidget);

    await tester.tap(find.byKey(const Key('export-stock')));
    await tester.pumpAndSettle();

    expect(fake.calls, 1);
    final ExportTable table = fake.last;
    expect(table.label, '库存');
    expect(table.header, <String>[
      '编码',
      '商品',
      '条码',
      '单位',
      '库存数量',
      '在途',
      '在店可售',
      '库存成本',
      '状态',
    ]);
    expect(
      table.rows.map((List<String> row) => row[1]).toList(),
      containsAll(<String>['红富士苹果', '停用但有货']),
      reason: 'AF-12：停用但有库存的行也要在导出里（会计对得上账）',
    );
    expect(table.rows.every((List<String> row) => row.length == 9), isTrue);
    expect(
      table.rows.any((List<String> row) => row.contains('停用')),
      isTrue,
      reason: '含停用的行要能一眼看出来',
    );
  });

  // ===== #27 批 2（2026-10-17 裁定）：商品流水页 + 行入口 + 新建商品补充入口 =====

  testWidgets('#27：桌面点商品行打开流水页（±数量 + 成本列 + 行跳详情 + 导出）', (
    WidgetTester tester,
  ) async {
    buy(10);
    sell(3);
    await pumpPage(
      tester,
      page(
        stockFlow: StockLedgerDao(db), // 桌面 = 主库实例化
        settlements: SettlementService(db: db, engine: RuleEngine(db)),
        // ⚠️ 2026-11-11（第六次真机）：**必须传** —— 漏了这条，
        // 从流水点进送货单详情时「签收」按钮会变成一句
        // 「签收入口暂时用不了（数据还没就绪）」的灰字。
        deliveries: DeliveryService(engine: RuleEngine(db), queries: queries),
        exports: FakeExport(),
      ),
    );
    await tester.pumpAndSettle();

    // 行 tap = 打开本商品的流水页
    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    expect(find.byType(StockFlowPage), findsOneWidget);
    expect(find.text('红富士苹果 的流水'), findsOneWidget);
    expect(find.text('10'), findsOneWidget, reason: '入库 = 正');
    expect(find.text('-3'), findsOneWidget, reason: '出库 = 负');
    // F7（2026-10-26 复跑）：宽窗的成本列从前是**裸数字** `¥35.00`，
    // 夹在「数量 ±10」和「日期」之间，看不出它是什么（窄窗那边早就有
    // 「成本 ¥…（每件 ¥…）」）。⇒ 桌面宽窗补上「成本」前缀。
    expect(
      find.text('成本 ¥35.00'),
      findsOneWidget,
      reason: '桌面显示成本（10 × 3.50），且必须说清这是成本',
    );
    expect(find.byKey(const Key('export-stock-flow')), findsOneWidget);

    // 流水行 tap ⇒ 跳单据详情
    final String docId = StockLedgerDao(
      db,
    ).ofProductReadable(productId).first.documentId;
    await tester.tap(find.byKey(Key('stock-flow-row-$docId')));
    await tester.pumpAndSettle();
    expect(find.byType(DocumentDetailPage), findsOneWidget);

    // ⚠️ 回归护栏（2026-11-11 第六次真机，截图见
    // `tool/testResult/第六次真机测试/送货页面问题.png`）：
    // `stock_page.dart` 构造 `DocumentDetailPage` 时**漏传过 `deliveries`**，
    // 于是送货单详情里只剩一句「签收入口暂时用不了（数据还没就绪）」。
    // 同款构造点共 4 处，只有这一处漏 —— 反向灵敏度：把 `deliveries:` 删掉即红。
    final DocumentDetailPage detail = tester.widget<DocumentDetailPage>(
      find.byType(DocumentDetailPage),
    );
    expect(detail.deliveries, isNotNull, reason: '从库存流水进详情也必须带上签收服务，否则送货单没法签收');
    expect(find.textContaining('签收入口暂时用不了'), findsNothing);
  });

  testWidgets('#27：手机壳流水页 —— 镜像可读（非空）、无成本列、行不可点', (WidgetTester tester) async {
    buy(6);
    await pumpPage(
      tester,
      page(
        mobileShell: true,
        // 手机壳 = 镜像实例化（测试同库模拟同源接线）—— 裁定②的「非空」断言：
        // 打开即至少一条流水，防「误接主库查不到数据」的坑
        stockFlow: StockLedgerDao(db),
        masterDataSink: QueueMasterSink(mirror: db, queue: SyncQueueDao(db)),
        canCreateProducts: true,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    expect(find.byType(StockFlowPage), findsOneWidget);
    expect(find.text('6'), findsOneWidget, reason: '「至少能读到一条」—— 裁定②的点');
    expect(find.textContaining('成本只在电脑上显示'), findsOneWidget);
    expect(find.textContaining('每件'), findsNothing, reason: '手机不显示成本');
    // 行不可点：点了仍在流水页（无详情页可跳）
    final String docId = StockLedgerDao(
      db,
    ).ofProductReadable(productId).first.documentId;
    await tester.tap(find.byKey(Key('stock-flow-row-$docId')));
    await tester.pumpAndSettle();
    expect(find.byType(StockFlowPage), findsOneWidget);
    expect(find.byType(DocumentDetailPage), findsNothing);
  });

  // 2026-10-20（§CV·七十八，用户要求）：手机上「重新清点 / 录入现有货物」
  // 以前是引导（裁定说客户端算不出盘点 delta）—— 现在**清点单走单据队列**，
  // 差额由主机算 ⇒ 直接开页面，不再引导。
  testWidgets('#78：手机「重新清点」⇒ 进期初页（不再弹「这一步在电脑上做」）', (WidgetTester tester) async {
    buy(6); // 有流水 ⇒ 按钮文案是「重新清点」
    final QueueSink sink = QueueSink(
      queue: SyncQueueDao(db),
      clock: () => 1700000000000,
    );

    await pumpPage(
      tester,
      page(
        mobileShell: true,
        documentSink: sink,
        masterDataSink: QueueMasterSink(mirror: db, queue: SyncQueueDao(db)),
        canCreateProducts: true,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('重新清点'));
    await tester.pumpAndSettle();

    expect(find.text('这一步在电脑上做'), findsNothing, reason: '不再引导');
    expect(
      find.text('录入现有货物'),
      findsNothing,
      reason: '二次进来是「重新清点」语义 —— 页面标题不打首次文案',
    );
    expect(find.byType(OpeningStockPage), findsOneWidget);
  });

  // 2026-10-21（§CV·八十 Q1）：与往来流水同一组判据 —— 字号真的生效 + 2.0 不溢出。
  testWidgets('#64③ 商品流水页不许把 2.0 夹到 1.15；2.0 下不溢出', (
    WidgetTester tester,
  ) async {
    buy(6);
    Future<double> quantityHeight(double scale) async {
      // 每次从**空树**重建（否则 Navigator 留着上一次 push 的流水页）
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(400, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          builder: (BuildContext context, Widget? child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: StockPage(
              engine: RuleEngine(db),
              products: products,
              queries: queries,
              stockFlow: StockLedgerDao(db),
              mobileShell: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // 压货榜（页面顶部）里也有这个名字，`.first` 会点到榜上那一行（不可点）
      await tester.tap(find.textContaining('红富士').last);
      await tester.pumpAndSettle();
      expect(find.byType(StockFlowPage), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$scale× 下流水页溢出');
      // 量流水页里「单号 · 日期」那一行的字号效果
      return tester.getSize(find.textContaining(' · 2026').first).height;
    }

    final double h1 = await quantityHeight(1.0);
    final double h2 = await quantityHeight(2.0);
    expect(
      h2 / h1,
      greaterThan(1.6),
      reason: '字号被夹到 1.15（比值≈1.15）—— 用户选的 2.0 必须真的生效',
    );
  });

  testWidgets('#27：新建商品补充入口 —— 手机壳在场、桌面缺省不在', (WidgetTester tester) async {
    await pumpPage(
      tester,
      page(
        mobileShell: true,
        masterDataSink: QueueMasterSink(mirror: db, queue: SyncQueueDao(db)),
        canCreateProducts: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stock-create-product')), findsOneWidget);

    // 桌面缺省（无 sink / 非手机壳）⇒ 不在场（桌面建档在「商品」页）
    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stock-create-product')), findsNothing);
  });

  // ===== #31（2026-10-16 裁定②）：「期初 N 件待同步」提示 =====
  //
  // 手机建档带期初 = 一条 createMasterData 条目（payload 带 opening_quantity），
  // stocktake 的 delta 客户端算不出 ⇒ 数字上不出现 —— 用提示行补。
  testWidgets('#31：待同步期初 ⇒ 行显示「期初 N（单位）待同步」，零流水也可见', (
    WidgetTester tester,
  ) async {
    // 手机形态：页面读**镜像**，PendingMarks 也挂在镜像队列上
    final Db mirror = Db.openInMemory(foreignKeys: false);
    addTearDown(mirror.close);
    final ProductService mirrorProducts = ProductService(mirror);
    final QueryDao mirrorQueries = QueryDao(mirror);

    int tick = 1700000000000;
    final QueueMasterSink sink = QueueMasterSink(
      mirror: mirror,
      queue: SyncQueueDao(mirror),
      clock: () => ++tick, // 单调（§CV·十六 的 UUIDv7 教训）
    );
    // 真实通路：建档 + 期初（一条条目）
    sink.createProduct(
      const ProductDraft(name: '新建档商品', unit: '瓶', sellPrice: '2.00'),
      openingQuantity: 10,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StockPage(
            engine: RuleEngine(mirror),
            products: mirrorProducts,
            queries: mirrorQueries,
            mobileShell: true,
            pendingMarks: PendingMarks(SyncQueueDao(mirror)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('期初 10（瓶）待同步'),
      findsOneWidget,
      reason: '裁定②：技术诚实（delta=0）之外要 UI 补偿',
    );
  });

  testWidgets('#31：期初同步确认后（条目转 sent 且被确认清除）提示消失', (WidgetTester tester) async {
    final Db mirror = Db.openInMemory(foreignKeys: false);
    addTearDown(mirror.close);
    final ProductService mirrorProducts = ProductService(mirror);
    final QueryDao mirrorQueries = QueryDao(mirror);

    int tick = 1700000002000;
    final QueueMasterSink sink = QueueMasterSink(
      mirror: mirror,
      queue: SyncQueueDao(mirror),
      clock: () => ++tick,
    );
    sink.createProduct(
      const ProductDraft(name: '已同步商品', unit: '瓶', sellPrice: '2.00'),
      openingQuantity: 6,
    );
    final SyncQueueDao queue = SyncQueueDao(mirror);
    // 主机收下 + pull 确认（条目删除 ⇒ 提示随之消失）
    for (final SyncQueueEntry entry in queue.all()) {
      queue.markSent(entry.id);
      queue.clearConfirmed(<String>{entry.entityId});
    }

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StockPage(
            engine: RuleEngine(mirror),
            products: mirrorProducts,
            queries: mirrorQueries,
            mobileShell: true,
            pendingMarks: PendingMarks(queue),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('期初'), findsNothing);
  });
  // 附录 B（`docs/ui-review-2026-10-21.md`）：库存页 原先**没有**大字号断言。
  // 批 3 第 18 条：前 17 项「尺寸随缩放派生」改造的机械护栏 —— 先立护栏再动尺寸。
  testWidgets('大字号（2.0）：库存页不溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '库存页在 2.0 档下溢出（附录 B 点名的结构：固定宽度 / 固定断点 / 顶部 Row）',
    );
  });

  // 附录 B（`docs/ui-review-2026-10-21.md`）：**商品流水页**原先没有大字号断言。
  testWidgets('大字号（2.0）：商品流水页不溢出', (WidgetTester tester) async {
    final Product product = products.list().first;

    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StockFlowPage(
            product: product,
            flowDao: StockLedgerDao(db),
            mobileShell: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '商品流水页在 2.0 档下溢出（附录 B 点名：固定宽度 / 顶部 Row）',
    );
  });

  // 批 3 第 16 条：库存页原先有搜索，但**没有 × 清空、没有真实总数**。
  // 2026-11-01 真机（用户当场指出）：完整压货榜放最上面之后有半屏高，
  // **把搜索框挤到了它下面** —— 而库存页 95% 的用法是「搜一个商品」。
  // 现在默认收起成一行摘要：搜索框回到第一屏，「定位到压货榜」仍然成立。
  testWidgets('A1 修正：压货榜默认收起，搜索框留在第一屏，点开才展开', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('stock-top-expand')),
      findsOneWidget,
      reason: '收起态要有入口，否则用户找不到压货榜',
    );
    expect(
      find.byKey(const Key('stock-top-collapse')),
      findsNothing,
      reason: '默认不许展开 —— 10 行榜会把搜索框顶下去',
    );

    // 搜索框必须落在第一屏内（不必滚动就能点）
    final Rect search = tester.getRect(find.byKey(const Key('stock-search')));
    final double screenH =
        tester.view.physicalSize.height / tester.view.devicePixelRatio;
    expect(
      search.bottom,
      lessThan(screenH),
      reason: '搜索框被压到屏幕外（bottom=${search.bottom}，屏高=$screenH）',
    );

    await tester.tap(find.byKey(const Key('stock-top-expand')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('stock-top-collapse')),
      findsOneWidget,
      reason: '展开后要有收起按钮（否则只能靠切页复位）',
    );
    expect(find.byKey(const Key('stock-top-expand')), findsNothing);

    await tester.tap(find.byKey(const Key('stock-top-collapse')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stock-top-expand')), findsOneWidget);
    expect(find.byKey(const Key('stock-top-collapse')), findsNothing);
  });

  testWidgets('搜索：有真实总数、× 能清空', (WidgetTester tester) async {
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(find.textContaining('共 1 个商品'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('stock-search')), '不存在的商品');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();

    // **真实总数**：不是「找到 0 个」，而是「找到 0 个 / 共 1 个」
    expect(find.textContaining('找到 0 个 / 共 1 个'), findsOneWidget);

    await tester.tap(find.byKey(const Key('list-search-clear')));
    await tester.pumpAndSettle();
    expect(find.textContaining('共 1 个商品'), findsOneWidget);
  });

  // ------------------------------------------- 搜索过滤项（2026-11-11 裁定）
  //
  // 起因：真机搜「6」命中**全部 300 个商品** —— 造数库条码全是 `69…` 开头，
  // 三路匹配里条码那一路把所有人捞进来。用户分不清是自己搜错还是软件坏了。
  // ⇒ 给「在哪儿找」一个显式开关。
  //
  // 这两条用例的关键是**同一关键词在不同字段下命中不同数量**，
  // 否则「切了字段但结果没变」这种 bug 测不出来。
  testWidgets('搜索过滤项：默认「全部」三路命中，切字段后只在该字段里找', (WidgetTester tester) async {
    // 造第二个商品：名称含 `P00`、编码不含；它与现有「红富士苹果」(code P0001)
    // 恰好构成「同一关键词在名称/编码里各命中一个」的对照。
    final int t = 1700000000000;
    ProductDao(db).insert(
      Product(
        id: newId(),
        code: 'B0002',
        name: 'P00 测试品',
        barcode: '6900001000001',
        createdAt: t,
        updatedAt: t,
      ),
    );

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // ① 没搜索词时**不显示**这一行（日常不占地方）
    expect(find.byKey(const Key('stock-search-field-all')), findsNothing);

    // ② 输入 `P00`：全部 = 2（红富士苹果的 code P0001 + P00 测试品的名称）
    await tester.enterText(find.byKey(const Key('stock-search')), 'P00');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stock-search-field-all')), findsOneWidget);
    expect(find.textContaining('找到 2 个 / 共 2 个'), findsOneWidget);

    // ③ 切「商品名」⇒ 只剩名称含 P00 的那个
    await tester.tap(find.byKey(const Key('stock-search-field-name')));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到 1 个 / 共 2 个'), findsOneWidget);

    // ④ 切「编码」⇒ 换成另一个（code 含 P00 的）
    await tester.tap(find.byKey(const Key('stock-search-field-code')));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到 1 个 / 共 2 个'), findsOneWidget);

    // ⑤ 切「条码」⇒ `P00` 不在任何条码里
    await tester.tap(find.byKey(const Key('stock-search-field-barcode')));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到 0 个 / 共 2 个'), findsOneWidget);
  });

  testWidgets('搜索过滤项：切了字段搜不到时，必须说清「只在哪儿找」', (WidgetTester tester) async {
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('stock-search')), 'P0001');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到 1 个 / 共 1 个'), findsOneWidget);

    // 名称里没有 `P0001` ⇒ 0 个。空态**不能只说「没有匹配的商品」** ——
    // 那会让人以为「店里没这个货」，实际是「你只在名称里找」。
    await tester.tap(find.byKey(const Key('stock-search-field-name')));
    await tester.pumpAndSettle();
    expect(find.textContaining('找到 0 个 / 共 1 个'), findsOneWidget);
    expect(find.textContaining('只在「商品名」里找'), findsOneWidget);
    expect(find.textContaining('点上面的「全部」'), findsOneWidget);

    // ⑤ 清空搜索词 ⇒ 这一行消失，字段回到「全部」
    //    （否则下次搜索还停在「商品名」上，用户会以为搜不到货）
    await tester.tap(find.byKey(const Key('list-search-clear')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('stock-search-field-all')), findsNothing);
  });

  // ------------------------------------------------------- P3 · F6 成本标签错位
  //
  // 成本行是 `Wrap(alignment: spaceBetween)`，而它有**四个**子项：
  // 「账面 · 在途」、「成本（均价）ⓘ」、`SizedBox(width: 4)`、金额。
  // spaceBetween 会把空档塞进**每一对**相邻子项之间 ⇒ 标签与它自己的金额
  // 被拉到两端，中间还夹着一个 4px 的"空档项"，读起来像标签在管别的东西。
  testWidgets('F6：成本标签与它的金额贴在一起（不能各占一端）', (WidgetTester tester) async {
    buy(2); // 2 × ¥3.50 ⇒ 均价 ¥3.50、共 ¥7.00
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    final Rect label = tester.getRect(find.text('成本（均价）'));
    final Rect amount = tester.getRect(find.text('¥ 3.50'));
    final double gap = amount.left - label.right;

    expect(
      gap,
      lessThan(40),
      reason:
          '标签与金额之间只该有一个间距（8）+ 图标（14），实测 $gap px —— '
          '几百 px 说明它们被 spaceBetween 拉到了两端',
    );
    expect(
      (label.center.dy - amount.center.dy).abs(),
      lessThan(16),
      // 金额是「均价 + 共 ¥X」两行里的**第一行**，所以它比 44 高的标签框中心
      // 略高一点（约半个行高）—— 阈值取 16 而不是 0，但远小于"换到下一行"的 35。
      reason: '同一行（视觉上是一组）',
    );
  });

  // ------------------------------------------------------------ 真实总数（2026-10-27）
  //
  // 现实用户暴雷：商品过 200 个后页面一直显示「共 200 个商品」。
  // 库存页比商品页更严重 —— 它的**整个列表**都来自 `products.list()`
  // （默认 `limit: 200`），第 201 个商品在这里**根本不出现**。
  testWidgets('商品超过 200 个：库存页显示真实总数（不再停在 200）', (WidgetTester tester) async {
    final int t = 1700000000000;
    // setUp 已有 1 个 ⇒ 补 249 个，共 250 个启用商品
    for (int i = 0; i < 249; i++) {
      ProductDao(db).insert(
        Product(
          id: 'bulk$i',
          code: 'B${i.toString().padLeft(4, '0')}',
          name: '批量商品$i',
          unit: '个',
          sellPrice: 100,
          costPrice: 80,
          createdAt: t,
          updatedAt: t,
        ),
      );
    }

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(
      find.textContaining('共 250 个商品'),
      findsOneWidget,
      reason: '必须说真实总数 —— 停在 200 会让用户以为后 50 个商品不存在',
    );
  });

  // ------------------------------------------- 缺货榜（提案 61，2026-11-13）
  //
  // 页面级的接线断言（判定逻辑本体在 `test/shortage_test.dart`，
  // 卡片摆放在 `test/low_stock_card_test.dart`）：
  //   ① 默认**收起**（一行摘要）—— 展开的榜会把搜索框挤出第一屏；
  //   ② 点开能看到「该补货」/「已超卖」两段；
  //   ③ 手机端的**未同步**会让「不缺」变成「缺」—— 与库存页大字同口径。
  group('缺货榜（提案 61）', () {
    testWidgets('默认收起，点开出现该补货行（安全库存 5 / 账面 0）', (WidgetTester tester) async {
      await pumpPage(tester, page());
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('low-stock-card')), findsNothing);
      expect(find.byKey(const Key('low-stock-expand')), findsOneWidget);
      expect(
        find.textContaining('缺货 / 超卖：1 个商品'),
        findsOneWidget,
        reason: '收起状态也要报个数 —— 不然「收起」等于「藏起来」',
      );

      await tester.ensureVisible(find.byKey(const Key('low-stock-expand')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('low-stock-expand')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('low-stock-card')), findsOneWidget);
      expect(
        find.byKey(Key('low-stock-restock-$productId')),
        findsOneWidget,
        reason: '账面 0、安全库存 5 ⇒ 该补货（缺口 5）',
      );
      expect(find.byKey(const Key('low-stock-restock-header')), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('low-stock-collapse')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('low-stock-collapse')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('low-stock-card')), findsNothing);
    });

    testWidgets('负库存在「已超卖」段（不是「该补货」段）', (WidgetTester tester) async {
      buy(1);
      sell(5); // 账面 −4 ⇒ 在店可售 −4

      await pumpPage(tester, page());
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('low-stock-expand')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('low-stock-expand')));
      await tester.pumpAndSettle();

      expect(find.byKey(Key('low-stock-oversold-$productId')), findsOneWidget);
      expect(find.byKey(Key('low-stock-restock-$productId')), findsNothing);
      // 缺口 = 安全库存 5 − (−4) = 9（补 4 件只到 0）
      expect(find.textContaining('补 9 件'), findsOneWidget);
    });

    testWidgets('手机端未同步让「不缺」变「缺」（与大字同口径）', (WidgetTester tester) async {
      buy(8); // 账面 8 > 安全库存 5 ⇒ 桌面不缺
      enqueueSale('q-low-stock', productId, 4); // 离线卖 4 ⇒ 在店可售 4

      // 桌面：unsynced ≡ 0 ⇒ 8 > 5 ⇒ 不进榜（只剩「没有要补的货」）
      await pumpPage(tester, page());
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('low-stock-expand')), findsNothing);

      // 手机：带 stockDelta ⇒ 在店可售 4 ≤ 5 ⇒ 缺货
      await pumpPage(
        tester,
        page(
          stockDelta: StockDelta(db: db, queue: SyncQueueDao(db)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('low-stock-expand')), findsOneWidget);
      expect(
        find.textContaining('缺货 / 超卖：1 个商品'),
        findsOneWidget,
        reason: '同一份账面数据，手机把未同步算进去才与库存页大字一致',
      );
    });
  });

  testWidgets('窄窗护栏（内容区 160）：压货榜摘要不变成竖排椭圆', (WidgetTester tester) async {
    buy(3);
    await tester.binding.setSurfaceSize(const Size(160, 1080));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });
  // ------------------------------------------------------------ 乙（2026-11-20）
  //
  // 有库路径 ⇒ 聚合进工作 isolate：首帧出「正在统计库存…」，算完再出列表。
  // `inTransitByProduct` 在在途 1.4 万张单时是 21,670 次随机探页（台账 §一百一十二），
  // 同步跑会把整窗按住 —— 这两条钉的是「不再按住」。
  testWidgets('乙：有库路径 ⇒ 先出载入态，算完出列表', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page(dbPath: db.path));
    await tester.pump();

    expect(
      find.byKey(const Key('stock-loading')),
      findsOneWidget,
      reason: '首帧必须是载入态（`late` 字段还没赋值，也不能去读）',
    );

    for (
      int i = 0;
      i < 300 && find.byKey(const Key('stock-loading')).evaluate().isNotEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }

    expect(find.byKey(const Key('stock-loading')), findsNothing);
    expect(find.text('红富士苹果'), findsWidgets, reason: '算完必须真的把商品装进来');
    expect(tester.takeException(), isNull);
  });

  testWidgets('乙：库路径打不开 ⇒ 错误条 + 重试，不是一直转圈', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page(dbPath: p.join(box.path, 'not-there.db')));
    for (
      int i = 0;
      i < 300 && find.byKey(const Key('stock-load-error')).evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }

    expect(find.byKey(const Key('stock-load-error')), findsOneWidget);
    expect(find.byKey(const Key('stock-loading')), findsNothing);
    expect(find.byKey(const Key('stock-reload')), findsOneWidget);
  });

  // ------------------------------------------------------------ 宽屏上限（2026-11-25）
  //
  // 判据同其余页：滚动视口全宽 + 内容列 1080 居中。
  // 库存页没有独立卡片，用「标题左边缘 = inset」与「视口宽 = 屏宽」两条一起钉住。
  testWidgets('宽屏 1916：标题左边缘 = 418（内容 1080 居中），视口全宽', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1916, 790);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    buy(3);
    await pumpPage(tester, page(), width: 1916, height: 790);
    await tester.pumpAndSettle();

    final Rect viewport = tester.getRect(find.byType(CustomScrollView).first);
    expect(viewport.width, closeTo(1916, 1), reason: '滚动视口必须全宽');

    final Rect title = tester.getRect(find.text('库存'));
    expect(
      title.left,
      closeTo(418, 1.5),
      reason: '(1916 − 1080) / 2 = 418 —— 内容列居中',
    );
  });

  testWidgets('窄屏 800：不干预（标题左边缘 20）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    buy(3);
    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(tester.getRect(find.text('库存')).left, closeTo(20, 1));
  });

  // ------------------------------------------------------------ 累计列（2026-11-26 §2.5-②）
  //
  // 用户：中间每行的数字得自己一条条加，想回答"算几轮之后是多少"。
  // 判据：**累计值本身**必须正确（不是"有个标签"）——
  // 买 10 → 卖 3 ⇒ 两行累计分别是 10 / 7（`seq_no` 升序，最早在前）。
  testWidgets('商品流水：每行显示"截至本行"的累计数量', (WidgetTester tester) async {
    buy(10);
    sell(3);
    await pumpPage(
      tester,
      page(
        stockFlow: StockLedgerDao(db),
        settlements: SettlementService(db: db, engine: RuleEngine(db)),
        deliveries: DeliveryService(engine: RuleEngine(db), queries: queries),
        exports: FakeExport(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    final List<String> cumulative = tester
        .widgetList<Text>(find.byKey(const Key('stock-flow-cumulative')))
        .map((Text t) => t.data ?? '')
        .toList();
    expect(cumulative, <String>[
      '累计 10 件',
      '累计 7 件',
    ], reason: '累计必须是"从最早一笔加到现在"的运行和，且跟着 seq_no 升序走');
  });

  testWidgets('商品流水：2.0 字号下不溢出（累计列多了一行）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    buy(10);
    sell(3);
    await pumpPage(
      tester,
      page(
        stockFlow: StockLedgerDao(db),
        settlements: SettlementService(db: db, engine: RuleEngine(db)),
        deliveries: DeliveryService(engine: RuleEngine(db), queries: queries),
        exports: FakeExport(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '累计列在 2.0 档会把行撑高 —— 撑高可以，溢出不行',
    );
  });

  // 真机（2026-11-26）：导出按钮压住第一行流水 —— 左上角的单号被盖掉了。
  // 判据：导出按钮的底边不得低于第一行的顶边（矩形不相交）。
  testWidgets('商品流水：导出按钮不压第一行', (WidgetTester tester) async {
    buy(10);
    sell(3);
    await pumpPage(
      tester,
      page(
        stockFlow: StockLedgerDao(db),
        settlements: SettlementService(db: db, engine: RuleEngine(db)),
        deliveries: DeliveryService(engine: RuleEngine(db), queries: queries),
        exports: FakeExport(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    final Rect export = tester.getRect(
      find.byKey(const Key('export-stock-flow')),
    );
    final Finder firstRow = find.byWidgetPredicate((Widget w) {
      final Key? key = w.key;
      return key is ValueKey<String> && key.value.startsWith('stock-flow-row-');
    }).first;
    final Rect row = tester.getRect(firstRow);

    debugPrint('导出按钮 rect=$export  第一行 rect=$row');
    expect(
      export.bottom,
      lessThanOrEqualTo(row.top + 0.5),
      reason: '导出按钮压住了第一行 —— 单号会被盖掉（真机 2026-11-26）',
    );
  });

  // ------------------------------------------------------------ 流水页宽屏上限（2026-11-25）
  //
  // 三个流水页共用 `flow_page_scaffold` ⇒ 一处改动三页生效。
  // 判据：滚动体全宽 + 表头随内容列居中（左右留白 (1916−1080)/2 = 418）。
  testWidgets('流水页宽屏 1916：表头左缘 418，列表视口全宽', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1916, 790);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    buy(10);
    await pumpPage(
      tester,
      page(
        stockFlow: StockLedgerDao(db),
        settlements: SettlementService(db: db, engine: RuleEngine(db)),
        deliveries: DeliveryService(engine: RuleEngine(db), queries: queries),
        exports: FakeExport(),
      ),
      width: 1916,
      height: 790,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('红富士苹果').last);
    await tester.pumpAndSettle();

    expect(find.byType(StockFlowPage), findsOneWidget);
    final Rect list = tester.getRect(find.byType(ListView).first);
    expect(list.width, closeTo(1916, 1), reason: '滚动视口必须全宽');
    // 流水页的标题只出现在 AppBar（贴左 72），表头里没有 —— 所以要量**行**。
    // 行的 key 前缀 `stock-flow-row-`，与单据 / 库存页同一套定位手法。
    final Finder firstRow = find.byWidgetPredicate((Widget w) {
      final Key? key = w.key;
      return key is ValueKey<String> && key.value.startsWith('stock-flow-row-');
    }).first;
    expect(
      tester.getRect(firstRow).left,
      closeTo(418, 1.5),
      reason: '(1916 − 1080) / 2 = 418 —— 行随内容列居中',
    );
  });

  // ================================================== 宽屏表格（提案 66 阶段 2）
  //
  // 四件套：宽屏有表 / 窄屏回卡片 / 720 临界 / 点行走同一回调。

  testWidgets('库存宽屏 1200 ⇒ 表格：表头在、行数 = 商品数、卡片容器不在', (
    WidgetTester tester,
  ) async {
    buy(3);
    await pumpPage(tester, page(), width: 1200, height: 900);

    expect(find.byKey(const Key('wide-table-header-stock')), findsOneWidget);
    expect(find.text('编码'), findsOneWidget);
    expect(find.text('安全库存'), findsOneWidget);
    expect(
      find.byWidgetPredicate((Widget w) => w is WideTableRow),
      findsNWidgets(ProductDao(db).findAllForExport().length),
    );
    expect(find.byKey(const Key('stock-rows')), findsNothing);
    // 口径不能变：大字仍是同一个 Key、同一个数
    expect(
      tester.widget<Text>(find.byKey(Key('stock-instore-$productId'))).data,
      '3',
    );
  });

  testWidgets('库存窄屏 600 ⇒ 仍走卡片', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page(), width: 600);

    expect(find.byKey(const Key('wide-table-header-stock')), findsNothing);
    expect(find.byKey(const Key('stock-rows')), findsOneWidget);
    expect(find.textContaining('红富士苹果'), findsWidgets);
  });

  testWidgets('库存 720 临界：720 走表格、719 走卡片', (WidgetTester tester) async {
    buy(3);
    await pumpPage(tester, page(), width: 720, height: 900);
    expect(find.byKey(const Key('wide-table-header-stock')), findsOneWidget);

    await pumpPage(tester, page(), width: 719, height: 900);
    expect(find.byKey(const Key('wide-table-header-stock')), findsNothing);
  });

  testWidgets('库存表格：负库存行有浅红底，金额列不裁字', (WidgetTester tester) async {
    sell(2); // 没进货就卖 ⇒ 负库存
    await pumpPage(tester, page(), width: 1200, height: 900);

    // `stock-row-*` 挂在外层行组件上 ⇒ 往下找它渲染出的 WideTableRow
    final WideTableRow row = tester.widget<WideTableRow>(
      find.descendant(
        of: find.byKey(Key('stock-row-$productId')),
        matching: find.byType(WideTableRow),
      ),
    );
    expect(row.highlight, isNotNull, reason: '负库存整行要被看见，不只是数字变红');
    expect(
      tester.widget<Text>(find.byKey(Key('stock-instore-$productId'))).data,
      '-2',
    );
  });
}

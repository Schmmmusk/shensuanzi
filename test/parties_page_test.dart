// 往来方页（`PartiesPage`）与流水页（`PartyFlowPage`）的 widget 测试。
//
// 覆盖：应收/应付/已结清三态表达（遗漏 2）/ 总应收总应付汇总（遗漏 3）/
// 排序（|余额| 降序、0 沉底，AA-5）/ 完整新建（双角色，遗漏 1）/
// 流水页（单号 + 类型 + 方向字，AA-6）/ 导出按钮（§AF-2 文案、AF-7 文件名）/
// 角色可编辑 + 停用前校验余额 + 「停用但有余额仍显示」（§审查 OBS-05 后半）。
//
// ⚠️ 必须 `useLocalSqlite()`（§N）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/party_flow_page.dart';
import 'package:shensuanzi/src/ui/parties_page.dart';
import 'package:shensuanzi/src/ui/wide_table.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';

import 'support/fake_export.dart';

void main() {
  /// 统一的"搭页面"入口（2026-12-04，提案 66 阶段 4）。
  ///
  /// 宽屏（≥720）走表格、窄屏走卡片；本文件原有断言都在测卡片语义，
  /// 所以默认给窄窗口 600×1600（高度给足，避免懒加载/滚动导致 find 扑空）。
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

  useLocalSqlite();

  late Directory box;
  late Db db;
  late PartyService service;
  late SaleService sales;
  late ProductDao products;
  late AccountDao accounts;

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_parties_page_');
    db = Db.open(p.join(box.path, 'shensuanzi.db'));
    service = PartyService(PartyDao(db));
    sales = SaleService(engine: RuleEngine(db), queries: QueryDao(db));
    products = ProductDao(db);
    accounts = AccountDao(db);

    final int t = 1700000000000;
    products.insert(
      Product(
        id: 'p1',
        code: 'P0001',
        name: '商品',
        costPrice: 300,
        sellPrice: 500,
        createdAt: t,
        updatedAt: t,
      ),
    );
    accounts.insert(
      Account(
        id: 'a1',
        name: '现金',
        type: AccountType.cash,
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

  Party createCustomer(String name) => service
      .createFull(
        name: name,
        roles: <PartyRole>[PartyRole.customer],
        now: 1700000000000,
      )
      .party;

  /// 客户赊销 [yuan] 元（欠款挂名下）
  void creditSale(Party customer, int yuan) {
    sales.create(
      SaleDraft(
        partyId: customer.id,
        date: '2026-09-28',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: 'p1',
            productName: '商品',
            quantity: '1',
            unitPrice: '$yuan',
          ),
        ],
        payments: const <SalePaymentDraft>[],
      ),
      now: 1700000000000,
    );
  }

  Widget page({
    ExportSink? exports,
    MasterDataPolicy? policy,
    PendingMarks? pendingMarks,
    QueuePartySink? partySink,
    bool mobileShell = false,
  }) => MaterialApp(
    home: Scaffold(
      body: PartiesPage(
        service: service,
        exports: exports,
        // 缺省桌面（三族全开）⇒ 既有用例**零变化**；mobile() 组显式传入
        masterDataPolicy: policy ?? const MasterDataPolicy.desktop(),
        pendingMarks: pendingMarks,
        partySink: partySink,
        mobileShell: mobileShell,
      ),
    ),
  );

  /// 让某个往来方成为「主机还没确认」的乐观行（队列里一条 pending 条目）
  PendingMarks pendingForParty(String partyId) {
    final SyncQueueDao queue = SyncQueueDao(db);
    queue.enqueue(
      SyncQueueEntry.create(
        SyncOperation(
          entity: Schema.parties,
          entityId: partyId,
          operation: SyncOpType.createMasterData,
        ),
        now: 1700000000000,
      ),
    );
    return PendingMarks(queue);
  }

  testWidgets('空列表给「怎么办」；新建双角色往来方 → 列表出现「已结清」', (WidgetTester tester) async {
    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.textContaining('还没有往来方'), findsOneWidget);

    await tester.tap(find.text('新建往来方'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('party-name')), '王老板');
    await tester.tap(find.text('供应商（我从他进货）'));
    await tester.pump();
    await tester.tap(find.text('客户（我卖给他）'));
    await tester.pump();
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(find.text('王老板'), findsOneWidget);
    expect(find.text('供应商 / 客户'), findsOneWidget);
    expect(find.text('已结清'), findsOneWidget);
  });

  testWidgets('应收 / 应付 / 已结清三态；按 |余额| 降序 0 沉底；汇总行', (
    WidgetTester tester,
  ) async {
    final Party owing = createCustomer('甲客户');
    final Party paid = createCustomer('乙客户');
    createCustomer('丙客户'); // 0 余额沉底用
    creditSale(owing, 100); // 甲欠我 100
    creditSale(paid, 50);
    creditSale(paid, 30); // 乙共欠 80

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // 三态表达（不用负号）
    expect(find.text('应收 ¥100.00'), findsOneWidget);
    expect(find.text('应收 ¥80.00'), findsOneWidget);
    expect(find.text('已结清'), findsOneWidget);

    // 排序：甲(100) → 乙(80) → 丙(0 沉底)
    final double yA = tester.getTopLeft(find.text('应收 ¥100.00')).dy;
    final double yB = tester.getTopLeft(find.text('应收 ¥80.00')).dy;
    expect(yA < yB, isTrue, reason: '欠得多的在前');
    final double yC = tester.getTopLeft(find.text('已结清')).dy;
    expect(yC > yB, isTrue, reason: '0 沉底');

    // 汇总行
    expect(find.text('总应收 ¥180.00'), findsOneWidget);
    expect(find.text('总应付 ¥0.00'), findsOneWidget);
  });

  testWidgets('流水页：单号 + 类型 + 方向字 + 底部说明；行不可点', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 单号是正式单号（非待同步前缀）
    final String docNo = service.flowsOf(customer.id).single.docNo;
    expect(find.text(docNo), findsOneWidget);
    expect(docNo.startsWith(Document.pendingDocNoPrefix), isFalse);
    // #34①：类型与日期合成一行（`类型 · 日期`）—— 用 textContaining 守「类型仍在」
    expect(
      find.textContaining('店内销售'),
      findsOneWidget,
      reason: 'doc_type 的中文标签',
    );
    expect(find.text('欠款 +¥100.00'), findsOneWidget);
    // C3·§CJ·补 1：底部文案两版 —— 默认宽表面（800×600）走桌面版
    expect(find.textContaining('在「单据」页找到对应单号'), findsOneWidget);
    expect(find.textContaining('功能开发中'), findsNothing);
  });

  // 2026-10-19 用户实测（往来方页截图，超大档，窗口与 VSCode 均分 960 宽）：
  // 「鸿磐」那行的「客户 / 供应商」被压成**竖排单字**，停用标记再撑爆整行。
  // 根因：`Row[Flexible(角色), 非弹性标签]` —— 左侧列只有 ~200px。
  testWidgets('#34③ 超大档 + 窄窗口：往来方行不溢出，角色不竖排', (WidgetTester tester) async {
    final Party both = service
        .createFull(
          name: '鸿磐',
          roles: <PartyRole>[PartyRole.supplier, PartyRole.customer],
          now: 1700000000000,
        )
        .party;
    creditSale(both, 159);
    service.setActive(both.id, active: false, now: 1700000000001);

    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!,
        ),
        home: Scaffold(
          // 真实条件：窗口 960，左侧导航占 435 ⇒ 内容区 ~520
          body: Align(
            alignment: Alignment.centerLeft,
            child: SizedBox(width: 520, child: page()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '往来方行在 2.0 档下溢出（用户截图：黄黑条纹 + 角色竖排）',
    );
    // 角色标签在**一行**里 —— 竖排时它是多个单字 Text 吗？不是，但宽度会塌成 ~1 字宽
    final Size roleSize = tester.getSize(find.text('供应商 / 客户'));
    expect(
      roleSize.height,
      lessThan(roleSize.width),
      reason: '角色必须是横排（竖排时 height 会远大于 width）',
    );
  });

  // 2026-10-19 用户实测（窄窗口 + 超大档）：**金额被推出卡片外** ——
  // 原来第 1 行是 `Row[类型, Spacer(), 金额]`，剩余宽度为 0 时 `Spacer` 帮不上忙，
  // 金额整块溢出（截图：金额完整、一半在卡片外，48px 溢出条）。
  testWidgets('#34⑦ 窄窗口 + 超大档：金额不许被推出卡片', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    tester.view.physicalSize = const Size(280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!,
        ),
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '窄卡片里金额被推到卡片外（用户截图：48px 溢出条）',
    );
    // 金额必须**整块**在屏幕内
    final Rect amount = tester.getRect(find.textContaining('¥100.00'));
    expect(
      amount.right,
      lessThanOrEqualTo(280.0),
      reason: '金额的右边缘不许超出窗口（这就是「被挤到外面去」）',
    );
  });

  // 2026-10-21（§CV·八十 Q1）：**先补测试，再删 clamp**。
  // 三个流水页都写了 `withClampedTextScaling(maxScaleFactor: 1.15)` ——
  // 用户选「超大 200%」进这三页会被静默打回 115%。
  // 判据分两条：① 字号**真的按 2.0 生效**（量高度比值，clamp 时约 1.15）
  //              ② 2.0 下**不溢出**（删 clamp 之后要守的那条）
  testWidgets('#64① 流水页不许把用户的 2.0 静默夹到 1.15', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    Future<double> amountHeight(double scale) async {
      tester.view.physicalSize = const Size(400, 900);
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
            body: PartyFlowPage(party: customer, service: service),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return tester.getSize(find.textContaining('¥100.00')).height;
    }

    final double h1 = await amountHeight(1.0);
    final double h2 = await amountHeight(2.0);
    expect(
      h2 / h1,
      greaterThan(1.6),
      reason: '字号被夹到 1.15（比值≈1.15）—— 用户选的 2.0 必须真的生效',
    );
  });

  testWidgets('#64② 2.0 下流水页不溢出（删 clamp 之后要守的）', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!,
        ),
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // #34①（2026-10-19 裁定甲）：桌面宽屏 + **超大档**字号。
  //
  // 以前 `_WideFlowTile` 用 `ListTile.trailing`（17sp，**不参与收缩**）：
  // 字号一大，trailing 就把 `title` 里「单号 + 类型」的 Row 挤爆 ⇒
  // `RenderFlex overflowed by 13 pixels`（真机红黄条 + 日志）。
  //
  // ⚠️ 实测阈值：2.0 倍在 600 / 800 宽下**还挤得下**（我跑过，绿），
  // **3.0 倍**（Windows 200% 显示缩放 × 超大档）才溢出。同一处结构缺陷，
  // 2.0 只是没到阈值 —— 所以断言定在 3.0，修法覆盖所有倍率。
  testWidgets('#34① 宽屏 + 3.0 倍字号：流水行不溢出，金额完整可见', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 260);

    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(3.0)),
          child: child!,
        ),
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull, reason: '宽屏 2.0 倍下溢出 = #34① 的真机症状');
    expect(
      find.textContaining('¥260.00'),
      findsOneWidget,
      reason: '金额是这页最关键的信息 —— 不许用省略号把它截掉（假修）',
    );
  });

  // 反向灵敏度的一半：**常规字号**下这行该有的东西一样不少
  testWidgets('#34① 常规字号：单号 / 类型·日期 / 金额都在（别把好的改坏）', (
    WidgetTester tester,
  ) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 260);

    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('¥260.00'), findsOneWidget);
    expect(find.textContaining('店内销售'), findsOneWidget);
    expect(find.textContaining('XS'), findsOneWidget, reason: '单号还在');
  });

  testWidgets('窄屏（<600）流水页：两行卡片 + 「到电脑上」底部说明（B1′）', (
    WidgetTester tester,
  ) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 行重排：类型标签 / 金额 / 单号 / 日期 都在（两行卡片）
    expect(find.text('店内销售'), findsOneWidget);
    expect(find.text('欠款 +¥100.00'), findsOneWidget);
    expect(
      find.text(service.flowsOf(customer.id).single.docNo),
      findsOneWidget,
    );
    // 窄屏底部文案（引导到电脑 —— 手机无「单据」页入口）
    expect(find.textContaining('到电脑上打开「单据」页'), findsOneWidget);
    expect(find.textContaining('功能开发中'), findsNothing);
  });

  testWidgets('编辑资料：改名保存成功；流水与角色不受影响', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // 编辑走行尾**文字按钮**（行点击是进流水页）—— 2026-10-22 起菜单已删
    await tester.tap(find.byKey(Key('party-edit-${customer.id}')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('party-name')), '甲客户（新）');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(find.text('甲客户（新）'), findsOneWidget);
    // 余额与角色都没动
    expect(find.text('应收 ¥100.00'), findsOneWidget);
    final Party? stored = service.findByName('甲客户（新）');
    expect(stored?.roles, contains(PartyRole.customer));
  });

  // ---------------------------------------------------------------- 导出（§AF）

  testWidgets('导出往来方：全量、列含电话地址与应收/应付（AF-9 / AF-12 类推）', (
    WidgetTester tester,
  ) async {
    final Party customer = createCustomer('王老板');
    creditSale(customer, 100);

    final FakeExport fake = FakeExport();
    await pumpPage(tester, page(exports: fake));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('export-parties')), findsOneWidget);
    expect(find.text('导出往来方'), findsOneWidget);

    await tester.tap(find.byKey(const Key('export-parties')));
    await tester.pumpAndSettle();

    expect(fake.calls, 1);
    final ExportTable table = fake.last;
    expect(table.label, '往来方');
    expect(table.header, <String>['往来方', '角色', '电话', '地址', '应收', '应付', '状态']);
    final List<String> row = table.rows.single;
    expect(row[0], '王老板');
    expect(row[1], '客户');
    expect(row[4], '100.00', reason: '应收一列给正数（不用负号）');
    expect(row[5], '0.00');
    expect(row[6], '启用');
  });

  testWidgets('导出流水：文件名带往来方名（AF-7），行数 = 该方全部流水', (WidgetTester tester) async {
    final Party customer = createCustomer('王老板');
    creditSale(customer, 100);

    final FakeExport fake = FakeExport();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service, exports: fake),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // AF-2 语义改由页面上下文承载（本页只有这一方的流水）——
    // C3·裁定：按钮收窄为「导出流水」（原长文案在窄屏把标题挤成一字）
    expect(find.byKey(const Key('export-party-flow')), findsOneWidget);
    expect(find.text('导出流水'), findsOneWidget);

    await tester.tap(find.byKey(const Key('export-party-flow')));
    await tester.pumpAndSettle();

    expect(fake.calls, 1);
    expect(fake.last.label, '往来流水');
    expect(fake.last.header, <String>['单号', '单据类型', '金额', '日期']);
    expect(
      fake.last.rows.length,
      service.flowsOf(customer.id).length,
      reason: '该往来方的全部流水（不是前 200 条）',
    );
    expect(fake.extras.single, '王老板', reason: 'AF-7：文件名要带往来方名，否则多个客户的文件名全一样');
  });

  // ---------------------------------------------------------------- §审查 OBS-05 后半
  //
  // 主数据生命周期的三件事：角色可编辑（从源头断掉「停用 + 重建」）/
  // 停用前有依据可校验 / 停用但还欠钱的往来方**不能从账上消失**。

  testWidgets('编辑能改角色：加一个角色，不再需要「停用 + 重建」', (WidgetTester tester) async {
    final Party customer = createCustomer('王老板');
    creditSale(customer, 100);

    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('party-edit-${customer.id}')));
    await tester.pumpAndSettle();

    // 编辑对话框里**也有**角色勾选框（以前只有新建才有 —— 想加角色只能重建）
    expect(find.byKey(const Key('party-role-supplier')), findsOneWidget);
    expect(find.byKey(const Key('party-role-customer')), findsOneWidget);

    await tester.tap(find.byKey(const Key('party-role-supplier')));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final Party? stored = service.findByName('王老板');
    expect(
      stored?.roles,
      containsAll(<PartyRole>[PartyRole.customer, PartyRole.supplier]),
      reason: '§审查 OBS-05：加角色不必重建同名 party（那会分流往来账）',
    );
    // 历史欠款一分没动
    expect(find.text('应收 ¥100.00'), findsOneWidget);
  });

  testWidgets('停用**有余额**的往来方：先二次确认；确认后**仍在列表里**（标「账未结清」）', (
    WidgetTester tester,
  ) async {
    final Party customer = createCustomer('王老板');
    creditSale(customer, 100);

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    // 2026-10-22：`⋮` 菜单已改成行尾文字按钮（§CV·八十三）
    await tester.tap(find.byKey(Key('party-toggle-${customer.id}')));
    await tester.pumpAndSettle();

    // 有未结清的账 ⇒ 必须二次确认，且确认框要说清「还能看到」
    expect(find.text('这个往来方还有没结清的账'), findsOneWidget);
    expect(find.textContaining('应收 ¥100.00'), findsWidgets);

    // 「取消」⇒ 什么都不变
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(
      service.findByName('王老板')!.isActive,
      isTrue,
      reason: '取消就该原样（不能有副作用）',
    );

    // 再来一次，「还是停用」（2026-10-22：菜单 → 行尾文字按钮）
    await tester.tap(find.byKey(Key('party-toggle-${customer.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('还是停用'));
    await tester.pumpAndSettle();

    expect(service.findByNameIncludingInactive('王老板')!.isActive, isFalse);
    // ⚠️ 幽灵账无处可藏：停用了，但因为还欠钱，**仍然显示**
    expect(
      find.byKey(Key('party-row-${customer.id}')),
      findsOneWidget,
      reason: '§审查 OBS-05：藏起来就是用户看不到的应收',
    );
    expect(find.text('已停用 · 账未结清'), findsOneWidget);
    expect(find.text('应收 ¥100.00'), findsOneWidget, reason: '余额还在账上');
    expect(find.text('总应收 ¥100.00'), findsOneWidget, reason: '汇总也要算它');
  });

  testWidgets('停用**无余额**的往来方：不打扰（不弹确认），并从列表消失', (WidgetTester tester) async {
    final Party idle = createCustomer('没来往的');

    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(find.byKey(Key('party-row-${idle.id}')), findsOneWidget);

    await tester.tap(find.byKey(Key('party-toggle-${idle.id}')));
    await tester.pumpAndSettle();

    expect(find.text('这个往来方还有没结清的账'), findsNothing, reason: '没欠钱就问一句是骚扰');
    expect(service.findByNameIncludingInactive('没来往的')!.isActive, isFalse);
    expect(
      find.byKey(Key('party-row-${idle.id}')),
      findsNothing,
      reason: '干净停用的不必占位置（它没有账要提醒）',
    );
    expect(find.textContaining('还没有往来方'), findsOneWidget);
  });

  // ============================================================ §CV·七 ① 乙
  // `mobile()` 下**本页消费值对象**的分支（值对象本身由 `master_data_policy_test` /
  // `selfcheck_app` 钉）—— 这里钉「往来 = false ⇒ 走引导，不进表单」。
  // 2026-10-20（§CV·七十七，用户要求放开手机往来方建档）：
  // 手机新建 ⇒ 走 `QueuePartySink`（写镜像 + 入队 + 立即推），**不再弹引导**。
  testWidgets('2026-10-20：mobile() 新建往来方 ⇒ 进表单、入队一条、列表立即可见', (
    WidgetTester tester,
  ) async {
    final QueuePartySink sink = QueuePartySink(
      mirror: db,
      queue: SyncQueueDao(db),
      clock: () => 1700000000000,
    );
    await tester.pumpWidget(
      page(
        policy: const MasterDataPolicy.mobile(),
        partySink: sink,
        mobileShell: true,
      ),
    );
    await tester.pumpAndSettle();

    // 入口不再是「引导」
    await tester.tap(find.text('新建往来方'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('party-name')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('party-name')), '  新客户 ');
    // 新建：按钮是「创建」（编辑时才是「保存」）；角色默认两边都没勾 ⇒ 勾客户
    await tester.tap(find.byKey(const Key('party-role-customer')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    // ① 列表立即可见（乐观写镜像）
    expect(find.text('新客户'), findsOneWidget);
    // ② 队列里有一条 createMasterData
    final List<SyncQueueEntry> entries = SyncQueueDao(db).all();
    expect(entries, hasLength(1));
    expect(entries.single.entity, Schema.parties);
    expect(entries.single.operation, SyncOpType.createMasterData);
  });

  // ⚠️ 2026-11-01 规格变更（用户裁定 A3）：从前是「保留入口 + 点了弹引导」，
  // 现在是**直接置灰**。理由：三处写入口（开单页带锁发灰 / 商品页置灰 /
  // 这里蓝色实心）表现不一致，而「按钮外观就是操作能力的暗示」。
  // 指路没有丢 —— 「要新建客户、商品请在电脑上操作」搬进了只读红条。
  testWidgets('mobile()：**没装配 partySink** 时 ⇒ 按钮置灰（不再「点了才拦」）', (
    WidgetTester tester,
  ) async {
    // 手机壳 + **没装出口** = 只读降级（app.dart 在 readOnly 时把 sink 摘掉）
    await tester.pumpWidget(
      page(policy: const MasterDataPolicy.mobile(), mobileShell: true),
    );
    await tester.pumpAndSettle();

    final FilledButton button = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '新建往来方'),
    );
    expect(
      button.onPressed,
      isNull,
      reason: '出口没装配 ⇒ 按钮必须置灰（不给写不通的路，也不给看着能点的假象）',
    );

    // 点它**什么都不会发生**（既不弹引导，也不开表单）
    await tester.tap(find.text('新建往来方'));
    await tester.pumpAndSettle();
    expect(find.text('这一步在电脑上做'), findsNothing);
    expect(
      find.byKey(const Key('party-name')),
      findsNothing,
      reason: '不能进表单 —— 条件写反（把 false 当 true 用）会在这里暴露',
    );
  });

  // ============================================================ D2b：乐观行的「待同步」小字
  // `data_model.md §4.4` 第 3 条：乐观行**必须可分辨**（「我有的」与「主机确认的」）。
  testWidgets('乐观行带一行浅灰「待同步」；主机已确认的行没有', (WidgetTester tester) async {
    final Party optimistic = createCustomer('张三');
    final Party confirmed = createCustomer('李四');

    await pumpPage(tester, page(pendingMarks: pendingForParty(optimistic.id)));
    await tester.pumpAndSettle();

    expect(
      find.byKey(Key('pending-party-${optimistic.id}')),
      findsOneWidget,
      reason: '只在本地、主机还没确认 ⇒ 必须一眼看得出来',
    );
    expect(
      find.byKey(Key('pending-party-${confirmed.id}')),
      findsNothing,
      reason: '不在队列里 ⇒ 它已是主机确认的',
    );
    expect(find.text('待同步'), findsOneWidget);
  });

  testWidgets('不注入 pendingMarks ⇒ 不出现「待同步」（桌面 / 未接队列时零变化）', (
    WidgetTester tester,
  ) async {
    createCustomer('张三');

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(find.text('待同步'), findsNothing);
  });
  // 附录 B（`docs/ui-review-2026-10-21.md`）：**往来流水页**原先没有大字号断言。
  testWidgets('大字号（2.0）：往来流水页不溢出', (WidgetTester tester) async {
    final Party customer = createCustomer('甲客户');
    creditSale(customer, 100);

    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PartyFlowPage(party: customer, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '往来流水页在 2.0 档下溢出（附录 B 点名：固定宽度 / 顶部 Row）',
    );
  });

  // ------------------------------------------------------------ 真实总数（2026-10-27）
  //
  // 商品页暴雷后逐页排查：往来方页**本来就对** —— `listVisible` 走的是
  // `findAllForExport`（不分页），因为「停用但还欠钱的客户」不能被条数上限
  // 挤掉（OBS-05 的幽灵账）。这条钉住它，免得以后有人图省事改回 `findAll`。
  testWidgets('往来方超过 200 个：显示真实总数（本来就不该封顶）', (WidgetTester tester) async {
    final int t = 1700000000000;
    for (int i = 0; i < 250; i++) {
      PartyDao(db).insert(
        Party(
          id: 'bulk-party$i',
          name: '客户${i.toString().padLeft(3, '0')}',
          roles: const <PartyRole>[PartyRole.customer],
          createdAt: t,
          updatedAt: t,
        ),
      );
    }

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(
      find.textContaining('共 250 个'),
      findsOneWidget,
      reason: '往来方页显示口径不分页 —— 计数必须是真实总数',
    );
  });

  testWidgets('窄窗护栏（内容区 264）：汇总行与「显示全部」不再顶出去', (WidgetTester tester) async {
    final Party owing = createCustomer('甲客户');
    creditSale(owing, 100);
    await tester.binding.setSurfaceSize(const Size(264, 1080));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await pumpPage(tester, page());
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '总应收 / 总应付原来各占半宽，金额被折成「¥390.」+「00」',
    );
  });

  // ------------------------------------------------------------ 表头按钮分组（2026-11-26 §2.7）
  //
  // 提案 §2.4 的同一个病：`Wrap(spaceBetween)` 里三个子项 ⇒ 中间那个被摆到**正中间**。
  // 往来方页原来是 [标题][导出][新建] ⇒ 导出按钮看着像居中。
  // 判据：导出按钮在**右半边**，且紧邻「新建往来方」（两者之间没有大空隙）。
  testWidgets('表头：导出与新建都靠右（不再有一个在正中间）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final FakeExport fake = FakeExport();
    await pumpPage(tester, page(exports: fake), width: 1000, height: 700);
    await tester.pumpAndSettle();

    final Rect export = tester.getRect(find.byKey(const Key('export-parties')));
    final Rect create = tester.getRect(find.text('新建往来方'));

    expect(
      export.left,
      greaterThan(1000 * 0.5),
      reason: '导出按钮被 spaceBetween 摆到了中间 —— 应整组靠右',
    );
    expect(
      create.left,
      greaterThan(export.left),
      reason: '两个动作按钮必须相邻靠右：[标题] …… [导出] [新建]',
    );
    expect(
      create.left - export.right,
      lessThan(200),
      reason: '两者之间不许塞进一大段空白 —— 那正是"中间那个被 spaceBetween 摆到正中间"',
    );
  });

  // ------------------------------------------------------------ 宽屏上限（2026-11-25）
  testWidgets('宽屏 1916：标题左边缘 = 418（内容 1080 居中），视口全宽', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1916, 790);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await pumpPage(tester, page(), width: 1916, height: 790);
    await tester.pumpAndSettle();

    expect(
      tester.getRect(find.byType(CustomScrollView).first).width,
      closeTo(1916, 1),
      reason: '滚动视口必须全宽（否则滚轮在留白上失效）',
    );
    expect(
      tester.getRect(find.text('往来方')).left,
      closeTo(418, 1.5),
      reason: '(1916 − 1080) / 2 = 418',
    );
  });

  testWidgets('窄屏 800：不干预（标题左边缘 20）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await pumpPage(tester, page());
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('往来方')).left, closeTo(20, 1));
  });

  // ============================================ 宽屏表格（提案 66 阶段 4）

  testWidgets('往来方宽屏 1200 ⇒ 表格：表头在、行数 = 往来方数', (WidgetTester tester) async {
    service.ensureParty(name: '李姐', role: PartyRole.customer);
    await pumpPage(tester, page(), width: 1200, height: 900);

    expect(find.byKey(const Key('wide-table-header-parties')), findsOneWidget);
    expect(find.text('应收'), findsOneWidget);
    expect(find.text('应付'), findsOneWidget);
    expect(find.text('净额'), findsOneWidget);
    expect(
      find.byWidgetPredicate((Widget w) => w is WideTableRow),
      findsNWidgets(service.listVisible().length),
    );
    expect(find.byKey(const Key('party-rows')), findsNothing);
  });

  testWidgets('往来方窄屏 600 ⇒ 仍走卡片', (WidgetTester tester) async {
    service.ensureParty(name: '李姐', role: PartyRole.customer);
    await pumpPage(tester, page(), width: 600);

    expect(find.byKey(const Key('wide-table-header-parties')), findsNothing);
    expect(find.byKey(const Key('party-rows')), findsOneWidget);
  });

  testWidgets('往来方 720 临界：720 表格、719 卡片', (WidgetTester tester) async {
    service.ensureParty(name: '李姐', role: PartyRole.customer);
    await pumpPage(tester, page(), width: 720, height: 900);
    expect(find.byKey(const Key('wide-table-header-parties')), findsOneWidget);

    await pumpPage(tester, page(), width: 719, height: 900);
    expect(find.byKey(const Key('wide-table-header-parties')), findsNothing);
  });
}

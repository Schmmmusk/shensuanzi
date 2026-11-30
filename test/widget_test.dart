// 根应用的 widget 测试。
//
// ⚠️ **只测不需要插件、不碰真实配置的东西。** 启动流程会真弹系统框、
// 默认配置落在真实 `%APPDATA%` —— 那些在 widget 测试里都会炸（或越红线）。
// 启动流程本身在 `test/startup_test.dart`（注入 `pickDirectory` + 沙箱
// `configStore`），更底层的判断在 `packages/shensuanzi_app`（`dart test`）。
//
// 这里能测的、也正是最该测的：**左侧导航的入口是否常驻可见**、
// **沉浸模式是否真的不显示面包屑**、**设置页是不是真页面** ——
// 这些是 `docs/ui_principles.md` 的硬规则，值得用测试钉住而不是靠人眼看截图。
//
// §AI-1（2026-09-29）：AppShell 的 `configStore` / `onConfigChanged` 改为
// **必传**（生产入口不注入曾是「设置页永远是占位页」的根因），所以本文件的
// shell 也必须给一个沙箱实例（临时目录，纯 dart:io，用完即删）。
//
// 运行：`flutter test`（本机由用户执行）

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/app_shell.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

void main() {
  // 沙箱配置（testing.md §K 红线：绝不指向真实 %APPDATA%）
  final Directory box = Directory.systemTemp.createTempSync(
    'shensuanzi_shell_test_',
  );
  final AppConfigStore store = AppConfigStore(
    File(p.join(box.path, 'config.json')),
  );

  tearDownAll(() {
    try {
      box.deleteSync(recursive: true);
    } catch (_) {
      // 删不掉（占用等）不影响结论
    }
  });

  Widget shell({
    bool databaseReady = true,
    ReadFailureLog? readFailures,
    UiScale uiScale = UiScale.standard,
    double textScale = 1.0,
  }) => MaterialApp(
    // 2026-11-14：把**系统字号**也模拟出来。
    //
    // 生产里 `app.dart` 用 `effectiveTextScale(system, app)` 取大值写进 MediaQuery；
    // 测试里默认是 1.0，于是「系统 200% + 应用标准」这种组合根本测不到 ——
    // 而导航列宽的 bug 恰恰出在那里（列宽按应用档位算、字号按生效值）。
    // `builder` 里 `MediaQuery.of(context)` 拿到的是 MaterialApp 自己的（含正确 size），
    // 只替换 textScaler，不影响布局。
    builder: (BuildContext context, Widget? child) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: AppShell(
      uiScale: uiScale,
      dataDirectory: r'D:\神算子数据',
      backupDirectory: r'D:\神算子备份',
      schemaVersion: 1,
      databaseReady: databaseReady,
      configStore: store,
      onConfigChanged: (AppConfig config) {},
      // 门控按能力走（§CV·七 ① 乙）；sink 缺省 = 各页照旧 `_PendingPage`
      masterDataPolicy: const MasterDataPolicy.desktop(),
      // #42 甲 · L4：读路径坏数据的计数（缺省 null = 不显示提示条）
      readFailures: readFailures,
    ),
  );

  Future<void> tapNav(WidgetTester tester, String id) async {
    await tester.tap(find.byKey(ValueKey<String>('nav-$id')));
    await tester.pumpAndSettle();
  }

  // 2026-10-19 用户实测（系统 200% + 应用超大 + 与编辑器分屏）：
  // 导航宽 = 220 × 2.0 = 440，而窗口只有 ~480 逻辑像素 ⇒ 工作区只剩一条缝。
  // 判据：**导航不许超过可用宽度的 40%**。
  testWidgets('分屏 + 超大档：导航列被夹紧，工作区留得住', (WidgetTester tester) async {
    // 1920 的屏幕 + 200% 系统缩放 ⇒ 960 逻辑宽；再与编辑器分屏 ⇒ 480
    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(shell(uiScale: UiScale.giant));
    await tester.pumpAndSettle();

    final double navWidth = tester
        .getSize(find.byKey(const ValueKey<String>('nav-overview')))
        .width;
    expect(
      navWidth,
      lessThanOrEqualTo(480 * 0.4 + 1),
      reason: '导航超过可用宽度的 40% ⇒ 工作区不可用（用户截图：只剩「往来方」竖排三字）',
    );
    expect(
      navWidth,
      greaterThan(AppNavigation.iconOnlyWidth),
      reason: '还有空间，不该直接退成「仅图标」（入口必须有文字标签）',
    );
  });

  testWidgets('正常窗口（1200 宽 + 标准档）：导航宽度**不变**（别把好的一起改）', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(shell());
    await tester.pumpAndSettle();

    expect(
      tester.getSize(find.byKey(const ValueKey<String>('nav-overview'))).width,
      AppNavigation.navWidth(
        scale: UiScale.standard.factor,
        availableWidth: 1200,
      ),
      reason: '40% 上限只在挤的时候生效',
    );
    // 2026-11-14（裁定甲）：列宽不再线性放大 —— 1.25 档从 275 收到 239，
    // 收掉的正是「列里本来就空着」的那部分余量。
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('nav-overview'))).width,
      239,
    );
  });

  // 2026-11-14（裁定甲）：**列宽必须按生效缩放算**。
  //
  // 从前传的是应用档位（`widget.uiScale.factor`）：系统 200% + 应用「标准」时
  // 字是 2 倍、列宽按 1.25 倍算 —— 靠「标签只有 4 个字」才没露馅。
  // 2026-11-14（用户裁定「仅图标可以实现」）：窗口窄到**装不下标签**时退成图标 + 悬停提示。
  //
  // 判据在纯 Dart（`AppNavigation.navLayout`）；这里钉 Flutter 侧三件事：
  // ① 标签确实不画了（画成省略号更糟）；② 每一项**都有 Tooltip**（认不出的入口等于不存在）；
  // ③ 宽度按图标算（不是被 40% 上限压成一条缝）。
  testWidgets('极窄窗口 ⇒ 仅图标 + 悬停提示（标签不画，但名字还能查到）', (WidgetTester tester) async {
    // 300 逻辑宽 + 标准档(1.25)：40% 上限 120 < 内容需求 123 ⇒ 仅图标
    tester.view.physicalSize = const Size(300, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(shell());
    await tester.pumpAndSettle();

    final Finder saleItem = find.byKey(const ValueKey<String>('nav-sale'));
    expect(saleItem, findsOneWidget);
    expect(
      find.descendant(of: saleItem, matching: find.text('销售开单')),
      findsNothing,
      reason: '放不下就不画 —— 「采购入…」这种省略号比图标更糟',
    );
    expect(
      find.descendant(of: saleItem, matching: find.byType(Icon)),
      findsOneWidget,
      reason: '图标必须在，否则入口就消失了',
    );
    expect(
      find.byTooltip('销售开单'),
      findsOneWidget,
      reason: '仅图标时名字只能靠 Tooltip —— 少了它，入口在但认不出',
    );

    final double width = tester.getSize(saleItem).width;
    expect(
      width,
      AppNavigation.navLayout(scale: 1.25, availableWidth: 300).width,
      reason: '宽度按「竖条 + 间距 + 图标 + 余量」算',
    );
    expect(width, greaterThan(AppNavigation.iconOnlyWidth - 1));
  });

  testWidgets('系统字号 200% + 应用标准 ⇒ 列宽按 2 倍算（不是 1.25）', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1247, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(shell(textScale: 2.0));
    await tester.pumpAndSettle();

    final double width = tester
        .getSize(find.byKey(const ValueKey<String>('nav-overview')))
        .width;
    expect(
      width,
      AppNavigation.navWidth(scale: 2.0, availableWidth: 1247),
      reason: '传的必须是 max(系统, 应用)，不是应用档位',
    );
    expect(
      width,
      greaterThan(AppNavigation.navWidth(scale: 1.25, availableWidth: 1247)),
      reason: '若按 1.25 算就会等于 239 —— 字放大 2 倍、列却按 1.25 算',
    );
  });

  testWidgets('左侧导航把所有入口常驻显示，且每个都带文字标签', (WidgetTester tester) async {
    await tester.pumpWidget(shell());

    // 这条断言就是「所有功能必须有常驻可见的入口 + 文字标签」的可执行版本
    for (final String label in <String>[
      '概览',
      '销售开单',
      '采购入库',
      '商品',
      '库存',
      '单据',
      '往来方',
      '账户',
      '设置',
      '帮助',
    ]) {
      expect(find.text(label), findsWidgets, reason: '入口「$label」必须在界面上可见');
    }
  });

  testWidgets('默认停在概览，并把「数据在哪」说清楚', (WidgetTester tester) async {
    await tester.pumpWidget(shell());

    await tester.tap(find.text('查看位置'));
    await tester.pumpAndSettle();
    expect(find.text(r'D:\神算子数据'), findsOneWidget);
    expect(find.textContaining(r'D:\神算子备份'), findsOneWidget);
    expect(find.textContaining('账本已就绪'), findsOneWidget);
  });

  testWidgets('点「商品」→ 内容区切过去，概览的内容消失', (WidgetTester tester) async {
    await tester.pumpWidget(shell());
    await tapNav(tester, 'products');

    expect(find.textContaining('数据文件还没就绪'), findsOneWidget);
    expect(find.textContaining('账本已就绪'), findsNothing);
    // 概览只剩导航里那一个（内容区已经换掉了）
    expect(find.text('概览'), findsOneWidget);
  });

  testWidgets('商品页：数据库没就绪时给出「怎么办」，不是一片空白', (WidgetTester tester) async {
    await tester.pumpWidget(shell(databaseReady: false));
    await tapNav(tester, 'products');

    expect(find.textContaining('选好存放位置'), findsOneWidget);
  });

  testWidgets('开单页是沉浸模式：只剩导航项，没有面包屑', (WidgetTester tester) async {
    await tester.pumpWidget(shell());

    // 非沉浸时页面名会出现两次：导航项 + 面包屑
    await tapNav(tester, 'products');
    expect(find.text('商品'), findsNWidgets(2), reason: '导航项 + 面包屑');

    await tapNav(tester, 'sale');
    expect(find.text('销售开单：正在开发'), findsOneWidget);
    expect(find.text('销售开单'), findsOneWidget, reason: '沉浸模式不显示面包屑，于是只剩导航里那一个');
  });

  testWidgets('数据库没就绪 → 给出「怎么办」，而不是只说哪里错', (WidgetTester tester) async {
    await tester.pumpWidget(shell(databaseReady: false));

    expect(find.textContaining('换一个位置'), findsOneWidget);
  });

  // §AI-1 回归：生产入口不注入任何东西时，设置页曾因 AppShell 拿到 null
  // 而永远显示「正在开发」占位页。configStore 改必传后这条占位分支已删除，
  // 这里钉住「点设置 → 看到的是真页面」。
  testWidgets('点「设置」→ 是真页面（界面大小可调），不是「正在开发」占位', (WidgetTester tester) async {
    await tester.pumpWidget(shell());
    await tapNav(tester, 'settings');

    // 2026-11-30（设置页拆步 1）：界面三块已迁到子页 ⇒ 设置页本身断言「入口列表」，
    // 再点进「界面」断言字号可调（原判据的意图不变：不是占位页）。
    expect(find.byKey(const Key('settings-open-ui')), findsOneWidget);
    expect(find.text('设置：正在开发'), findsNothing);

    await tester.tap(find.byKey(const Key('settings-open-ui')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('setting-scale')), findsOneWidget);
  });

  // ============================================ #42 甲 · L4 坏数据提示条（2026-10-14）
  //
  // core 的读路径现在会**跳过**读不出来的行（`decodeRows`）—— 跳过 = 那一条看不见，
  // 所以必须让用户知道（甲的「不静默」）。这里钉三件事：
  // ① 计数为 0 ⇒ **不出现**（现状零变化）② 有 N 条 ⇒ 出现且带 N
  // ③ 「知道了」⇒ **真的清了计数**并消失（这是「已告知」的兑现）。

  testWidgets('#42 L4：坏数据提示条 —— 0 条不出现；有 N 条出现；「知道了」清空并消失', (
    WidgetTester tester,
  ) async {
    final ReadFailureLog log = ReadFailureLog();
    await tester.pumpWidget(shell(readFailures: log));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('暂时显示不全'),
      findsNothing,
      reason: '没有坏数据 ⇒ 不显示（桌面现状零变化）',
    );

    // 模拟「子页面读数据时读出了坏行」—— 真实路径是 core 的 `decodeRows` 记账
    log.record(
      table: Schema.parties,
      column: 'roles',
      reason: '认不出的往来方角色',
      value: '  　\t  ',
      rowId: 'pa-1',
    );
    await tester.pumpAndSettle(); // 提示条最多晚一帧（见 `read_failure_banner.dart` 文件头）

    expect(find.textContaining('有 1 条记录暂时显示不全'), findsOneWidget);
    expect(
      find.textContaining('旧备份'),
      findsOneWidget,
      reason: '要说清「可能是旧备份或手工改过的数据」，不是干巴巴一句',
    );

    // 「去设置看怎么办」⇒ 摆出 core 的「怎么办」原文（含动作，UI 不造句）
    await tester.tap(find.text('去设置看怎么办'));
    await tester.pumpAndSettle();
    expect(find.textContaining('备份与恢复'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 「知道了」= 已告知：清计数 + 提示条消失
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(log.count, 0, reason: '「知道了」必须真的清掉计数（不是只藏起来）');
    expect(find.textContaining('暂时显示不全'), findsNothing);
  });

  testWidgets('#42 L4：提示条在 200% 字号下不溢出（仓内硬纪律）', (WidgetTester tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final ReadFailureLog log = ReadFailureLog();
    await tester.pumpWidget(shell(readFailures: log));
    await tester.pumpAndSettle();

    log.record(
      table: Schema.parties,
      column: 'roles',
      reason: '认不出的往来方角色',
      value: '  　\t  ',
      rowId: 'pa-1',
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('暂时显示不全'), findsOneWidget);
    expect(
      tester.takeException(),
      isNull,
      reason: '200% 字号下不许溢出（正文换行 + 按钮 Wrap）',
    );
  });
}

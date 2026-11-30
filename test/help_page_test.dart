// 帮助页（`HelpPage`）的 widget 测试。
//
// 内容基本静态 —— 测的是「该有的内容都在」：四步上手（期初录入选第一步，遗漏 4）/
// FAQ 覆盖期初成本 0（AB-2 第三层）/ 反馈真实地址（遗漏 3）/ 版本号（遗漏 6）/
// 备份与恢复（§AE-6 六步 + 遗漏 8 同盘风险）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shensuanzi/src/ui/faq_page.dart';
import 'package:shensuanzi/src/ui/help_page.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

void main() {
  Widget page({String? dataDirectory, String? backupDirectory}) => MaterialApp(
    home: Scaffold(
      body: HelpPage(
        dataDirectory: dataDirectory,
        backupDirectory: backupDirectory,
      ),
    ),
  );

  /// 2026-11-30：FAQ 已拆成二级页 ⇒ 读 FAQ 内容的用例直接挂 `FaqPage`
  /// （避免每条用例都点一遍入口；入口本身由下面那条用例单独守）。
  Widget faqPage({String? dataDirectory, String? backupDirectory}) =>
      MaterialApp(
        home: FaqPage(
          dataDirectory: dataDirectory,
          backupDirectory: backupDirectory,
        ),
      );

  testWidgets('帮助页有「常见问题」入口，点进去是 FaqPage（2026-11-30 拆分）', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('help-open-faq')), findsOneWidget);
    await tester.tap(find.byKey(const Key('help-open-faq')));
    await tester.pumpAndSettle();

    expect(find.byType(FaqPage), findsOneWidget);
    expect(find.textContaining('我的数据存在哪里'), findsOneWidget);
  });

  testWidgets('四步上手：期初录入选第一步（遗漏 4）', (WidgetTester tester) async {
    await tester.pumpWidget(page());

    expect(find.text('1️⃣'), findsOneWidget);
    expect(find.text('录入现有货物'), findsOneWidget);
    expect(find.textContaining('第一次需要做'), findsOneWidget);
    expect(find.text('采购入库 / 销售开单'), findsOneWidget);
  });

  // 2026-10-20 用户实测：原文写「每一步在**左侧**导航都有常驻入口」——
  // 手机壳是**底部**导航（`NavigationBar`），桌面才是左侧列 ⇒ 措辞必须中性。
  testWidgets('2026-10-20：指路措辞不带「左 / 右」（两端共用一页）', (WidgetTester tester) async {
    await tester.pumpWidget(page());

    expect(find.textContaining('导航栏里都有常驻入口'), findsOneWidget);
    expect(
      find.textContaining('左侧'),
      findsNothing,
      reason: '手机版导航不在左侧 —— 写了「左侧」就是错的（纪律 17：描述与实现一致）',
    );
  });

  testWidgets('FAQ 覆盖「期初成本为什么是 0」（AB-2 第三层）', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('期初录入后'), findsOneWidget);
    expect(find.textContaining('待校准'), findsOneWidget);
  });

  testWidgets('反馈入口给真实地址；版本号在底部（遗漏 3/6）', (WidgetTester tester) async {
    await tester.pumpWidget(page());

    expect(find.textContaining('github.com'), findsOneWidget);
    expect(find.textContaining('@163.com'), findsOneWidget);
    // §AG-1：版本号**从 AppVersion 取**，且带「（第 N 个可部署版本）」限定词 ——
    // 断言直接用那唯一来源，避免测试再手写一遍版本号
    expect(find.textContaining(AppVersion.display), findsOneWidget);
  });

  testWidgets('FAQ 覆盖「打开时的蓝色警告」（§AG-3）', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('蓝色警告'), findsOneWidget);
    expect(find.textContaining('仍要运行'), findsOneWidget);
    expect(
      find.textContaining('只需要做一次'),
      findsOneWidget,
      reason: '这句回答的是「我每次打开都要这么麻烦吗」—— 不写用户会以为每次都弹',
    );
  });

  testWidgets('FAQ 覆盖数据位置与换电脑（个体户最关心的两类问题）', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('数据存在哪里'), findsOneWidget);
    expect(find.textContaining('换电脑'), findsOneWidget);
  });

  // ---------------------------------------------------------------- §AE-6

  testWidgets('恢复 FAQ 写在用户能照做的程度（§AE-6；2026-10-29 改走找回数据）', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      faqPage(dataDirectory: r'D:\神算子数据', backupDirectory: r'D:\神算子备份'),
    );

    expect(find.textContaining('1. 先关掉神算子'), findsOneWidget);
    // P0（提案 52）之后主路是点按钮，手工改名降为兜底 —— 但两条都得写
    expect(find.textContaining('找回数据'), findsWidgets, reason: '主路是那个按钮');
    expect(
      find.textContaining('原来那个文件会改名留着'),
      findsOneWidget,
      reason: '用户补充建议：这句是安全感的来源（「数据不会丢」）',
    );
    expect(
      find.textContaining('才需要手工'),
      findsOneWidget,
      reason: '按钮也点不了时的兜底步骤不能省（比如整个界面起不来）',
    );
    // 真实路径要插进去 —— 只说「去设置页看」用户照做不下去
    expect(find.textContaining(r'D:\神算子备份'), findsOneWidget);
    expect(find.textContaining(r'D:\神算子数据'), findsOneWidget);
  });

  testWidgets('没传路径 → 退回「到设置页看」，不编造路径', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('「设置」页里「备份位置」显示的那个文件夹'), findsOneWidget);
    expect(find.textContaining('「设置」页里「数据位置」显示的那个文件夹'), findsOneWidget);
  });

  testWidgets('坦白「备份和数据在同一块硬盘」（§AE 遗漏 8）', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('不是「硬盘坏了」'), findsOneWidget);
    // ⚠️ 用**完整短语**而不是裸「U 盘」——§AF 的「怎么把数据给会计」也提到 U 盘，
    // 裸词会命中 2 个（本文件首轮就栽在「同一段文字出现两次」上）
    expect(find.textContaining('请自己再复制一份到 U 盘'), findsOneWidget);
  });

  // ---------------------------------------------------------------- §AF

  testWidgets('导出 FAQ：导出 ≠ 备份、给会计的四步、Excel 乱码逃生门（§AF 遗漏 5/8）', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(faqPage());

    expect(find.textContaining('「导出」和「备份」'), findsOneWidget);
    expect(find.textContaining('不能用它恢复软件'), findsOneWidget);
    expect(find.textContaining('怎么把数据给会计'), findsOneWidget);
    expect(
      find.textContaining('导出的文件完全属于你'),
      findsOneWidget,
      reason: '§AF 六：这是立场声明，不是技术特性',
    );
    expect(find.textContaining('65001'), findsOneWidget);
  });

  testWidgets('「查看完整手册」入口 → 手册页出现（§AG·八）', (WidgetTester tester) async {
    await tester.pumpWidget(page());
    await tester.tap(find.byKey(const Key('help-open-manual')));
    await tester.pumpAndSettle();

    expect(find.text('用户手册'), findsOneWidget);
    expect(find.text('欢迎使用神算子'), findsOneWidget);
    expect(
      find.textContaining('你正在使用的版本'),
      findsOneWidget,
      reason: '版本戳来自 AppVersion.display，必须真的渲染出来',
    );
  });

  // 批 3 第 17 条：12 条 FAQ 平铺时找不到 ⇒ 分五组，每组 2–3 条。
  testWidgets('常见问题分成五组（不重排原顺序，只插标题）', (WidgetTester tester) async {
    await tester.pumpWidget(faqPage());
    await tester.pumpAndSettle();

    for (final String group in <String>[
      '数据在哪、怎么搬',
      '账怎么记对',
      '备份与恢复',
      '导出与交账',
      '系统提示',
    ]) {
      expect(find.text(group), findsOneWidget, reason: '分组标题「$group」必须在');
    }
  });
}

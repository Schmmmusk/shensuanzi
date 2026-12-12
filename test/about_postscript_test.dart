// 关于页三篇文稿（2026-12-11 / 12-12）。
//
// 三条硬约束（用户裁定）：
// ① 内容来自 `docs/Post Script/*.md`，**编进代码**而不是放资产/安装目录
//    —— Windows 上资产就是普通文件，改一个同名 .md 就能冒充作者；
// ② 页面标题只写「开发者后记」，「--神算子」丢掉；
// ③ 署名与日期要换行（渲染器支持行尾 `\` 的硬换行）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shensuanzi/src/ui/about_markdown.dart';
import 'package:shensuanzi/src/ui/about_page.dart';
import 'package:shensuanzi/src/ui/postscript_text.g.dart';

void main() {
  Widget wrap(Widget child) => MaterialApp(home: child);

  test('生成物与原文一致（改了 md 忘了重新生成 ⇒ 红）', () {
    String read(String name) => File(
      'docs/Post Script/$name.md',
    ).readAsStringSync().replaceAll('\r\n', '\n').trimRight();

    expect(
      kDevelopersText,
      read('开发人员名单'),
      reason: '跑 dart run tool/gen_postscript.dart',
    );
    expect(
      kThanksText,
      read('致谢名单'),
      reason: '跑 dart run tool/gen_postscript.dart',
    );
    expect(
      kPostscriptText,
      read('开发者后记'),
      reason: '跑 dart run tool/gen_postscript.dart',
    );
  });

  testWidgets('开发者后记：标题不重复，正文与二级小标题都在', (WidgetTester tester) async {
    await tester.pumpWidget(wrap(const PostscriptPage()));
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('开发者后记')),
      findsOneWidget,
    );
    expect(find.textContaining('开发者后记--神算子'), findsNothing);
    expect(find.textContaining('两件小事'), findsOneWidget);
    expect(find.textContaining('一台不到一千块的主机'), findsOneWidget);
  });

  testWidgets('致谢 / 开发人员：读的是稿件，不是旧占位文案', (WidgetTester tester) async {
    await tester.pumpWidget(wrap(const ThanksPage()));
    await tester.pumpAndSettle();
    expect(find.textContaining('苏perman'), findsOneWidget);
    expect(find.textContaining('这个软件站在很多人的肩膀上'), findsNothing);

    await tester.pumpWidget(wrap(const DevelopersPage()));
    await tester.pumpAndSettle();
    expect(find.textContaining('架构设计'), findsOneWidget);
    expect(find.textContaining('Schmmmusk'), findsWidgets);
  });

  // 落款换行：直接渲染 `MarkdownView`，与资产/异步无关（要钉的是渲染结果）。
  testWidgets('落款：署名与日期换行，不并成一行', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownView(parseMarkdown(kPostscriptText)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Text sign = tester
        .widgetList<Text>(find.byType(Text))
        .firstWhere((Text t) => (t.data ?? '').contains('Conroe Sith'));
    expect(sign.data, contains('Conroe Sith\n于2026年12月'));
  });

  testWidgets('窄屏 420 宽：后记整页无溢出', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: MarkdownView(parseMarkdown(kPostscriptText)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '窄屏不许溢出');
  });

  test('文稿不再作为 Flutter 资产（否则会在 flutter_assets 里被随手改）', () {
    final String pubspec = File('pubspec.yaml').readAsStringSync();
    // 只查"资产清单条目"（`- "...md"`），注释里提到路径是正常的
    expect(
      RegExp(r'^\s*-\s*"docs/Post Script/', multiLine: true).hasMatch(pubspec),
      isFalse,
      reason: '文稿一旦进了 assets，就会以普通文件落在 flutter_assets 里',
    );
    final String gen = File(
      'lib/src/ui/postscript_text.g.dart',
    ).readAsStringSync();
    expect(gen.contains('kPostscriptText'), isTrue, reason: '生成物必须在仓库里');
  });
}

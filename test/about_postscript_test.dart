// 关于页三篇文稿：**读稿渲染 + 只读资产 + 标题不重复**（2026-12-11）。
//
// 用户裁定（2026-12-11）：
// ① 内容来自 `docs/Post Script/*.md`，不在 Dart 里抄一份；
// ② **只读安装包内资产**，不读安装目录 —— 否则有人改一个同名 txt 就能冒充作者；
// ③ 页面标题只写「开发者后记」，「--神算子」由 `dropLeadingH1` 丢掉。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/about_document.dart';
import 'package:shensuanzi/src/ui/about_markdown.dart';
import 'package:shensuanzi/src/ui/about_page.dart';

void main() {
  Widget wrap(Widget child) => MaterialApp(home: child);

  /// 打开一个读稿页并**等资产真的读完**。
  ///
  /// ⚠️ 只 `pumpAndSettle` 不够：资产读取走的是真实异步（不是帧），
  /// 有时 settle 会在 FutureBuilder 还是「正在读取…」时返回，于是 finder 什么都找不到。
  /// 先等一小段时间、再 settle，才稳定。
  Future<void> pumpDocPage(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(wrap(page));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
  }

  testWidgets('开发者后记：渲染稿件正文（含小标题），且不重复大标题', (WidgetTester tester) async {
    await pumpDocPage(tester, const PostscriptPage());

    // 页面顶部标题只有「开发者后记」
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('开发者后记')),
      findsOneWidget,
    );
    // 稿件里的一级标题被丢掉，不许原样出现
    expect(find.textContaining('开发者后记--神算子'), findsNothing);
    // 正文与二级小标题都在（证明读到了文件、且 Markdown 解析生效）
    expect(find.textContaining('两件小事'), findsOneWidget);
    expect(find.textContaining('一台不到一千块的主机'), findsOneWidget);
  });

  testWidgets('致谢：读到的是稿件内容，不是 Dart 里的旧占位文案', (WidgetTester tester) async {
    await pumpDocPage(tester, const ThanksPage());

    expect(find.textContaining('苏perman'), findsOneWidget);
    expect(find.textContaining('lonstarcat'), findsOneWidget);
    // 旧占位文案的特征句必须消失（否则说明还在用硬编码）
    expect(find.textContaining('这个软件站在很多人的肩膀上'), findsNothing);
  });

  testWidgets('开发人员：读到名单稿件', (WidgetTester tester) async {
    await pumpDocPage(tester, const DevelopersPage());

    expect(find.textContaining('架构设计'), findsOneWidget);
    expect(find.textContaining('Schmmmusk'), findsWidgets);
  });

  // 落款换行的验证**绕开资产与 FutureBuilder**：直接渲染 `MarkdownView`。
  // 原因：同一文件里连跑多个读稿页时，资产 Future 有时在 `pumpAndSettle`
  // 之后仍未 resolve（实测第 4 条一直停在「正在读取…」），拿它做断言会假红。
  // 这里要钉的是**渲染结果里有换行**，与资产加载无关。
  testWidgets('落款：署名与日期换行，不并成一行', (WidgetTester tester) async {
    final String src = File('docs/Post Script/开发者后记.md').readAsStringSync();
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: MarkdownView(parseMarkdown(src))),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final Text sign = tester
        .widgetList<Text>(find.byType(Text))
        .firstWhere((Text t) => (t.data ?? '').contains('Conroe Sith'));
    expect(
      sign.data,
      contains('Conroe Sith\n于2026年12月'),
      reason: '行尾 `\\` = 硬换行；并成一行就是渲染器没支持',
    );
  });

  // 窄屏（手机）不溢出：直接渲染 MarkdownView，宽度 420。
  // Flutter 的溢出会抛异常 ⇒ `takeException` 非空就说明挤爆了。
  testWidgets('窄屏 420 宽：后记整页无溢出', (WidgetTester tester) async {
    final String src = File('docs/Post Script/开发者后记.md').readAsStringSync();
    await tester.binding.setSurfaceSize(const Size(420, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: MarkdownView(parseMarkdown(src)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: '窄屏不许溢出（表格要能压缩换行）');
  });

  // assetOnly 的判据**不依赖读资产**：只要证明"一个磁盘位置都没试过"就够了。
  // （在测试环境里直接 `rootBundle.loadString` 会卡住，见台账 §一百九十一。）
  test('assetOnly：一个磁盘位置都不试（防篡改）', () async {
    final Directory box = Directory.systemTemp.createTempSync('ssz_doc_');
    addTearDown(() {
      try {
        box.deleteSync(recursive: true);
      } catch (_) {}
    });
    final File fake = File(p.join(box.path, '开发者后记.md'));
    fake.writeAsStringSync('# 伪造的后记\n\n我是被改过的内容。');

    // 关掉资产兜底 ⇒ 只能来自磁盘；assetOnly 一开，磁盘都不看 ⇒ 必然读不到
    final AboutDocument onlyAsset = await loadAboutDocument(
      '开发者后记.md',
      searchDirs: <Directory>[box],
      assetFallback: false,
      assetOnly: true,
    );
    expect(onlyAsset.searched, isEmpty, reason: 'assetOnly ⇒ 不许尝试任何磁盘路径');
    expect(onlyAsset.text, isNull);

    // 反向灵敏度：不开 assetOnly 时，同一个目录里那份伪造文件确实会被读到
    final AboutDocument fromDisk = await loadAboutDocument(
      '开发者后记.md',
      searchDirs: <Directory>[box],
      assetFallback: false,
    );
    expect(fromDisk.text, contains('我是被改过的内容'));
  });

  test('打包清单里**不许**出现三篇文稿（不进安装目录）', () {
    final String script = File(
      p.join('packaging', 'make_release.py'),
    ).readAsStringSync();
    expect(
      script.contains('Post Script'),
      isFalse,
      reason: '文稿只进安装包资产；放进 exe 旁边就能被随手改掉',
    );
  });
}

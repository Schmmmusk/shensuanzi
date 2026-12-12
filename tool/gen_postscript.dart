// 把三篇文稿（`docs/Post Script/*.md`）编成 Dart 常量。
//
// 为什么不用 Flutter 资产：**Windows 上资产就是普通文件**
// （`data/flutter_assets/docs/Post Script/…md`），任何人改一个同名文件就能
// 冒充作者的口吻 —— 与用户 2026-12-11 的要求「别把原文件放安装目录」冲突。
// 编进 `app.so` 之后，改它等于改程序（有体积/签名/校验门槛）。
//
// 单一来源仍是 `docs/Post Script/*.md`：本脚本生成，`test/about_postscript_test.dart`
// 比对生成物与原文，谁改了 md 忘了重新生成，测试立刻红。
//
// 用法（仓库根）：
//   dart run tool/gen_postscript.dart
import 'dart:io';

const List<(String, String)> docs = <(String, String)>[
  ('开发人员名单', 'kDevelopersText'),
  ('致谢名单', 'kThanksText'),
  ('开发者后记', 'kPostscriptText'),
];

void main() {
  final StringBuffer out = StringBuffer()
    ..writeln('// GENERATED FILE — 不要手改。')
    ..writeln(
      '// 来源：`docs/Post Script/*.md`；重新生成：`dart run tool/gen_postscript.dart`',
    )
    ..writeln('// 为什么编进代码而不放资产：见 `tool/gen_postscript.dart` 文件头。')
    ..writeln('// ignore_for_file: prefer_single_quotes')
    ..writeln();

  for (final (String name, String constName) in docs) {
    final File f = File('docs/Post Script/$name.md');
    if (!f.existsSync()) {
      stderr.writeln('❌ 找不到 ${f.path}');
      exit(1);
    }
    final String text = f
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .trimRight();
    if (text.contains("'''")) {
      stderr.writeln('❌ $name 里出现了三个连续单引号，无法用原始字符串包裹');
      exit(1);
    }
    out
      ..writeln('/// `docs/Post Script/$name.md`')
      ..write("const String $constName = r'''")
      ..write(text)
      ..writeln("''';")
      ..writeln();
  }

  final File dest = File('lib/src/ui/postscript_text.g.dart');
  dest.writeAsStringSync(out.toString());
  stdout.writeln('已生成 ${dest.path}（${out.length} 字符）');
}

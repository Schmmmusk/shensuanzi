// 期末对账**入口**（2026-12-04 用户反馈「找不到入口」）。
//
// 取证方向：入口被插在「数据位置」那一支条件渲染里 ——
// 只要 `config.dataDirectory == null`（首次启动 / 未落盘），整块都不渲染，
// 于是 dbPath 明明有、入口却看不见。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shensuanzi/src/ui/settings_data_page.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

void main() {
  testWidgets('数据目录为空时，期末对账入口仍要出现', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsDataPage(
            config: const AppConfig(), // ⚠️ dataDirectory 为 null
            dbPath: r'D:/神算子数据/shensuanzi.db',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('setting-reconcile')),
      findsOneWidget,
      reason: '入口不能依赖「数据位置」那一支条件渲染',
    );
  });

  testWidgets('没有 dbPath（手机壳）⇒ 不显示该入口', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: SettingsDataPage(config: AppConfig())),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('setting-reconcile')), findsNothing);
  });

  // 2026-12-05：手机壳**不给**对账入口（手机只有镜像库，拿副本查账不可信）。
  // 外壳的判据是 `dbPath: allowBackup ? … : null`（allowBackup = !mobileShell），
  // 这条用例钉住「没 dbPath 就不出现」这一半；外壳那半见 app_shell 注释。
  testWidgets('手机壳（无 dbPath）⇒ 数据页里没有期末对账', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsDataPage(
            config: const AppConfig(dataDirectory: r'D:/神算子数据'),
            // 手机壳不传 dbPath
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('setting-reconcile')), findsNothing);
  });
}

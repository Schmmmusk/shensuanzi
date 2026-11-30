// 设置页（`SettingsPage`）的 widget 测试。
//
// 覆盖：缩放五档改档即回调 + 落盘（SC-1）/ 重置按钮（遗漏 2）/
// 店名 20 字符上限（SC-2）/ 数据安全区的打开按钮存在（遗漏 1）/
// 备份区（§AE-5 状态行 + 遗漏 5 SnackBar 带路径 + 遗漏 6 说明文案 +
// 遗漏 11 按钮防抖）。
// ⚠️ 「打开文件夹」点下去会真起 explorer —— 测试只断言按钮存在，不点它。
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/about_page.dart';
import 'package:shensuanzi/src/ui/notice.dart';
import 'package:shensuanzi/src/ui/settings_page.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';

/// 屏上**全部**文字。⚠️ 不能只取 `Text.data` —— `EmphasizedText` 用
/// `Text.rich`，`.data` 是 null，那样会把整条 SnackBar 看成空字符串。
String _allPlainText(WidgetTester tester) {
  final StringBuffer buffer = StringBuffer();
  for (final RichText r in tester.widgetList<RichText>(find.byType(RichText))) {
    buffer.write(r.text.toPlainText());
    buffer.write('\n');
  }
  return buffer.toString();
}

void main() {
  setUpAll(useLocalSqlite);

  late Directory box;
  late AppConfigStore store;
  AppConfig current = const AppConfig();

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_settings_page_');
    store = AppConfigStore(File(p.join(box.path, 'config.json')));
    current = store.load();
  });

  tearDown(() {
    try {
      box.deleteSync(recursive: true);
    } catch (_) {
      // 删不掉不影响结论
    }
  });

  /// 2026-11-30（步 3）：手机与同步已迁到子页 ⇒ 相关用例先点入口。
  Future<void> openSync(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('settings-open-sync')));
    await tester.pumpAndSettle();
  }

  /// 2026-11-30（步 2）：数据与备份已迁到子页 ⇒ 相关用例先点入口。
  Future<void> openData(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('settings-open-data')));
    await tester.pumpAndSettle();
  }

  /// 2026-11-30（设置页拆分·步 1）：界面三块已迁到子页 ⇒ 用到这些 Key 的用例
  /// 必须先点入口。**只做跳转**，不开任何后门（子页的依赖仍由构造函数传）。
  Future<void> openUi(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('settings-open-ui')));
    await tester.pumpAndSettle();
  }

  Widget page(
    void Function(AppConfig) onChanged, {
    String? backupDirectory,
    String? backupStatusLine,
    bool backupNeedsAttention = false,
    Future<BackupOutcome> Function()? onBackupNow,
    HostServiceController? hostService,
    VoidCallback? onChangeBackupLocation,
    void Function(Object error, StackTrace stack)? onConfigSaveFailure,
    VoidCallback? onRefreshNow,
  }) => MaterialApp(
    home: Scaffold(
      body: SettingsPage(
        config: current,
        configStore: store,
        onConfigSaveFailure: onConfigSaveFailure,
        backupDirectory: backupDirectory,
        backupStatusLine: backupStatusLine,
        backupNeedsAttention: backupNeedsAttention,
        onBackupNow: onBackupNow,
        hostService: hostService,
        onChangeBackupLocation: onChangeBackupLocation,
        onRefreshNow: onRefreshNow,
        onChanged: (AppConfig config) {
          current = config;
          onChanged(config);
        },
      ),
    ),
  );

  // 2026-10-21（§CV·八十 P0-1）：**迁移数据位置后，本页的配置快照必须回灌**。
  // 原来 `late AppConfig _current = widget.config` 只在 State 首次创建时求值，
  // 没有 `didUpdateWidget` ⇒ 迁移后改任何设置都会把 `data_directory` 写回旧路径，
  // 用户下次启动打开旧目录，以为「单据丢了」。
  // 2026-10-22（用户实测两轮）：
  // 第一轮「回滚 + 告知」⇒ 用户看到「恢复按钮又变灰、界面还是没变」——
  // 对一台写不进配置的机器，回滚等于「这个设置永久废了」。
  // 现在：**改动照样生效**（通知宿主重建），只把「重启会变回去」说清楚。
  testWidgets('保存失败 ⇒ 改动照样生效，并明说不会持久化', (WidgetTester tester) async {
    // 把 config.json 占成**目录** ⇒ save 必抛（主位置与备用位置都指这里）
    final Directory blocker = Directory(store.file.path);
    blocker.createSync(recursive: true);
    addTearDown(() {
      try {
        blocker.deleteSync(recursive: true);
      } catch (_) {}
    });

    AppConfig? received;
    await tester.pumpWidget(page((AppConfig config) => received = config));
    await tester.pumpAndSettle();

    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特大').last);
    await tester.pumpAndSettle();

    expect(find.textContaining('没能存到磁盘'), findsOneWidget, reason: '必须说清楚没存上');
    expect(find.textContaining('重启软件后会变回'), findsOneWidget);
    expect(
      received?.uiScale,
      UiScale.huge,
      reason: '虽然没存上，本次改动仍要生效（否则设置永远用不了）',
    );
  });

  // N-f 站点 9（2026-11-05 裁定甲）：同一条失败，**现场必须有去处**，
  // 而界面**不许**出现异常原文（`PathAccessException` 带 config.json 绝对路径）。
  testWidgets('保存失败 ⇒ 原始异常交给日志出口，界面不出现异常原文', (WidgetTester tester) async {
    final Directory blocker = Directory(store.file.path);
    blocker.createSync(recursive: true);
    addTearDown(() {
      try {
        blocker.deleteSync(recursive: true);
      } catch (_) {}
    });

    Object? loggedError;
    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        onConfigSaveFailure: (Object error, StackTrace _) =>
            loggedError = error,
      ),
    );
    await tester.pumpAndSettle();

    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特大').last);
    await tester.pumpAndSettle();

    // ① 证据没丢：原始异常确实交出去了
    expect(loggedError, isNotNull, reason: '没出口 ⇒ 现场当场消失（裁定 ①）');
    // ② 界面不拼原文
    final String shown = _allPlainText(tester);
    expect(shown, contains('没能存到磁盘'));
    for (final String leak in <String>[
      'PathAccessException',
      'OSError',
      'Exception',
      box.path,
      'config.json',
    ]) {
      expect(shown, isNot(contains(leak)), reason: '界面漏出「$leak」');
    }
    // ③ `AppConfigStore.save` 抛的是**自己造的 StateError**（带 forensic 现场，
    // 见 `app_config.dart` 的 `_writeDiagnostic`）⇒ 走「认不出来」那档。
    // 有出口 ⇒ 这时**才**可以提日志（裁定 ③）。
    expect(shown, contains('日志'));
  });

  testWidgets('没接日志出口 ⇒ **不许**提「日志」（裁定 ③：不许指一条空路）', (
    WidgetTester tester,
  ) async {
    final Directory blocker = Directory(store.file.path);
    blocker.createSync(recursive: true);
    addTearDown(() {
      try {
        blocker.deleteSync(recursive: true);
      } catch (_) {}
    });

    await tester.pumpWidget(page((AppConfig config) {}));
    await tester.pumpAndSettle();
    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特大').last);
    await tester.pumpAndSettle();

    final String shown = _allPlainText(tester);
    expect(shown, contains('没能存到磁盘'));
    expect(shown, isNot(contains('日志')));
  });

  // 同一批：备份位置要能改（用户实测：备份目录不可写时没有出路 = 死局）
  testWidgets('备份位置行有「更改」（装配了 onChange 时）', (WidgetTester tester) async {
    // 路径两行要 dataDirectory 非空才渲染
    current = const AppConfig(dataDirectory: r'D://神算子数据');
    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        backupDirectory: r'D://神算子备份',
        onChangeBackupLocation: () {},
      ),
    );
    await tester.pumpAndSettle();
    await openData(tester);

    expect(find.textContaining('备份位置'), findsOneWidget);
    expect(
      find.widgetWithText(OutlinedButton, '更改'),
      findsWidgets,
      reason: '数据位置与备份位置都要能改',
    );
  });

  testWidgets('P0-1：宿主换了配置（如迁移后）⇒ 改缩放不能把旧路径写回去', (WidgetTester tester) async {
    current = const AppConfig(dataDirectory: r'D://旧位置');
    AppConfig? received;
    await tester.pumpWidget(page((AppConfig config) => received = config));

    // 宿主（app.dart）迁移完成后推送新配置
    current = const AppConfig(dataDirectory: r'D://新位置');
    await tester.pumpWidget(page((AppConfig config) => received = config));
    await tester.pumpAndSettle();

    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特大').last);
    await tester.pumpAndSettle();

    expect(
      received?.dataDirectory,
      r'D://新位置',
      reason: '迁移后改设置必须保留**新**路径（旧快照会把它写回旧目录）',
    );
    expect(received?.uiScale, UiScale.huge);
  });

  testWidgets('改缩放档位 → 回调新配置 + 落盘（SC-1）', (WidgetTester tester) async {
    AppConfig? received;
    await tester.pumpWidget(page((AppConfig config) => received = config));

    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-scale')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特大').last);
    await tester.pumpAndSettle();

    expect(received?.uiScale, UiScale.huge, reason: '改完立即回调（热应用）');
    expect(store.load().uiScale, UiScale.huge, reason: '并已落盘');
  });

  testWidgets('「恢复默认大小」一键重置（遗漏 2）', (WidgetTester tester) async {
    // 先调到超大
    store.save(AppConfig(uiScale: UiScale.giant, shopName: null));
    current = store.load();
    AppConfig? received;
    await tester.pumpWidget(page((AppConfig config) => received = config));
    await tester.pumpAndSettle();

    await openUi(tester);
    await tester.tap(find.byKey(const Key('setting-reset-scale')));
    await tester.pumpAndSettle();

    expect(received?.uiScale, UiScale.standard);
    expect(store.load().uiScale, UiScale.standard);
  });

  testWidgets('店名超 20 字 → 提示且不落盘（SC-2）', (WidgetTester tester) async {
    AppConfig? received;
    await tester.pumpWidget(page((AppConfig config) => received = config));

    await openUi(tester);
    await tester.enterText(
      find.byKey(const Key('setting-shop-name')),
      '长' * 21,
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('最长 20 个字'), findsOneWidget);
    expect(received, isNull, reason: '超长不回调（不保存）');
  });

  testWidgets('店名合法 → 保存；数据安全区显示两个「打开」按钮', (WidgetTester tester) async {
    // 数据安全区只在配置了数据目录时渲染 —— 默认配置（null）下两行都不出现
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    AppConfig? received;
    await tester.pumpWidget(
      page(
        (AppConfig config) => received = config,
        backupDirectory: r'D:\神算子备份',
      ),
    );
    await tester.pumpAndSettle();

    await openUi(tester);
    await tester.enterText(find.byKey(const Key('setting-shop-name')), '王记小卖部');
    await tester.pumpAndSettle();

    expect(received?.shopName, '王记小卖部');
    expect(store.load().shopName, '王记小卖部');

    // 2026-11-30（拆步 1/2）：店名在「界面」子页、数据区在「数据与备份」子页
    // ⇒ 先返回主页，再点数据入口
    await tester.pageBack();
    await tester.pumpAndSettle();
    await openData(tester);

    // 遗漏 1：数据安全区 —— 数据位置 + 备份位置两行，各带「打开」按钮
    // （不点：点了会真起 explorer）
    expect(find.text('数据'), findsOneWidget);
    expect(find.text('数据位置'), findsOneWidget);
    expect(find.text('备份位置'), findsOneWidget);
    expect(find.byIcon(Icons.folder_open), findsNWidgets(2));
  });

  // ---------------------------------------------------------------- 备份区

  testWidgets('备份区：状态行 + 说明文案 + 「立即备份」→ SnackBar 带完整路径', (
    WidgetTester tester,
  ) async {
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    const String path = r'D:\神算子备份\shensuanzi-m-schema1-20260928-1530.db';
    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        backupDirectory: r'D:\神算子备份',
        backupStatusLine: '上次备份：从未',
        onBackupNow: () async => const BackupOutcome.ok(path),
      ),
    );
    await tester.pumpAndSettle();
    await openData(tester);

    // AE-5：状态行
    expect(find.text('上次备份：从未'), findsOneWidget);
    // 遗漏 6：两行说明（含 §AE-1 的技术承诺）
    expect(find.textContaining('每天首次打开软件会自动备份一次'), findsOneWidget);
    expect(find.textContaining('任何 SQLite 工具打开'), findsOneWidget);
    // TM-2（2026-11-10 裁定）：明文是**常驻事实**，必须当面写清 +
    // 给「别往哪放」——只写「有风险」不写往哪放，等于没说
    expect(
      find.byKey(const Key('setting-backup-plaintext-hint')),
      findsOneWidget,
      reason: '备份是明文文件：这行提示不许被「文案精简」顺手删掉',
    );
    expect(find.textContaining('明文'), findsOneWidget);

    // 诊断行让页面变高 ⇒ 按钮可能落到视口外，先滚到它再点
    await tester.ensureVisible(find.byKey(const Key('setting-backup-now')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('setting-backup-now')));
    await tester.pumpAndSettle();

    // 遗漏 5：SnackBar 带完整路径
    expect(find.textContaining(path), findsOneWidget);
  });

  // 2026-11-10（第四次真机 P1）：**备份期间切页 ⇒ 通知必须仍然送达**。
  // 现场：备份十秒，用户切去别的页看，回来时「备份成功」从来没出现过 ——
  // 根因是调用点的 `if (!mounted) return;` 挡在 showSnack 之前。
  // 反向灵敏度：把 `showAppSnack` 换回 `showSnack(context, …)` + `if (!mounted) return;`
  // ⇒ 本用例立刻红（SnackBar 找不到）。
  testWidgets('P1：备份期间切走页面，完成通知仍然弹出（应用级 messenger）', (
    WidgetTester tester,
  ) async {
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    const String path = r'D:\神算子备份\shensuanzi-m-schema8-20261110-1944.db';
    final Completer<BackupOutcome> finished = Completer<BackupOutcome>();

    Widget shell(Widget child) => MaterialApp(
      // 关键：messenger 挂在**应用级**，不在某个页面里
      scaffoldMessengerKey: appMessengerKey,
      home: child,
    );

    Widget settingsPage() => Scaffold(
      body: SettingsPage(
        config: current,
        configStore: store,
        backupDirectory: r'D:\神算子备份',
        backupStatusLine: '上次备份：从未',
        onBackupNow: () => finished.future,
        onChanged: (AppConfig config) => current = config,
      ),
    );

    await tester.pumpWidget(shell(settingsPage()));
    await tester.pumpAndSettle();
    await openData(tester);
    await tester.ensureVisible(find.byKey(const Key('setting-backup-now')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('setting-backup-now')));
    await tester.pump(); // 备份开始（按钮转「备份中…」），Future 还没完成

    // 用户切页：整棵设置页被换掉 ⇒ 它的 State 被 dispose
    await tester.pumpWidget(
      shell(const Scaffold(body: Center(child: Text('别的页')))),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing, reason: '页面确实已经不在树上');

    // 这一刻备份才完成
    finished.complete(const BackupOutcome.ok(path));
    await tester.pumpAndSettle();

    expect(
      find.textContaining(path),
      findsOneWidget,
      reason: '页面已 dispose，通知依然要送达 —— 这正是真机 P1 的症状',
    );
  });

  testWidgets('超 3 天没备份 → 状态行红字（AE-5）', (WidgetTester tester) async {
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        backupDirectory: r'D:\神算子备份',
        backupStatusLine: '上次备份：9月24日 12:00（自动）',
        backupNeedsAttention: true,
      ),
    );
    await tester.pumpAndSettle();
    await openData(tester);
    await tester.pumpAndSettle();

    final Color expected = Theme.of(
      tester.element(find.byType(Scaffold).last),
    ).colorScheme.error;
    final Text line = tester.widget<Text>(find.text('上次备份：9月24日 12:00（自动）'));
    expect(line.style?.color, expected, reason: '数据安全要看得见');

    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        backupDirectory: r'D:\神算子备份',
        backupStatusLine: '上次备份：今天 09:05（自动）',
      ),
    );
    await tester.pumpAndSettle();
    // ⚠️ 第二次 `pumpWidget` 会复用同一个 Navigator 栈 ⇒ 可能仍停在「数据与备份」
    // 子页上。先确认在主页，否则会点到不存在的入口。
    if (find.byKey(const Key('settings-open-ui')).evaluate().isEmpty) {
      await tester.pageBack();
      await tester.pumpAndSettle();
    }
    await openData(tester);

    final Text calm = tester.widget<Text>(find.text('上次备份：今天 09:05（自动）'));
    expect(calm.style?.color, isNull, reason: '正常情况不刷红');
  });

  testWidgets('备份不可用（库没就绪）→ 状态与按钮都不摆，说明文案仍在', (WidgetTester tester) async {
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    await tester.pumpWidget(
      page((AppConfig config) {}, backupDirectory: r'D:\神算子备份'),
    );

    await openData(tester);
    expect(find.byKey(const Key('setting-backup-now')), findsNothing);
    expect(find.textContaining('上次备份'), findsNothing);
    expect(find.textContaining('每天首次打开软件会自动备份一次'), findsOneWidget);
  });

  testWidgets('点「立即备份」立刻禁用 +「备份中…」（遗漏 11 防连点）', (WidgetTester tester) async {
    store.save(const AppConfig(dataDirectory: r'D:\shensuanzi_data'));
    current = store.load();
    final Completer<BackupOutcome> gate = Completer<BackupOutcome>();
    var calls = 0;
    await tester.pumpWidget(
      page(
        (AppConfig config) {},
        backupDirectory: r'D:\神算子备份',
        backupStatusLine: '上次备份：从未',
        onBackupNow: () {
          calls++;
          return gate.future;
        },
      ),
    );

    await openData(tester);
    await tester.ensureVisible(find.byKey(const Key('setting-backup-now')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('setting-backup-now')));
    await tester.pump();

    expect(find.text('备份中…'), findsOneWidget);
    expect(find.text('立即备份'), findsNothing);
    await tester.tap(find.byKey(const Key('setting-backup-now')));
    await tester.pump();
    expect(calls, 1, reason: '进行中的重复点击必须被页面拦住');

    gate.complete(const BackupOutcome.ok(r'D:\神算子备份\a.db'));
    await tester.pump();
    await tester.pump();
    expect(find.text('立即备份'), findsOneWidget);
  });

  // ---- 多设备同步（§AH · AH-A；原 §AG-6「开发中」占位已换成实装）----

  testWidgets('库没就绪时不装作能用：整段显示「暂时用不了」', (WidgetTester tester) async {
    await tester.pumpWidget(page((AppConfig _) {}, hostService: null));
    await tester.pumpAndSettle();
    await openSync(tester);

    expect(find.text('多设备同步'), findsOneWidget);
    expect(find.textContaining('数据目录还没准备好'), findsOneWidget);
    // 不给假入口
    expect(find.byKey(const Key('host-service-switch')), findsNothing);
  });

  testWidgets('库就绪时出现真正的开关，且默认关（§AH 遗漏 5）', (WidgetTester tester) async {
    final Db db = Db.openInMemory();
    final HostServiceController hostService = HostServiceController(
      db: db,
      identities: HostIdentityStore.inMemory(),
      ports: const PortRange(start: 17970, end: 17979),
      detectLocalIp: () async => '192.168.1.7',
    );
    addTearDown(() async {
      await hostService.stop();
      db.close();
    });

    await tester.pumpWidget(page((AppConfig _) {}, hostService: hostService));
    await tester.pumpAndSettle();
    await openSync(tester);

    expect(find.text('多设备同步'), findsOneWidget);
    expect(
      tester.widget<Switch>(find.byKey(const Key('host-service-switch'))).value,
      isFalse,
    );
    expect(find.text('已关闭'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  // 附录 B（`docs/ui-review-2026-10-21.md`）：设置页 原先**没有**大字号断言。
  // 批 3 第 18 条：前 17 项「尺寸随缩放派生」改造的机械护栏 —— 先立护栏再动尺寸。
  testWidgets('大字号（2.0）：设置页不溢出', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(960, 1000);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(page((AppConfig config) {}));
    await tester.pumpAndSettle();

    expect(
      tester.takeException(),
      isNull,
      reason: '设置页在 2.0 档下溢出（附录 B 点名的结构：固定宽度 / 固定断点 / 顶部 Row）',
    );
  });

  // ------------------------------------------------------------ #40 余项（2026-11-19）
  //
  // 「手动刷新」：用户发现数字不对时要有出口，不能让他自己猜「切页会刷新」。
  // 依赖注入 `null` ⇒ **整块不显示**（点了没反应的按钮比不显示更糟）。
  testWidgets('立即刷新数据：点了就回调；没有能力时整块不显示', (WidgetTester tester) async {
    int refreshed = 0;
    await tester.pumpWidget(page((_) {}, onRefreshNow: () => refreshed++));
    await tester.pumpAndSettle();

    await openData(tester);
    final Finder button = find.byKey(const Key('setting-refresh-now'));
    expect(button, findsOneWidget);
    // 设置页比 800×600 的测试屏长 —— 先滚到看得见的位置再点（否则 tap 落空）
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pump();
    expect(refreshed, 1, reason: '按钮必须真的叫宿主刷新，不能只是画个样子');

    // 壳不支持（手机壳 / 单跑）⇒ 不显示
    await tester.pumpWidget(page((_) {}));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('setting-refresh-now')), findsNothing);
  });

  // ------------------------------------------------------------ 宽屏上限（2026-11-25）
  testWidgets('宽屏 1916：标题左边缘 = 418（内容 1080 居中）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1916, 790);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(page((AppConfig _) {}));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('设置')).left, closeTo(418, 1.5));
  });

  // ------------------------------------------------------------ 关于（2026-11-28 乙案）
  //
  // 用户裁定：只把「关于/版本/许可」搬到 `AboutPage`，设置主页留一个入口，
  // **零全局状态**（版本由构造函数传进去）。
  testWidgets('关于：设置页有入口，点进去是 AboutPage，版本/许可/源码都在', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(page((AppConfig _) {}));
    await tester.pumpAndSettle();

    final Finder entry = find.byKey(const Key('settings-open-about'));
    // 入口在页面底部 —— 先滚到它。用 `ensureVisible` 而不是 `scrollUntilVisible`：
    // 设置页里不止一个 Scrollable（同步面板 / 下拉都有），后者要求 scrollable 唯一，
    // 实测抛 Bad state: Too many elements。
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    expect(entry, findsOneWidget);

    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(AboutPage), findsOneWidget);
    // 门户结构（2026-11-28 重构）：六个入口 + 版本行含 schema
    for (final String key in <String>[
      'about-license',
      'about-third-party',
      'about-developers',
      'about-thanks',
      'about-postscript',
      'about-source',
    ]) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: '关于页缺少入口：$key');
    }
    expect(
      tester.widget<Text>(find.byKey(const Key('about-version'))).data,
      contains('schema v'),
      reason: '版本行要带数据格式版本（报障时要说的信息）',
    );

    // 返回设置页：导航闭合（不是替换整棵树）
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(AboutPage), findsNothing);
    expect(find.byKey(const Key('settings-open-about')), findsOneWidget);
  });
}

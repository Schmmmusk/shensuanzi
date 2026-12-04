/// 设置页：界面缩放（五档 + 重置）+ 店名 + 数据安全区（含备份）。
///
/// ⚠️ **备份只在桌面显示**（#46，2026-10-14）：手机壳由 `app_shell.dart`
/// 的共享装配把备份参数置 `null`（手机主库是空壳，备份它 = 假安全），
/// 手机的数据安全出口 = 「导出本机数据文件」。
///
/// ## 裁定落点（`docs/reply_review.md` §AC + §AE）
///
/// - **SC-1**：缩放是**全局文字缩放**（`TextScaler`，中老年用户的本命功能）+
///   导航宽度联动；**必须有「重置」按钮**（调到 200% 发现乱了一键恢复，遗漏 2）
/// - **SC-2**：店名 ≤ 20 字符，显示在概览页顶部（本页只采集）
/// - **遗漏 1（数据安全区）**：位置 / 备份目录 + 「打开文件夹」按钮 ——
///   用户想看那里有什么，让看不让点是纯粹的挫败。
/// - **§AE-5**：「上次备份：时间（来源）」+ 需要提醒时**红字**
///   （超 3 天没备份，**或最近一次备份没成功** —— 遗漏 2）；状态行可点开目录
/// - **§AE 遗漏 5**：手动备份的结果用 SnackBar 说（成功带完整路径）
/// - **§AE 遗漏 6**：第一次进设置页的人不知道「上次备份：从未」是什么意思
///   —— 补两行说明，并把 §AE-1 的技术承诺（**普通数据库文件**）写进界面
/// - **§AE 遗漏 11**：点了「立即备份」立刻禁用 +「备份中…」
/// - 修改**立即生效**：`onChanged` 回调把新 `AppConfig` 交给宿主
///   （`ShensuanziApp` setState + `configStore.save`），不等「保存」按钮
///   —— 这类偏好不需要确认动作
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

import 'about_page.dart';
import 'settings_data_page.dart';
import 'settings_sync_page.dart';
import 'settings_ui_page.dart';
import 'emphasized_text.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';

import 'notice.dart';
import 'page_width.dart';

/// 设置页。
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.config,
    required this.configStore,
    this.backupDirectory,
    this.backupStatusLine,
    this.backupNeedsAttention = false,
    this.onBackupNow,
    this.hostService,
    this.dataPathsNote,
    this.hostSyncNote,
    this.onExportBackup,
    this.onMigrateData,
    this.onChangeBackupLocation,
    this.mobileSync,
    this.onScanPair,
    this.onSyncNow,
    this.onRefreshNow,
    this.onConfigSaveFailure,
    this.dbPath,
    this.exports,
    this.onOpenDocument,
    required this.onChanged,
  });

  /// 当前配置（宿主持有真相，本页只编辑）
  final AppConfig config;

  /// 配置的读写入口（改完立即 `save` + 回调宿主）
  final AppConfigStore configStore;

  /// 数据库路径（期末对账用；`null` = 不显示该入口）
  final String? dbPath;

  /// 导出入口（期末对账 CSV）
  final ExportSink? exports;

  /// 差异行 → 单据详情
  final Future<void> Function(BuildContext context, String documentId)?
  onOpenDocument;

  /// 备份目录（宿主从 `DataLocation` 带来；`null` = 不显示该行）
  final String? backupDirectory;

  /// 「上次备份：…」整行文案（纯 Dart 的 `backupStatusLine` 给；
  /// `null` = 备份不可用 → 整块不显示）
  final String? backupStatusLine;

  /// 超 3 天没备份 → 状态行标红（AE-5）
  final bool backupNeedsAttention;

  /// 「立即备份」；`null` = 不可用 → 不显示按钮（空按钮比不做糟）
  final Future<BackupOutcome> Function()? onBackupNow;

  /// 主机同步服务（§AH · AH-A）。`null` = 库没开起来 / 页面在测试里单跑
  /// ⇒ 整块显示「不可用」而不是装作能用（与 `backupStatusLine` 同款判定）。
  final HostServiceController? hostService;

  /// 数据区路径行的替代文案（§BH·六 B1c：Android 私有目录用户打不开，
  /// 「打开」按钮无效 ⇒ 显示友好文案、隐藏两行路径）。`null` = 桌面（零变化）。
  final String? dataPathsNote;

  /// 多设备同步区的替代文案（§BH·六 B1c：Android 是**客户端**，不做主机 ——
  /// 显示「到电脑上开主机、手机扫码」的引导）。`null` = 桌面（hostService 面板）。
  final String? hostSyncNote;

  /// 「导出本机数据文件」（§BH·六 B1c 的入口；**2026-10-07 按 `docs/reply.md`
  /// §4 B 方案改口径** —— 改名为「导出本机数据文件」、带上未同步队列、
  /// 并在副标题里说清「账本在电脑主机上」）。
  /// 宿主实现（打包含镜像库 + 队列清单 → 交给系统分享面板），
  /// 返回给用户看的结果文案；`null` = 不显示入口（桌面备份在兄弟目录，直接可拷）。
  final Future<String> Function()? onExportBackup;

  /// 「更改数据位置」（§BK·三，2026-10-05 裁定）：完整流程（选位置 → 确认 →
  /// 进度 → 迁移 → 重开库）都在宿主（`app.dart`）。`null` = 不显示按钮
  /// （Android 私有目录改不了 / 测试单跑）。
  final Future<void> Function()? onMigrateData;

  /// **更改备份位置**（2026-10-22 用户实测：备份目录不可写时没有出路）。
  /// `null` = 不显示「更改」（手机端 / 测试单跑）。
  final VoidCallback? onChangeBackupLocation;

  /// 手机端同步服务（§BL·三）。非 `null` ⇒ 多设备区显示**移动面板**
  /// （扫码 / 已连接信息 / 立即同步），取代桌面端的 hostService 面板。
  final MobileSyncService? mobileSync;

  /// 「扫码连接主机」（宿主：推扫码页 + 完成后重建页面）
  final Future<void> Function()? onScanPair;

  /// 「立即同步」（宿主：遮罩 + syncNow + 完成后重建页面 —— 裁定 ⑦）
  final Future<void> Function()? onSyncNow;

  /// **手动刷新数据**（#40 余项，2026-11-19）：让壳把「会缓存」的页面重查一遍。
  ///
  /// `null` = 当前壳没有这个能力（手机壳 / 测试单跑）⇒ 整块不显示 ——
  /// 显示一个点了没反应的按钮比不显示更糟。
  final VoidCallback? onRefreshNow;

  /// **配置写盘失败**时把原始异常交给宿主记日志（N-f 站点 9，2026-11-05 裁定甲）。
  /// `null` = 不记（测试）⇒ 界面**不许**提「日志」（裁定 ③：不许指路到
  /// 一个不存在的日志）。
  final void Function(Object error, StackTrace stack)? onConfigSaveFailure;

  /// 任何修改都会回调（宿主据此热应用缩放 / 店名）
  final void Function(AppConfig config) onChanged;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  /// **本页的当前生效配置** —— 每次修改基于它，否则连续改两项
  ///（先缩放再店名）会互相覆盖。
  ///
  /// ⚠️ 它必须能被**父层回灌**（见 [didUpdateWidget]）：2026-10-21 的
  /// P0-1 就是「只初始化一次、父层换了也不管」—— 迁移数据位置后改任何设置
  /// 都会把 `data_directory` 写回**旧路径**，用户下次启动打开旧目录。
  late AppConfig _current = widget.config;

  /// **父层换了配置 ⇒ 回灌本页快照**（2026-10-21，§CV·八十 P0-1）。
  ///
  /// 触发场景：迁移数据位置后 `app.dart` 用 `copyWith(dataDirectory: 新路径)`
  /// 推一份新配置下来 —— 若本页还抱着旧快照，`_apply` 就会把旧路径写回
  /// `config.json`，等于把迁移撤销了（数据在新目录、软件看旧目录）。
  ///
  /// ⚠️ 为什么不让 `_apply` 直接基于 `widget.config`：连续改两项时
  /// （先缩放、紧接着改店名）父层可能还没重建，用 `widget.config` 会把
  /// 第一项覆盖掉。**`_current` 负责「连续编辑累积」，本方法负责「父层为准」**。
  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.config, oldWidget.config)) {
      _current = widget.config;
    }
  }

  void _apply(AppConfig newConfig) {
    // 2026-10-22/23（用户实测三轮）：**保存失败必须说出来，而且不能让
    // 「告知」本身再失败**。两个踩过的坑：
    // ① 原来是「先 setState 再 save」—— save 抛异常时界面已经变了，
    //    用户看到「选了没反应」；
    // ② 第一版修法在 catch 里**先调 onChanged 再弹 SnackBar**，而
    //    onChanged 内部还有一次 save，它再抛就把 SnackBar 吞了。
    // 现在：先弹消息、再通知宿主，两步各自独立。
    setState(() => _current = newConfig);
    try {
      widget.configStore.save(newConfig);
      widget.onChanged(newConfig);
    } catch (error, stack) {
      // 2026-10-23（用户复测：N=4、文件没写、**也没弹消息**）：
      // 原来的顺序是「先 onChanged 再弹 SnackBar」—— 而 onChanged 内部
      // 还有一次 `_configStore.save`，它再抛一次就把 SnackBar 吞了。
      // ⇒ 用户看到「选了什么都没发生」，而我们什么都看不到。
      // 现在：**先告诉用户，再通知宿主**，两步各自独立。
      //
      // N-f 站点 9（2026-11-05 裁定甲）：原来这里拼 `$error` —— 里面是
      // `PathAccessException` 的英文 + **config.json 的绝对路径**。
      // 现场改走日志（`onConfigSaveFailure`），界面留「改动会不会丢」这句
      // 真正要紧的话 —— 用户关心的是「我刚才选的还在不在」，不是 errno。
      widget.onConfigSaveFailure?.call(error, stack);
      showSnack(
        context,
        SnackBar(
          content: EmphasizedText(
            '${unexpectedFailureAdvice(error, logged: widget.onConfigSaveFailure != null, lead: '没能存到磁盘。')}\n'
            '这次的改动**现在已生效**，但重启软件后会变回原来的设置。',
          ),
          duration: const Duration(seconds: 10),
        ),
      );
      try {
        widget.onChanged(newConfig);
      } catch (_) {
        // 宿主那边失败也不该把已经弹出来的消息收回去
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Color secondary = theme.textTheme.bodySmall?.color ?? Colors.black54;

    // 2026-11-25（批 B·1 续）：宽屏内容上限 1080，滚动体全宽（滚轮处处有效）。
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double inset = pageContentInset(constraints.maxWidth);
            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(inset, 16, inset, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('设置', style: theme.textTheme.titleLarge),
                  const SizedBox(height: 16),

                  // ---- 入口列表（2026-11-30 设置页拆分·步 1）----
                  //
                  // 设置页原来是「一页 6 块」，找一项要滚半天。现在先是**目录**：
                  // 一行一个入口，子页只拿自己需要的参数（用户裁定·甲：显式构造）。
                  _Section(
                    title: '设置项',
                    children: <Widget>[
                      ListTile(
                        key: const Key('settings-open-ui'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.format_size,
                          color: theme.colorScheme.primary,
                        ),
                        title: const Text('界面'),
                        subtitle: Text(
                          '字号 ${_current.uiScale.label} · 店名 · 图表说法',
                          style: TextStyle(height: 1.6, color: secondary),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (BuildContext _) => SettingsUiPage(
                              config: _current,
                              onApply: _apply,
                            ),
                          ),
                        ),
                      ),
                      ListTile(
                        key: const Key('settings-open-data'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.folder_outlined,
                          color: theme.colorScheme.primary,
                        ),
                        title: const Text('数据与备份'),
                        subtitle: Text(
                          '数据位置 · 备份 · 导出 · 刷新',
                          style: TextStyle(height: 1.6, color: secondary),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (BuildContext _) => SettingsDataPage(
                              config: _current,
                              backupDirectory: widget.backupDirectory,
                              backupStatusLine: widget.backupStatusLine,
                              backupNeedsAttention: widget.backupNeedsAttention,
                              dataPathsNote: widget.dataPathsNote,
                              onBackupNow: widget.onBackupNow,
                              onExportBackup: widget.onExportBackup,
                              // ⚠️ `pickDirectory` 在宿主的这两个回调里，不进子页
                              onMigrateData: widget.onMigrateData,
                              onChangeBackupLocation:
                                  widget.onChangeBackupLocation,
                              onRefreshNow: widget.onRefreshNow,
                              dbPath: widget.dbPath,
                              exports: widget.exports,
                              onOpenDocument: widget.onOpenDocument,
                            ),
                          ),
                        ),
                      ),
                      // 「手机与同步」是**下一步**的落点：禁用 + 说明，
                      // 不做"点了没反应"的假入口（内容仍在下方，功能不丢）。
                      ListTile(
                        key: const Key('settings-open-sync'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.sync_outlined,
                          color: theme.colorScheme.primary,
                        ),
                        title: const Text('手机与同步'),
                        subtitle: Text(
                          '扫码配对 · 立即同步 · 主机服务',
                          style: TextStyle(height: 1.6, color: secondary),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (BuildContext _) => SettingsSyncPage(
                              mobileSync: widget.mobileSync,
                              onScanPair: widget.onScanPair,
                              onSyncNow: widget.onSyncNow,
                              hostSyncNote: widget.hostSyncNote,
                              // ⚠️ 控制器由宿主创建/停止，本页与子页都只渲染
                              hostService: widget.hostService,
                            ),
                          ),
                        ),
                      ),
                      ListTile(
                        key: const Key('settings-open-about'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.info_outline,
                          color: theme.colorScheme.primary,
                        ),
                        title: const Text('关于'),
                        subtitle: Text(
                          AppVersion.display,
                          style: TextStyle(height: 1.6, color: secondary),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (BuildContext _) => AboutPage(
                              versionLine: AppVersion.display,
                              schemaVersion: Schema.version,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 一个小节：标题 + 内容（与帮助页同构；两页都用「标题 + 卡片内容」的形态）
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }
}

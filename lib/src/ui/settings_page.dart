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
import 'settings_ui_page.dart';
import 'app_dialog.dart';
import 'emphasized_text.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';

import 'host_service_section.dart';
import 'pairing_scan_page.dart';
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
    required this.onChanged,
  });

  /// 当前配置（宿主持有真相，本页只编辑）
  final AppConfig config;

  /// 配置的读写入口（改完立即 `save` + 回调宿主）
  final AppConfigStore configStore;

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
                            ),
                          ),
                        ),
                      ),
                      // 「手机与同步」是**下一步**的落点：禁用 + 说明，
                      // 不做"点了没反应"的假入口（内容仍在下方，功能不丢）。
                      ListTile(
                        key: const Key('settings-sync-pending'),
                        contentPadding: EdgeInsets.zero,
                        enabled: false,
                        leading: Icon(
                          Icons.sync_outlined,
                          color: theme.hintColor,
                        ),
                        title: const Text('手机与同步'),
                        subtitle: Text(
                          '下一步拆分（内容暂在本页下方）',
                          style: TextStyle(height: 1.6, color: theme.hintColor),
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

                  // ---- 多设备同步（§AH · AH-A 落地；原 §AG-6「开发中」占位在此退场）----
                  //
                  // §AG-6 当年裁定「显示一行灰字、不隐藏」：藏起来用户不会知道将来
                  // 会有这个功能。现在功能真的到了，占位换成实装 —— 那条裁定的目的
                  // （让用户看得见产品在往哪走）已完成，不是被推翻。
                  _Section(
                    title: '多设备同步',
                    children: <Widget>[
                      // §BL·三：手机端 = 客户端面板（扫码 / 已连接 / 立即同步）——
                      // 取代 B1c 时代的纯文案引导（当时功能还没到，现在是真功能）
                      if (widget.mobileSync != null)
                        _MobileSyncPanel(
                          service: widget.mobileSync!,
                          onScanPair: widget.onScanPair,
                          onSyncNow: widget.onSyncNow,
                        )
                      else if (widget.hostSyncNote != null)
                        Text(
                          widget.hostSyncNote!,
                          style: TextStyle(
                            height: 1.6,
                            color: theme.textTheme.bodySmall?.color,
                          ),
                        )
                      else if (widget.hostService == null)
                        Text(
                          '数据目录还没准备好，这个功能暂时用不了。'
                          '先把上面的数据位置设好，再回来打开它。',
                          style: TextStyle(height: 1.6, color: theme.hintColor),
                        )
                      else
                        HostServicePanel(controller: widget.hostService!),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 手机端「多设备同步」面板（§BL·三）。
///
/// 三态：未配对（扫码按钮）→ 已配对（主机信息 + 立即同步 + 忘记主机）。
/// 同步/扫码的**流程与进度**在宿主（app.dart），本面板只摆放与转发 ——
/// 结果文案经 SnackBar 展示（宿主 `_toast`）。
///
/// ⚠️ 是 **StatefulWidget**：「忘记这台主机」清掉 pairing.json 后必须
/// `setState` 重读 —— StatelessWidget 没人触发重建，界面会「仍然记得」
/// （真机踩过：§BL·落地·补 1）。
class _MobileSyncPanel extends StatefulWidget {
  const _MobileSyncPanel({
    required this.service,
    this.onScanPair,
    this.onSyncNow,
  });

  final MobileSyncService service;
  final Future<void> Function()? onScanPair;
  final Future<void> Function()? onSyncNow;

  @override
  State<_MobileSyncPanel> createState() => _MobileSyncPanelState();
}

class _MobileSyncPanelState extends State<_MobileSyncPanel> {
  /// 归档 + 重建进行中。
  ///
  /// 提案 63-② 之后，换主机那条路要先把旧镜像 `VACUUM INTO` 到归档目录
  /// （独立 isolate，镜像越大越慢）。没有这个状态的话，用户点完「重建」
  /// 到出现「已重建」之间的几秒里，按钮还是可点的 —— 连点两次就是
  /// 两次归档 + 两次重建。
  bool _rebuilding = false;

  /// 已配对时**只换地址**（D 批）：复用扫码页那个对话框，身份与令牌沿用。
  Future<void> _manualAddress() async {
    final bool? paired = await showDialog<bool>(
      context: context,
      // 这一处入口是「已配对的手机连不上，换个地址」——
      // 标题不能沿用扫码页那句「用配对码连接」，否则用户以为要重新配对
      builder: (BuildContext context) =>
          ManualAddressDialog(service: widget.service, title: '换电脑地址'),
    );
    if (paired != true || !mounted) return;
    // 地址换了 ⇒ 立刻试一次：成功就是「连上了」，失败也有中文原因可看
    await widget.onSyncNow?.call();
    // 刷新「已连接主机（ip:port）」那一行
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final PairingInfo? pairing = widget.service.pairingStore.load();
    if (pairing == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '把手机变成随身开单终端：扫一次电脑上的二维码，'
            '商品 / 往来方 / 库存就同步过来了。',
            style: TextStyle(height: 1.6),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: widget.onScanPair,
            icon: const Icon(Icons.qr_code_scanner),
            label: const Text('扫码连接主机'),
          ),
          // F14：没配对时也要能看到「以前那台主机的数据」——
          // 归档不依赖当前是否连着主机。
          const SizedBox(height: 8),
          _archiveRow(theme),
        ],
      );
    }
    final String lastSync = pairing.lastSyncAt == null
        ? '还没同步过'
        : '上次同步：${formatDateTime(pairing.lastSyncAt!)}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '已连接主机（${pairing.ip}:${pairing.port}）',
          style: const TextStyle(height: 1.6, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          lastSync,
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: <Widget>[
            FilledButton.icon(
              onPressed: widget.onSyncNow,
              icon: const Icon(Icons.sync, size: 18),
              label: const Text('立即同步'),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () async {
                // 二次确认（断开是用户可感知的状态变化）
                final bool? sure = await showDialog<bool>(
                  context: context,
                  builder: (BuildContext context) => AppDialog(
                    title: const Text('忘记这台主机？'),
                    content: const Text(
                      '手机上的数据副本会保留，但不再与电脑同步。'
                      '之后可以重新扫码连接。',
                      style: TextStyle(height: 1.6),
                    ),
                    actions: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: const Text('忘记'),
                      ),
                    ],
                  ),
                );
                if (sure == true) {
                  widget.service.forgetHost();
                  // ⚠️ 不重建 = 「仍然记得」（真机踩过）
                  if (mounted) setState(() {});
                }
              },
              child: const Text('忘记这台主机'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        // ------------------------------------------------ D 批（2026-10-27 真机验收发现）
        // **这条路径只有这里能进。** 「只换地址」要救的场景是
        // 「扫码成功、但电脑挑错了网卡 ⇒ 连不上」—— 那时手机是**已配对**状态，
        // 而扫码页只在**未配对**时出现 ⇒ `pairFromAddress` 在它本该起作用的
        // 场景里根本进不去（真机验收时发现的：设置页只有「立即同步 / 忘记主机」）。
        OutlinedButton.icon(
          key: const Key('mobile-manual-address'),
          onPressed: _manualAddress,
          icon: const Icon(Icons.keyboard_alt_outlined, size: 18),
          label: const Text('连不上？手动换地址'),
        ),
        // ------------------------------------------------ F14（2026-10-25）
        // ① 归档可见：换主机时自动把上一台主机的镜像存起来，这里给出口；
        // ② 手动重建：镜像坏了 / 数字明显不对时的兜底（错误文案早就承诺过，
        //    之前界面上没有这个按钮）。
        const SizedBox(height: 4),
        _archiveRow(theme),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('mobile-sync-rebuild'),
            onPressed: _rebuilding ? null : _rebuild,
            icon: _rebuilding
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.restore_page_outlined, size: 18),
            label: Text(_rebuilding ? '正在归档旧数据…' : '重建本机数据副本'),
          ),
        ),
      ],
    );
  }

  /// 「历史主机数据（N 份）」+ 查看入口（没有归档时只显示一行灰字，不给死按钮）
  Widget _archiveRow(ThemeData theme) {
    final List<MirrorArchiveEntry> entries = widget.service.archives();
    return Row(
      children: <Widget>[
        Expanded(
          child: Text(
            entries.isEmpty ? '历史主机数据：暂无' : '历史主机数据（${entries.length} 份）',
            style: TextStyle(
              height: 1.6,
              color: theme.textTheme.bodySmall?.color,
            ),
          ),
        ),
        if (entries.isNotEmpty)
          TextButton(
            key: const Key('mobile-sync-archives'),
            onPressed: () => _showArchives(entries),
            child: const Text('查看'),
          ),
      ],
    );
  }

  Future<void> _showArchives(List<MirrorArchiveEntry> entries) async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AppDialog(
        title: const Text('历史主机数据'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '换主机时自动把上一台主机的数据副本存在这里，'
                  '用来核对「以前那台电脑上有什么」。它不参与现在的同步。',
                  style: TextStyle(height: 1.6),
                ),
                const SizedBox(height: 12),
                for (final MirrorArchiveEntry entry in entries)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text('主机 ${entry.hostId}'),
                    subtitle: Text(
                      formatDateTime(entry.archivedAt.millisecondsSinceEpoch),
                    ),
                    trailing: TextButton(
                      onPressed: () => _deleteArchive(dialogContext, entry),
                      child: const Text('删除'),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteArchive(
    BuildContext dialogContext,
    MirrorArchiveEntry entry,
  ) async {
    final bool? sure = await showDialog<bool>(
      context: dialogContext,
      builder: (BuildContext c) => AppDialog(
        title: const Text('删除这份历史数据？'),
        content: Text(
          '「主机 ${entry.hostId}」在 '
          '${formatDateTime(entry.archivedAt.millisecondsSinceEpoch)} 的副本'
          '会被删掉，删了就找不回来了。',
          style: const TextStyle(height: 1.7),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (sure != true) return;
    widget.service.archive.delete(entry.directory);
    // ⚠️ 用的是 `dialogContext`，就必须查它的 `mounted`（查 State 的 mounted
    // 是"不相关的守卫"，analyzer 会报 use_build_context_synchronously）
    if (!dialogContext.mounted) return;
    Navigator.pop(dialogContext);
    setState(() {});
  }

  Future<void> _rebuild() async {
    final bool? sure = await showDialog<bool>(
      context: context,
      builder: (BuildContext c) => AppDialog(
        title: const Text('重建本机数据副本？'),
        content: const Text(
          '会先把现在这份副本归档（在「历史主机数据」里能看到），'
          '再从电脑重新拉一份完整的。\n\n'
          '你还没传上去的单不会丢 —— 它们会变成「待重试」，'
          '需要你在同步队列里确认后再发。',
          style: TextStyle(height: 1.7),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('重建'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    // 归档是 `VACUUM INTO`（提案 63-②），要等；期间把按钮锁住
    setState(() => _rebuilding = true);
    int held;
    try {
      held = await widget.service.rebuildLocalCopy();
    } finally {
      if (mounted) setState(() => _rebuilding = false);
    }
    if (!mounted) return;
    showSnack(
      context,
      SnackBar(
        content: Text(
          held > 0 ? '本机副本已重建，$held 条未同步的单已挂起；正在从电脑重新拉取' : '本机副本已重建，正在从电脑重新拉取',
        ),
        duration: const Duration(seconds: 6),
      ),
    );
    await widget.onSyncNow?.call();
    if (mounted) setState(() {});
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

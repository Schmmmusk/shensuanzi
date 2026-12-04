/// **设置 · 数据与备份**（2026-11-30，设置页拆分·步 2）。
///
/// 从 `settings_page.dart` 搬过来的两块：数据（位置 / 备份位置 / 立即备份 / 导出）
/// 与数据刷新。
///
/// ## 插件调用不出这个门
///
/// `pickDirectory`（全项目唯一调 Flutter 插件选目录的地方）**仍在最顶层** ——
/// 它藏在宿主传下来的 `onMigrateData` / `onChangeBackupLocation` 回调里；
/// 本页只摆按钮、显示路径、把点击交回去。
///
/// ⚠️ 本页唯一的"副作用"是 `_openFolder`（起 explorer 打开文件夹），那是桌面系统
/// 调用、不是插件，放在这里不破坏上面那条纪律。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'reconcile_page.dart';

import 'notice.dart';

/// 设置 · 数据与备份子页。
class SettingsDataPage extends StatefulWidget {
  const SettingsDataPage({
    super.key,
    required this.config,
    this.backupDirectory,
    this.backupStatusLine,
    this.backupNeedsAttention = false,
    this.dataPathsNote,
    this.onBackupNow,
    this.onExportBackup,
    this.onMigrateData,
    this.onChangeBackupLocation,
    this.onRefreshNow,
    this.dbPath,
    this.exports,
    this.onOpenDocument,
  });

  /// 当前配置（父页持有真相；本页只读 `dataDirectory`）
  final AppConfig config;
  final String? backupDirectory;
  final String? backupStatusLine;
  final bool backupNeedsAttention;
  final String? dataPathsNote;

  /// 数据库路径（期末对账要用它单开**只读连接**；`null` = 不显示该入口）
  final String? dbPath;

  /// 导出入口（期末对账的 CSV）
  final ExportSink? exports;

  /// 点差异行 → 单据详情
  final Future<void> Function(BuildContext context, String documentId)?
  onOpenDocument;

  /// 「立即备份」—— 宿主提供（真实备份实现）
  final Future<BackupOutcome> Function()? onBackupNow;

  /// 「导出本机数据文件」—— 宿主提供（手机端才接）
  final Future<String> Function()? onExportBackup;

  /// 「更改数据位置」—— **`pickDirectory` 在宿主的这个回调里**
  final Future<void> Function()? onMigrateData;

  /// 「更改备份位置」—— 同上
  final VoidCallback? onChangeBackupLocation;

  /// 「立即刷新数据」
  final VoidCallback? onRefreshNow;

  @override
  State<SettingsDataPage> createState() => _SettingsDataPageState();
}

class _SettingsDataPageState extends State<SettingsDataPage> {
  /// 「立即备份」进行中（遗漏 11：禁用 + 文案，先给反馈再谈并发）
  bool _backupBusy = false;

  /// 「导出本机数据文件」进行中（§BH·六 B1c；与备份按钮同款「先禁用再谈并发」）
  bool _exporting = false;

  /// 手动「立即备份」。文案（含完整路径）来自领域层，本页不造句。
  Future<void> _backupNow() async {
    final Future<BackupOutcome> Function()? run = widget.onBackupNow;
    if (run == null || _backupBusy) return;
    setState(() => _backupBusy = true);
    final BackupOutcome outcome = await run();
    // ⚠️ **不能**在这里 `if (!mounted) return;`（2026-11-10 第四次真机 P1）：
    // 备份要十几秒，用户切走是常态 —— 那句 return 会让「备份成功」**永远不出现**
    // （现场 19:44:45 已复现）。所以状态只在还在页面上时更新，通知一定发出去：
    // 走应用级 messenger，页面 dispose 了也能播。
    if (mounted) setState(() => _backupBusy = false);
    // 遗漏 5：SnackBar 带完整路径（用户可立刻复制到文件管理器）
    showAppSnack(
      SnackBar(
        content: Text(backupOutcomeMessage(outcome)),
        duration: const Duration(seconds: 4),
      ),
      fallback: mounted ? context : null,
    );
  }

  /// 「导出本机数据文件」（§BH·六 B1c 的入口；文案与打包内容见宿主
  /// `_exportBackupMobile`）。返回的文案直接进 SnackBar（与「立即备份」同款反馈）。
  Future<void> _exportBackup() async {
    final Future<String> Function()? run = widget.onExportBackup;
    if (run == null || _exporting) return;
    setState(() => _exporting = true);
    // ⚠️ **必须兜住一切异常** —— 真机教训：file_selector 在 Android 不支持
    // 「选保存位置」，抛出后 `_exporting` 永远 true（只剩转圈）。
    String message;
    try {
      message = await run();
    } catch (error) {
      // #43：兜底双故障路径（回调内部已各自记日志）⇒ 这里只给分类文案
      message = localFileFailureAdvice(error);
    }
    if (!mounted) return;
    setState(() => _exporting = false);
    showSnack(
      context,
      SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
    );
  }

  /// 用系统文件管理器打开文件夹（Windows；打开失败静默 —— 不打断用户）
  Future<void> _openFolder(String path) async {
    try {
      await Process.run('explorer', <String>[path]);
    } catch (_) {
      // explorer 打不开（路径失效等）不影响页面
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('数据与备份')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // ---- 数据安全区（遗漏 1 + §AE-5 / 遗漏 5、6、11）----
                _Section(
                  title: '数据',
                  children: <Widget>[
                    // §BH·六 B1c：Android 私有目录用户打不开，「打开」按钮无效
                    // ⇒ 显示友好文案、隐藏两行路径（桌面 `null` = 零变化）
                    if (widget.dataPathsNote != null)
                      Text(
                        widget.dataPathsNote!,
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      )
                    else if (widget.config.dataDirectory != null) ...<Widget>[
                      _FolderRow(
                        label: '数据位置',
                        path: widget.config.dataDirectory!,
                        onOpen: () => _openFolder(widget.config.dataDirectory!),
                        onChange: widget.onMigrateData,
                      ),
                      if (widget.backupDirectory != null) ...<Widget>[
                        const SizedBox(height: 8),
                        _FolderRow(
                          label: '备份位置',
                          path: widget.backupDirectory!,
                          onOpen: () => _openFolder(widget.backupDirectory!),
                          // 2026-10-22：备份目录不可写时，用户**必须**有路可走
                          onChange: widget.onChangeBackupLocation,
                        ),
                      ],
                      const SizedBox(height: 8),
                    ],
                    if (widget.backupStatusLine != null) ...<Widget>[
                      const SizedBox(height: 4),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              widget.backupStatusLine!,
                              style: TextStyle(
                                height: 1.6,
                                // AE-5：超 3 天没备份 → 红字（数据安全要看得见）
                                color: widget.backupNeedsAttention
                                    ? theme.colorScheme.error
                                    : null,
                                fontWeight: widget.backupNeedsAttention
                                    ? FontWeight.w700
                                    : null,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (widget.onBackupNow != null)
                            FilledButton.icon(
                              key: const Key('setting-backup-now'),
                              onPressed: _backupBusy ? null : _backupNow,
                              icon: const Icon(Icons.save_alt, size: 18),
                              label: Text(_backupBusy ? '备份中…' : '立即备份'),
                            ),
                        ],
                      ),
                    ],
                    // §BH·六 B1c 的入口；**2026-10-07 按 `docs/reply.md` §4
                    // B 方案改口径**：卸载 = 手机侧数据全丢，但账本的权威副本
                    // 在电脑主机上 —— 手机端真正保命的是「还没推给主机的单」，
                    // 所以这个出口带上队列，且**不叫备份**
                    // 2026-12-04（提案 67）：期末对账入口。
                    // 放在「数据」区是对的 —— 它是"检查我这台机器的账"，
                    // 与备份/刷新同一族，不是日常经营操作。
                    if (widget.dbPath != null) ...<Widget>[
                      const SizedBox(height: 4),
                      ListTile(
                        key: const Key('setting-reconcile'),
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.fact_check_outlined),
                        title: const Text(
                          '期末对账',
                          style: TextStyle(height: 1.6),
                        ),
                        subtitle: Text(
                          '把库存、资金、往来、核销四本账对一遍，'
                          '看看有没有对不上的地方（只读，不改数据）。',
                          style: TextStyle(
                            height: 1.6,
                            color: theme.textTheme.bodySmall?.color,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (BuildContext context) => ReconcilePage(
                              dbPath: widget.dbPath!,
                              exports: widget.exports,
                              onOpenDocument: widget.onOpenDocument,
                            ),
                          ),
                        ),
                      ),
                    ],
                    if (widget.onExportBackup != null) ...<Widget>[
                      const SizedBox(height: 4),
                      ListTile(
                        key: const Key('setting-export-backup'),
                        contentPadding: EdgeInsets.zero,
                        leading: _exporting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.upload_file_outlined),
                        title: Text(
                          _exporting ? '导出中…' : '导出本机数据文件',
                          style: const TextStyle(height: 1.6),
                        ),
                        subtitle: Text(
                          // B 方案（2026-10-07，docs/reply.md §4）：**不叫备份** ——
                          // 叫备份会让用户以为「手机上有备份，电脑坏了也没事」
                          '你的账本在电脑主机上，手机丢了不影响账。\n'
                          '这个文件只用来排查问题；里面会带上还没传过去的单。',
                          style: TextStyle(
                            height: 1.6,
                            color: theme.textTheme.bodySmall?.color,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _exporting ? null : _exportBackup,
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      // 遗漏 6：第一次看到「上次备份：从未」的人要知道这是什么，
                      // 以及「数据永远属于他」（§AE-1 的技术承诺写进界面）
                      '每天首次打开软件会自动备份一次。\n'
                      '备份文件是普通的数据库文件，可以用任何 SQLite 工具打开。',
                      style: TextStyle(
                        height: 1.6,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                    ),
                    const SizedBox(height: 4),
                    // **TM-2（2026-11-10 裁定）**：备份是**明文**文件，必须当面说清，
                    // 并给「怎么办」——只说「有风险」而不说往哪放，等于没说。
                    //
                    // 为什么放在这里而不是弹窗：这是**常驻事实**，不是一次性的确认；
                    // 用户过两周换了个共享盘，不会再有弹窗提醒他。
                    Text(
                      key: const Key('setting-backup-plaintext-hint'),
                      '⚠️ 备份是明文文件（没有加密）：别放在共享文件夹或网盘同步目录里，'
                      '放在只有你能进的文件夹，或拷到自己的 U 盘收好。',
                      style: TextStyle(
                        height: 1.6,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                    ),
                  ],
                ),

                // ---- 数据刷新（#40 余项，2026-11-19）----
                //
                // 为什么要有「手动刷新」：多数刷新是自动的（主机落库 → 壳递增
                // `remoteVersion` → 缓存页面自己重查）。但用户遇到「数字看着不对」
                // 时**没有出口** —— 只能自己发现「切到别的页再切回来就会变」。
                // 一个按钮比让他猜便宜得多。
                //
                // **刻意不做「定时刷新」**（原 #40 的另一半）：主机的落库有回调
                // 兜着，而每 N 分钟轮询要在 26 万单的库上付一次 ~225 ms 的 SQL
                //（`docs/proposals/冷库页面成本-方案.md` §1.2 实测），还会在用户
                // 低头算账时重绘。判定「用不上且有害」，登记在台账，不悄悄跳过。
                if (widget.onRefreshNow != null)
                  _Section(
                    title: '数据刷新',
                    children: <Widget>[
                      Text(
                        '手机推上来的数据、别处改过的账，一般会自动刷新。\n'
                        '如果数字看着不对，点一下这里重新读一遍 —— 不会改筛选，也不会跳页。',
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          key: const Key('setting-refresh-now'),
                          onPressed: widget.onRefreshNow,
                          icon: const Icon(Icons.refresh),
                          label: const Text('立即刷新数据'),
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 一个小节：标题 + 内容
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 2026-11-30（用户裁定·第二步）：小节 = 标题 + 浅灰卡片，与界面/同步子页同款
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(title, style: theme.textTheme.titleMedium),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest.withValues(
                alpha: 0.35,
              ),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: theme.dividerColor, width: 0.8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );
  }
}

/// 数据安全区的一行：路径 + 「打开文件夹」按钮
class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.label,
    required this.path,
    required this.onOpen,
    this.onChange,
  });

  final String label;
  final String path;
  final VoidCallback onOpen;

  /// 「更改」（§BK·三）；`null` = 不显示（备份位置跟随数据目录走，v1 不单独改）
  final VoidCallback? onChange;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Row(
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(label, style: const TextStyle(height: 1.6)),
              Text(
                path,
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (onChange != null) ...<Widget>[
          OutlinedButton.icon(
            onPressed: onChange,
            icon: const Icon(Icons.drive_file_move_outline, size: 18),
            label: const Text('更改'),
          ),
          const SizedBox(width: 8),
        ],
        OutlinedButton.icon(
          onPressed: onOpen,
          icon: const Icon(Icons.folder_open, size: 18),
          label: const Text('打开'),
        ),
      ],
    );
  }
}

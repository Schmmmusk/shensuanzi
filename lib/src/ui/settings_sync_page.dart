/// **设置 · 手机与同步**（2026-11-30，设置页拆分·步 3，也是最后一块）。
///
/// 搬过来的东西：多设备同步区（手机端 = 客户端面板；桌面端 = 主机服务面板）。
///
/// ## 依赖全部构造传入
///
/// - `mobileSync` / `onScanPair` / `onSyncNow` —— 手机端那套的入口；
/// - `hostService` —— 桌面端主机面板的控制器（**不由本页创建/停止**，
///   生命周期仍归宿主，本页只渲染）；
/// - `hostSyncNote` —— 手机端"为什么只能当终端"的替代文案。
///
/// 本页**不碰磁盘、不读写配对文件**：那些都在 `MobileSyncService` 里，
/// 由宿主注入。
library;

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

import 'package:shensuanzi_host/shensuanzi_host.dart';

import 'app_dialog.dart';
import 'notice.dart';
import 'pairing_scan_page.dart';
import 'host_service_section.dart';

/// 设置 · 手机与同步子页。
class SettingsSyncPage extends StatelessWidget {
  const SettingsSyncPage({
    super.key,
    this.mobileSync,
    this.onScanPair,
    this.onSyncNow,
    this.hostSyncNote,
    this.hostService,
  });

  /// 手机端客户端面板的服务（桌面为 `null`）
  final MobileSyncService? mobileSync;

  /// 「扫码配对」
  final Future<void> Function()? onScanPair;

  /// 「立即同步」
  final Future<void> Function()? onSyncNow;

  /// 手机端替代文案（§BH·六 B1c）
  final String? hostSyncNote;

  /// 桌面端主机服务控制器（**生命周期归宿主**）
  final HostServiceController? hostService;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('手机与同步')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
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
                    if (mobileSync != null)
                      _MobileSyncPanel(
                        service: mobileSync!,
                        onScanPair: onScanPair,
                        onSyncNow: onSyncNow,
                      )
                    else if (hostSyncNote != null)
                      Text(
                        hostSyncNote!,
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      )
                    else if (hostService == null)
                      Text(
                        '数据目录还没准备好，这个功能暂时用不了。'
                        '先把上面的数据位置设好，再回来打开它。',
                        style: TextStyle(height: 1.6, color: theme.hintColor),
                      )
                    else
                      HostServicePanel(controller: hostService!),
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
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 2026-11-30（用户裁定·第二步）：子页原来是"一大片平铺"，读起来累。
          // 每个小节 = 标题 + **浅灰卡片**（浅底 + 细边 + 圆角），与开单页收银台同款语言。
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

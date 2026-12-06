/// 手机端同步服务（§BL·二，2026-10-05 裁定）—— 把 core 的 `SyncClient`、
/// 镜像库、配对凭据串成**一个入口**：`syncNow()`。
///
/// ## 镜像库（裁定 ④）
///
/// 路径 `<应用私有目录>/mirror/shensuanzi_mirror.db`，`Db.open` 时
/// `foreignKeys: false`（`SyncClient` 构造函数有毒丸守卫，开着会直接拒绝）。
///
/// ## 镜像重建（`schema_migration.md` §六，逻辑在 `SyncClient.rebuildMirror`）
///
/// `/api/health` 返回主机的 `schema_version`；**主机版本比镜像高** ⇒ 客户端
/// 不做迁移（镜像是派生数据）⇒ drop 九表重建 + 游标清零，本次 pull 从头全量拉。
///
/// ## 配对失效（§BL 裁定 ②）
///
/// 任何请求返回 **401 / 403** ⇒ 配对失效（主机重启过 / 重新生成了配对码）
/// ⇒ 返回 `SyncOutcomeKind.authExpired`，UI 引导重新扫码
/// （`forgetHost()` 清除 `pairing.json` 的动作也在本服务里）。
///
/// ## 包边界
///
/// 本文件在 `shensuanzi_app`（纯 Dart）—— **不依赖 host**（裁定）；
/// 配对载荷解析用 core 的 `PairingPayload`（§BL·一 迁入）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, Platform;

import 'package:path/path.dart' as p;
import 'package:shensuanzi_core/shensuanzi_core.dart'
    show
        Db,
        MirrorMeta,
        PairingPayload,
        SyncClient,
        SyncHttpException,
        SyncPullReport,
        SyncPushReport,
        SyncQueueDao,
        SyncQueueEntry,
        SyncQueueStatus,
        SyncQueueTriage,
        Transport,
        TransportRequest,
        TransportResponse,
        ensureSchemaIndexes,
        unexpectedFailureAdvice;

import 'http_transport.dart';
import 'sync_failure_message.dart';
import 'mirror_archive.dart';
import 'mirror_rescue.dart';
import 'recovery.dart';
import 'pairing_address.dart';
import 'pairing_store.dart';

/// 一次 `syncNow()` 的结果。
enum SyncOutcomeKind {
  /// 成功（可能带「重建了镜像」标记）
  ok,

  /// 还没配对（pairing.json 不存在）
  notPaired,

  /// 连不上主机（超时 / 拒连 —— 文案已含「怎么办」）
  unreachable,

  /// 配对失效（401 / 403）—— UI 引导重新扫码
  authExpired,

  /// 其它错误（主机 5xx / 数据异常等）
  error,
}

class SyncOutcome {
  /// 通用构造（**必须公开** —— 宿主 `app.dart` 也要能造兜底结果）
  const SyncOutcome(this.kind, this.message, {this.rebuilt = false});

  /// 成功
  const SyncOutcome.ok(this.message, {this.rebuilt = false})
    : kind = SyncOutcomeKind.ok;

  final SyncOutcomeKind kind;

  /// 给用户看的话（说「怎么办」；UI 直接展示，不造句）
  final String message;

  /// 本次是否触发了镜像重建（主机 schema 版本高于镜像）
  final bool rebuilt;
}

/// 手机端同步服务。镜像库与凭据文件由调用方注入路径（可测）。
class MobileSyncService {
  MobileSyncService({
    required this.mirrorPath,
    required this.pairingStore,
    this.transport,
    this.onError,
    int? Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// 镜像库文件路径（`<私有目录>/mirror/shensuanzi_mirror.db`，裁定 ④）
  final String mirrorPath;

  /// 配对凭据（`pairing.json`，裁定 ②：与 config 分离）
  final PairingStore pairingStore;

  /// 传输层；`null` = 生产用 [HttpTransport]（测试注入桩）
  final Transport? transport;

  /// **原始异常的唯一去处**（F15 / M15 两通道）：界面只给人话
  /// （[syncFailureMessage]），`toString()` + 栈进日志。
  /// `null` = 不记（测试 / 未装配日志的宿主）。
  final void Function(Object error, StackTrace stack, String label)? onError;

  final int? Function() _clock;

  Db? _mirror;
  bool _syncing = false;

  /// 换主机时的镜像归档（F14，2026-10-25 裁定）。落点 = 镜像库的兄弟目录 `archive/`。
  late final MirrorArchive archive = MirrorArchive(
    mirrorPath: mirrorPath,
    // 本服务的 clock 允许返回 null（测试可注入"读不到时间"），归档要一个确定的毫秒
    clock: () => _clock() ?? DateTime.now().millisecondsSinceEpoch,
  );

  /// 镜像的身份标记（哪台主机的镜像）。**判定换主机看它，不看 `pairing.json`。**
  MirrorMeta _meta() => MirrorMeta(openMirror());

  /// 生产用的传输层 —— 把原始异常接到本服务的 [onError]（界面只给人话）。
  Transport _defaultTransport() => HttpTransport(onError: onError);

  /// 打开（或创建）镜像库。库的生命周期跟随服务（app 退出时 close）。
  ///
  /// ⚠️ **先建父目录**（`mirror/`）—— sqlite3 只建文件、不建中间目录，
  /// 父目录不存在 = `SqliteException(14) unable to open database file`
  /// （真机首跑踩过：§BL·落地·补 2）。
  Db openMirror() {
    if (_mirror == null) {
      Directory(p.dirname(mirrorPath)).createSync(recursive: true);
      final Db opened = Db.open(mirrorPath, foreignKeys: false);
      // ⚠️ **自愈：补建缺失的索引**（2026-10-26 真机 P0）。
      //
      // `SyncClient.rebuildMirror()` 从前只重放建表语句，而 `DROP TABLE` 会把索引
      // 一起删掉 ⇒ 现网手机上**已经**有一个没有索引的镜像。
      // `QueryDao.recentProducts` / `recentParties` 用 `INDEXED BY`（硬提示），
      // 缺索引是直接报错 —— 现场表现就是「点『选商品』整页变错误边界」。
      //
      // `CREATE INDEX IF NOT EXISTS` 幂等，索引齐了就是空转（十几条语句，
      // 只在**首次打开镜像**时跑一次，不是每次查询）。
      ensureSchemaIndexes(opened.raw);
      _mirror = opened;
    }
    return _mirror!;
  }

  /// 当前镜像的 schema 版本（`user_version`；fresh 库 = `Schema.version`）
  int get mirrorSchemaVersion => openMirror().schemaVersion;

  /// 「忘记这台主机」/ 配对失效后的重置
  void forgetHost() {
    pairingStore.clear();
  }

  /// 手动「重建本机数据副本」（F14 的 UI 出口）。
  ///
  /// 与换主机的区别：**身份不变**（还是同一台主机）⇒ 不清 `mirror_meta`、
  /// 不需要重新扫码。用于「镜像坏了 / 数字明显不对 / 拉了一半」的兜底。
  ///
  /// 顺序 = 归档 → 挂起未推送队列 → 重建镜像（游标清零）⇒ 下次同步从头全量拉。
  /// 返回被挂起的队列条数（UI 用它多说一句）。
  ///
  /// `Future`：归档那一步在独立 isolate 里做（见 [resetForNewHost]）。
  Future<int> rebuildLocalCopy() async {
    final MirrorMeta meta = _meta();
    return resetForNewHost(previousHostId: meta.hostId);
  }

  /// **镜像文件打不开时的隔离恢复**（2026-10-31 用户裁定「状态 3」，`docs/reply.md` §四）。
  ///
  /// ## 与 [rebuildLocalCopy] 的关键区别
  ///
  /// [rebuildLocalCopy] 的前提是**库还能打开**（它先 `_meta()` → `openMirror()`）。
  /// 用户的原话点出了这个死角：
  ///
  /// > 设置页现有的「重建本机数据副本」也存在这个限制：它先调用 `_meta()`，
  /// > 而 `_meta()` 又会调用 `openMirror()`。镜像打不开时，甚至无法进入真正的重建步骤。
  ///
  /// 所以这条路径**一步都不碰旧库**：先复制副本抢队列 → 原件改名留档 →
  /// 建新镜像 → 回填队列 → 由调用方触发全量重拉。
  ///
  /// ## 顺序（用户裁定的六步，逐条对应）
  ///
  /// 1. 保留原数据库文件及其 `-wal`、`-shm` ⇒ [archiveBrokenDatabase]（改名，不删）
  /// 2. 对原文件的**副本**尝试抢救 `sync_queue` ⇒ [rescueMirrorQueue]
  /// 3. 保存能恢复的未同步单据、生成可分享的清单 ⇒ 调用方用 [queueRescueReport] 落盘
  /// 4. 创建新的镜像库 ⇒ [openMirror]
  /// 5. 从电脑完整拉取权威业务数据 ⇒ 调用方 `syncNow()`（新库游标为 0 ⇒ 全量）
  /// 6. 恢复能够确认归属和完整性的队列数据 ⇒ 只回填 `pending` / `failed`，
  ///    `sent`（主机已收下、本机没确认）**降级成 `pending` 重推一次** ——
  ///    推送按实体 id 幂等（`sync_protocol.md` §六），重推比漏推安全。
  ///
  /// ⚠️ **救不回来的必须说出来**：返回结果里带 `unreadableRows` 与
  /// `enqueueFailures`，UI 据此说「有 N 条没能找回」，不许假装全找回了。
  MirrorRecoveryResult recoverBrokenMirror({required String workDirectory}) {
    final PairingInfo? pairing = pairingStore.load();

    // ① 先抢队列（在副本上做，原件还没动）
    final MirrorQueueRescue rescue = rescueMirrorQueue(
      mirrorPath: mirrorPath,
      workDirectory: workDirectory,
    );

    // ② 关句柄再改名（Windows 上握着句柄改名会 EACCES）
    try {
      _mirror?.close();
    } catch (_) {
      // 关不掉也要往下走：改名失败会在下一步报出来
    }
    _mirror = null;

    // ③ 原件留档（`.db` / `-wal` / `-shm` 一起，一个字节都不删）
    final ArchiveResult archived = archiveBrokenDatabase(
      databasePath: mirrorPath,
    );
    if (!archived.ok) {
      return MirrorRecoveryResult.failure(
        rescue: rescue,
        message: archived.problem!,
      );
    }

    // ④ 新镜像 + 身份（同一台主机 ⇒ 不用重新扫码）
    int restored = 0;
    int enqueueFailures = 0;
    try {
      final Db fresh = openMirror();
      if (pairing != null) {
        MirrorMeta(fresh).writeHostId(pairing.hostId);
      }
      final SyncQueueDao queue = SyncQueueDao(fresh);
      for (final SyncQueueEntry entry in rescue.entries) {
        try {
          queue.enqueue(_requeued(entry));
          restored++;
        } catch (_) {
          enqueueFailures++;
        }
      }
    } catch (error, stack) {
      // N-f 站点 5（2026-11-05 裁定甲）：这里原本把 `$error` 直接拼进界面文案。
      // `onError` 是**本类已有的**日志出口（构造参数，`app.dart` 已接到
      // `_log.crash`）—— 之前只是**没调用**，所以「详情见日志」在本页是假话。
      // 现在：原文 + 栈进日志，界面只给人话。
      onError?.call(error, stack, '镜像重建失败');
      return MirrorRecoveryResult.failure(
        rescue: rescue,
        message: unexpectedFailureAdvice(
          error,
          logged: onError != null,
          lead: '新的数据副本建不起来。',
        ),
        archivedPath: archived.archivedPath,
      );
    }

    return MirrorRecoveryResult.ok(
      rescue: rescue,
      archivedPath: archived.archivedPath,
      restored: restored,
      enqueueFailures: enqueueFailures,
      paired: pairing != null,
    );
  }

  /// 回填时把 `sent` 降级成 `pending`（见 [recoverBrokenMirror] 第 6 步）。
  static SyncQueueEntry _requeued(SyncQueueEntry entry) => SyncQueueEntry(
    id: entry.id,
    entity: entry.entity,
    entityId: entry.entityId,
    operation: entry.operation,
    baseVersion: entry.baseVersion,
    payload: entry.payload,
    status: entry.status == SyncQueueStatus.sent
        ? SyncQueueStatus.pending
        : entry.status,
    retryCount: entry.retryCount,
    lastError: entry.lastError,
    reasonCode: entry.reasonCode,
    discarded: entry.discarded,
    createdAt: entry.createdAt,
    nextRetryAt: 0,
  );

  /// 已有的历史主机归档（设置页「历史主机数据」列表用），新 → 旧。
  List<MirrorArchiveEntry> archives() => archive.list();

  /// **换主机 = 重置同步状态**（2026-10-07 裁定，审计报告 #3 / Android 报告 ②）。
  ///
  /// ## 为什么必须重置
  ///
  /// 镜像 + 游标 + 队列都是**针对某一台主机**的状态：
  /// 游标说「这台主机已交付到哪里」，镜像是这台主机的权威快照。
  /// 换主机后继续用它们，会出现两件事故：
  ///
  /// - **漏数据**：新主机的 `seq_no` / 时间戳与旧主机毫无关系，旧游标会让
  ///   pull 从「新主机的某个中间位置」开始 ⇒ 前半截永远拉不到
  /// - **交错数据**：旧主机的镜像行还在本地，与新主机行混在一张表里
  /// - **推错机器**：离线队列里是「本来要发给旧主机」的单，
  ///   自动推送会把它发给新主机（账就记到别人店里去了）
  ///
  /// ## 怎么重置
  ///
  /// - 镜像：`rebuildMirror()`（drop 九表 + 重建 + 游标清零；`sync_queue` 不动）
  /// - 队列：**既不推也不删** —— 挂起（`failed` + 说清原因），等用户决定
  ///   （用户刚开的单是手机端唯一真正会丢的数据，见 `docs/reply.md` §4）
  ///
  /// [previousHostId] 只用于**给用户看的说明**（「原本要发给 XX 号主机」）。
  /// 返回被挂起的条目数。
  ///
  /// ## 为什么是 `Future`（2026-11-12，提案 63-②）
  ///
  /// 归档那一步是 `VACUUM INTO`（读整个镜像再写一份），纯同步重活。它原先是在
  /// **调用方的 isolate** 上跑的 —— 换主机时界面长时间不动，用户以为手机死机。
  /// 现在整段丢进独立 isolate（`MirrorArchive.snapshot` 内部 `Isolate.run`），
  /// 所以这里必须 `await`：**顺序不能变**，归档必须在重建之前完成，
  /// 否则拿到的就是一份已经被 `DROP TABLE` 清空的镜像。
  Future<int> resetForNewHost({String? previousHostId}) async {
    final Db mirror = openMirror();
    // F14（2026-10-25 用户裁定）：换主机前先把旧主机这份镜像**整份归档**到
    // `archive/<旧 hostId>-<时间>/`（含当时未推送的队列）。
    // ⚠️ 归档是**快照**、不搬走队列：队列里是用户自己开的单，留在活库里他才能
    // 在新主机上点「重试」补发（既有行为，见 `mobile_sync_service_test` 换主机用例）。
    // 归档失败不阻断（`snapshot` 内部吞异常）—— 磁盘满也要让用户能换主机。
    await archive.snapshot(hostId: previousHostId ?? 'unknown', now: _clock());
    // 先把队列挂起，再重建镜像 —— 顺序反了也一样（rebuildMirror 不碰队列），
    // 但「先挂起」保证任何中途失败都不会留下"仍会自动推给新主机"的条目
    final SyncQueueDao queue = SyncQueueDao(mirror);
    int held = 0;
    // C-2（2026-10-24，业务审查 §3.7）：用**全量**口径 —— `sent` 条目
    // （主机已收下、本机没确认）换主机后两头落空：新主机没有它、
    // `unsent()` 又排除它 ⇒ 永远停在 `sent`、永远不会再推。必须一并降级。
    for (final SyncQueueEntry entry in queue.allForHostSwitch()) {
      final bool wasSent = entry.status == SyncQueueStatus.sent;
      queue.markHeld(
        entry.id,
        reason: wasSent
            ? '这条单已经发给上一台主机'
                  '${previousHostId == null ? '' : '（主机 $previousHostId）'}'
                  '了，但本机还没确认收下。换主机后新主机没有它 —— '
                  '确认要发给现在这台主机，就在「同步队列」里点重试。'
            : '这条单是在连接上一台主机时开的'
                  '${previousHostId == null ? '' : '（主机 $previousHostId）'}'
                  '，还没有同步给它。为避免记到别的店里，已暂停自动上传 —— '
                  '确认要发给现在这台主机，就在「同步队列」里点重试。',
      );
      held++;
    }
    SyncClient(
      db: mirror,
      transport: transport ?? _defaultTransport(),
      baseUri: Uri.parse('http://127.0.0.1:1'), // 重建不需要网络
      token: '',
    ).rebuildMirror();
    return held;
  }

  /// 一次完整同步：health（连通 + 主机 schema 版本）→ 需要则重建镜像
  /// → pull（全量或增量）→ push（离线队列，B2 里通常为空）。
  ///
  /// 同一时刻只允许一个同步在跑（按钮互斥在 UI 层，这里再兜一层）。
  Future<SyncOutcome> syncNow() async {
    if (_syncing) {
      return const SyncOutcome(SyncOutcomeKind.error, '上一次同步还在进行中');
    }
    _syncing = true;
    try {
      await _activeAutoPush?.future;
      return await _syncNowInner();
    } catch (error, stack) {
      onError?.call(error, stack, '同步失败');
      // ⚠️ 顶层兜底：openMirror（SqliteException 14 = 父目录不存在 / 权限）
      // 等任何异常都必须变成结果 —— 抛出去 = 遮罩永转圈（真机两连踩）
      return SyncOutcome(SyncOutcomeKind.error, syncFailureMessage(error));
    } finally {
      _syncing = false;
      _drainAutoPush();
    }
  }

  Future<SyncOutcome> _syncNowInner() async {
    final PairingInfo? pairing = pairingStore.load();
    if (pairing == null) {
      return const SyncOutcome(SyncOutcomeKind.notPaired, '还没连接主机 —— 请先扫码配对');
    }
    final Db mirror = openMirror();
    final Transport wire = transport ?? _defaultTransport();
    final SyncClient client = SyncClient(
      db: mirror,
      transport: wire,
      baseUri: pairing.baseUri,
      token: pairing.token,
    );

    // ① health：连通性 + 主机 schema 版本（裁定 ④ 的比对源）
    final int hostSchema;
    try {
      final TransportResponse resp = await wire.send(
        TransportRequest(
          method: 'GET',
          uri: pairing.baseUri.resolve('/api/health'),
        ),
      );
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return _authExpired();
      }
      if (resp.statusCode != 200) {
        return SyncOutcome(
          SyncOutcomeKind.error,
          '主机响应异常（${resp.statusCode}）—— 请把这句话告诉技术支持',
        );
      }
      final Object? decoded = jsonDecode(resp.body);
      // jsonDecode 给的是 Map<String, dynamic> —— 别按 Object? 的 map 判
      if (decoded is! Map || decoded['schema_version'] is! int) {
        return const SyncOutcome(
          SyncOutcomeKind.error,
          '主机响应里没有版本号 —— 两端版本可能不匹配，请把这句话告诉技术支持',
        );
      }
      hostSchema = decoded['schema_version']! as int;
      // P2 #9（2026-10-24，业务审查 §3.7）：把主机的 `server_time` 记成时钟偏移 ——
      // pull 的「最近更新窗口」按它算（手机时钟歪时不至于窗口整段落空）。
      final Object? serverTime = decoded['server_time'];
      if (serverTime is int) client.recordClockOffset(serverTime);
    } on SyncHttpException catch (error) {
      return SyncOutcome(SyncOutcomeKind.unreachable, error.detail);
    } catch (error, stack) {
      onError?.call(error, stack, '同步失败（health）');
      // ⚠️ 兜底：任何非预期异常都必须变成结果 —— 抛出去 = 调用方的
      // 转圈永远停不下来（真机踩过：§BL·落地·补 1）
      return SyncOutcome(SyncOutcomeKind.error, syncFailureMessage(error));
    }

    // ② 镜像重建。两条**独立**理由：
    //    ⓐ 身份不符（F14）：镜像属于另一台主机，或老镜像没有身份但**有数据**
    //       —— 这是"扫码成功、第一次同步就撞 `UNIQUE constraint failed`"的兜底
    //       （例如 `pairing.json` 是上一版写的、没走新 `pairFromCode`）。
    //    ⓑ 主机 schema 更高（既有裁定：重建而非迁移 —— 镜像是派生数据）。
    bool rebuilt = false;
    final MirrorMeta meta = _meta();
    final String? mirrorHostId = meta.hostId;
    final bool identityMismatch = mirrorHostId == null
        ? meta.hasAnyData()
        : mirrorHostId != pairing.hostId;
    if (identityMismatch) {
      // ⚠️ 必须 `await`：归档在独立 isolate 里做（提案 63-②），
      // 且归档要的是**重建之前**那份镜像 —— 提前返回就会归档到一个空库。
      await archive.snapshot(hostId: mirrorHostId ?? 'unknown', now: _clock());
      client.rebuildMirror();
      meta.writeHostId(pairing.hostId);
      rebuilt = true;
    }
    if (hostSchema > mirror.schemaVersion) {
      client.rebuildMirror();
      rebuilt = true;
    }

    // 2026-11-01（用户裁定 A5，**P0**）：**统一在这里写身份**。
    //
    // ## 为什么不能只在上面的重建分支里写（那是原来的写法）
    //
    // 新建的镜像、以及「文件被外部删掉 / 坏了之后 App 自动新建」的镜像，
    // **根本进不了那个分支**：空镜像 ⇒ `hasAnyData() == false` ⇒
    // `identityMismatch == false` ⇒ 既不重建、也不写身份。
    // 于是拉完数据后镜像处于「**有数据但没身份**」，下一次同步判「身份不明」
    // ⇒ 归档重建 ⇒ 从头拉。
    //
    // 小库完全无感（重拉 80 条 1 秒），**大库永远前进不了** ——
    // 26.4 万单实测三次：10 万 → 10 万 → 23.3 万（`docs/reply_review.md` §CV·七十六）。
    //
    // ## 位置为什么必须在这里
    //
    // 要放在**归档 / 队列挂起 / 重建全部做完之后**：写早了会把「换了另一台电脑」
    // 掩盖成「同一台」—— 那等于把旧店的数据混进新店（F14 的立身之本）。
    // 这里已经是所有身份判定与重建的终点、`pull` 的起点，正好。
    meta.writeHostId(pairing.hostId);

    // 记住开始时刻：拉取期间产生的变更仍应落入下次更新窗口。
    final startedAt = _clock() ?? DateTime.now().millisecondsSinceEpoch;
    // ③ pull + push
    try {
      final SyncPullReport pulled = await client.pull(
        // #50（2026-10-15）：更新窗口下界的离线兜底 —— 固定 7 天窗口在
        // 「离线超过 7 天」时永远漏改单；用「上次成功同步 − 1 天」盖住整个跨度
        docUpdatedSinceFloor: _updateWindowFloor(pairing),
      );
      // #48（2026-10-15）：**有界连续推送** —— 从前只推一批（200 条），剩下的
      // 留在队列里却照样报「同步完成」（外测 R09：250 传 200 报完成剩 50）
      final SyncPushReport pushedReport = await client.pushAll();
      // ---------------------------------------------------------------- F16 乙
      // **推送后对账**（2026-10-27 用户裁定「乙」）。推完还剩 pending，最常见的
      // 原因不是"没发出去"，而是**主机已落库、200 响应在路上丢了** —— 那一条
      // 正处在退避期里，按正常规则要再等几分钟（真机实测卡了 2 分 40 秒）。
      // 主机是幂等的 ⇒ 忽略退避补问一次，已有的会回 `already_exists` ⇒ 转 sent。
      //
      // ⚠️ **只补问一次，不做循环**：弱网下循环重试会把界面拖住（用户否决「甲」的
      // 理由之一就是"一直在转圈"）。真推不上去的留给「丙」那个手动重试按钮。
      final reconciled = pushedReport.remaining > 0
          ? await client.reconcilePending()
          : SyncPushReport.empty;
      final pending = client.queue.counts().pendingCount;

      final int entities = pulled.entities.values.fold(
        0,
        (int a, int b) => a + b,
      );
      // ⚠️ **没拉完就不许说「同步完成」**（2026-10-07，`docs/reply.md` §1）：
      // 循环拉到底已由 `SyncClient.pull` 负责；到这里仍 `hasMore` 说明
      // 撞上了页数上限（主机分页异常）—— 镜像只是部分权威，如实告知并让用户
      // 再点一次，而不是让他以为看到的是全部（审查 #9 / Android 报告 ③）。
      if (pulled.hasMore) {
        return SyncOutcome(
          SyncOutcomeKind.error,
          '这次只同步了一部分（已拉 $entities 条，共 ${pulled.pages} 页）'
          '—— 请再点一次「立即同步」把剩下的拉完',
          rebuilt: rebuilt,
        );
      }
      // 2026-12-06（#55 B 期）：判据从「截断」收紧到「**截断且补不回来**」。
      // 新主机给续页游标，客户端会自己拉到 `complete`；只有**旧主机**（没有
      // `doc_window`）才会走到这里 —— 那时客户端确实无能为力，只能让他升级。
      if (pulled.windowIncomplete) {
        return SyncOutcome(
          SyncOutcomeKind.error,
          '电脑端版本较旧，单据更新没能全部同步过来。请更新电脑端后重新同步。',
          rebuilt: rebuilt,
        );
      }
      pairingStore.save(pairing.withLastSyncAt(startedAt));
      final int pushedCount = pushedReport.sent + reconciled.sent;
      final conflicts = pushedReport.conflicts + reconciled.conflicts;
      final conflictNote = conflicts == 0 ? '' : '，$conflicts 条修改发生冲突，已采用主机版本';
      // #48 裁定 §一②：撞批数上限仍有待传 ⇒ 文案必须与三触发的自动推送
      // 对得上（回到本页 / 点「立即同步」都会继续），不许报「同步完成」
      if (pending > 0) {
        return SyncOutcome.ok(
          '已传 $pushedCount 条，还有 $pending 条待传。'
          '回到本页或点「立即同步」会继续。$conflictNote',
          rebuilt: rebuilt,
        );
      }
      final String pushedNote = pushedCount == 0 ? '' : '、推送 $pushedCount 条';
      return SyncOutcome.ok(
        rebuilt
            ? '同步完成（镜像已重建）：拉取 $entities 条$pushedNote$conflictNote'
            : '同步完成：拉取 $entities 条$pushedNote$conflictNote',
        rebuilt: rebuilt,
      );
    } on SyncHttpException catch (error) {
      if (error.statusCode == 401 || error.statusCode == 403) {
        return _authExpired();
      }
      return SyncOutcome(SyncOutcomeKind.error, error.detail);
    } catch (error, stack) {
      onError?.call(error, stack, '同步失败（pull/push）');
      // ⚠️ 兜底同上 —— 任何非预期异常都变成结果，不让调用方转圈到天荒地老
      return SyncOutcome(SyncOutcomeKind.error, syncFailureMessage(error));
    }
  }

  // ---------------------------------------------------------- 自动推送（B3·裁定 ③）

  Completer<void>? _activeAutoPush;
  bool _autoPushQueued = false;

  /// 开单成功后的**自动推送**（B3 裁定 ③）：尽力而为，**不打扰用户**。
  ///
  /// - **只 push 不 pull** —— 完整同步（health / 镜像重建 / pull）走 [syncNow]；
  ///   自动推送失败后条目留在队列，`failed` / 待重试状态由三态条显示（B3b）。
  /// - **结果只给三态条** —— UI 不为它弹 SnackBar（避免打扰连续开单）。
  /// - **并发（裁定 ③）**：推送中再有新单入队触发本方法 ⇒ 记一次「尾随」，
  ///   当前这轮结束后**自动再推一次** —— 连开三单只打两轮请求，不会三发并发。
  Future<SyncOutcome> autoPush() async {
    if (_activeAutoPush != null || _syncing) {
      _autoPushQueued = true;
      return const SyncOutcome(SyncOutcomeKind.error, '推送已在进行中 —— 完成后会自动补推一次');
    }
    final done = Completer<void>();
    _activeAutoPush = done;
    try {
      return await _autoPushInner();
    } finally {
      _activeAutoPush = null;
      done.complete();
      _drainAutoPush();
    }
  }

  void _drainAutoPush() {
    if (!_syncing && _activeAutoPush == null && _autoPushQueued) {
      _autoPushQueued = false;
      unawaited(autoPush());
    }
  }

  Future<SyncOutcome> _autoPushInner() async {
    final PairingInfo? pairing = pairingStore.load();
    if (pairing == null) {
      return const SyncOutcome(SyncOutcomeKind.notPaired, '还没连接主机 —— 请先扫码配对');
    }
    final SyncClient client = SyncClient(
      db: openMirror(),
      transport: transport ?? _defaultTransport(),
      baseUri: pairing.baseUri,
      token: pairing.token,
    );
    try {
      final SyncPushReport report = await client.pushAll();
      // 顶层兜底与 syncNow 同理：任何异常都变成结果，绝不抛给 UI。
      // #48（2026-10-15）：撞批数上限仍有待传 ⇒ 说「回到开单页会继续」，
      // 与三触发的自动推送对上（不许让两个状态互相矛盾）
      final String message = report.attempts == 0
          ? '没有待同步的条目'
          : (report.remaining > 0
                ? '已推送 ${report.sent} 条，'
                      '还有 ${report.remaining} 条待传 —— 回到开单页会继续'
                : (report.errors.isEmpty
                      ? '已推送 ${report.sent} 条'
                      : '推送未全部成功 —— 条目留在队列，稍后自动重试'));
      return SyncOutcome.ok(
        report.conflicts == 0
            ? message
            : '$message，${report.conflicts} 条修改发生冲突，已采用主机版本',
      );
    } on SyncHttpException catch (error) {
      if (error.statusCode == 401 || error.statusCode == 403) {
        return _authExpired();
      }
      return SyncOutcome(SyncOutcomeKind.error, error.detail);
    } catch (error) {
      return SyncOutcome(SyncOutcomeKind.error, '自动推送没成功 —— 这条单还在队列里，稍后随同步重试。');
    }
  }

  /// #50（2026-10-15）：更新窗口下界的**离线兜底** = 「上次成功同步 − 1 天」。
  ///
  /// 固定 7 天窗口在「离线超过 7 天」时，窗口外的改单**永远**拉不到
  /// （主分页游标是 `created_at`，不回头）；用上次成功同步兜底就能盖住
  /// 整个离线跨度。⚠️ `lastSyncAt` 只在同步成功后写入（[syncNow] 里
  /// pull + push 都完成才 save；失败路径不 save —— 2026-10-15 核对过），
  /// 所以它不会把下界推到「从未成功过」的位置；首次同步（`null`）⇒
  /// 不兜底，走 `SyncClient` 的默认窗口。
  int? _updateWindowFloor(PairingInfo pairing) {
    final int? last = pairing.lastSyncAt;
    if (last == null) return null;
    return last - const Duration(days: 1).inMilliseconds;
  }

  /// 解析扫码结果：合法配对码 → 存 `pairing.json` 并返回主机信息；
  /// 非法 → 抛 `FormatException`（文案由 [PairingPayload.parse] 给，UI 不造句）。
  ///
  /// ⚠️ **扫到的是另一台主机时，先重置同步状态**（2026-10-07 裁定，
  /// 审计报告 #3 / Android 报告 ②）—— 镜像 / 游标 / 队列都是**按主机**成立的，
  /// 不重置就会漏数据、交错数据、甚至把离线单推到错的店里。
  ///
  /// 判定用 `host_id`（配对载荷里有，主机自己生成的）：
  /// **同一台主机重新生成配对码（`hostId` 不变）不该清镜像** —— 那只是换个令牌。
  ///
  /// `Future`：换主机那条分支要归档旧镜像，归档在独立 isolate 里做（提案 63-②）。
  /// 解析非法码仍然**同步抛** `FormatException`（`await` 一个抛异常前的
  /// 异步函数，异常照样会冒出来，调用方的 `on FormatException` 不用改）。
  Future<PairingInfo> pairFromCode(String raw) async {
    final PairingPayload payload = PairingPayload.parse(raw.trim());
    final PairingInfo info = PairingInfo(
      hostId: payload.hostId,
      ip: payload.ip,
      port: payload.port,
      token: payload.token,
    );
    final PairingInfo? previous = pairingStore.load();
    final MirrorMeta meta = _meta();

    // ---------------------------------------------------------------- F14
    // 判定依据 = **镜像自己记的 hostId**，不是 `pairing.json`。
    // 原因：「忘记这台主机」会删掉 `pairing.json`（正常路径），旧实现据此判定
    // `previous == null` ⇒ 跳过重建 ⇒ 旧镜像的商品编码与新主机撞车 ⇒ 同步永久失败。
    final String? mirrorHostId = meta.hostId;
    final String? effectiveOld = mirrorHostId ?? previous?.hostId;
    // 没有身份标记、但镜像里**有数据** ⇒ 0.6.5 及更早的老镜像，无法证明属于谁。
    // 按"换了主机"处理（安全侧）：宁可归档重建，也不把旧店的货混进新店。
    final bool unknownButDirty = effectiveOld == null && meta.hasAnyData();
    final bool switched = effectiveOld != null && effectiveOld != info.hostId;

    if (switched || unknownButDirty) {
      lastHostSwitchHeldEntries = await resetForNewHost(
        previousHostId: effectiveOld,
      );
    } else {
      // 情形 A：同一台主机（hostId 相同、只是换了 IP / 端口 / 令牌）
      // ⇒ **不归档、不重建**，本地积压的队列照旧推给新地址。
      lastHostSwitchHeldEntries = 0;
    }

    // 身份写到镜像上（情形 C 的空镜像也在这里落身份，下次就能判 A / B）
    meta.writeHostId(info.hostId);
    pairingStore.save(info);
    return info;
  }

  /// **只换地址**（2026-10-25 D 批）—— 二维码里的 IP 挑错时的手动兜底。
  ///
  /// ## 为什么不复用 [pairFromCode]
  ///
  /// 那条路径要一整段 `shensuanzi://pair?...`（含 `host_id` 与令牌）。
  /// 用户手上只有一个地址时，两样都无从得知 —— 令牌是鉴权凭据，编不出来。
  /// 所以这条路径的**前提是「之前配对过」**：身份与令牌沿用
  /// `pairing.json` 里那份，只把 `ip` / `port` 换掉。
  ///
  /// ## 为什么这里**不**走 F14 的归档重建
  ///
  /// F14 的判据是 `hostId` 变了（换了另一台电脑）。这里 `hostId` **原样保留**，
  /// 只换地址 ⇒ 同一台主机换了条路进来，镜像、游标、队列都还有效。
  /// 若这里也归档重建，用户只是填错一次地址就会丢掉整份镜像数据。
  ///
  /// 没配对过 ⇒ 抛 [FormatException]（消息给用户看）。
  PairingInfo pairFromAddress(String raw) {
    final ({String ip, int? port}) parsed = PairingAddress.parse(raw);
    final PairingInfo? previous = pairingStore.load();
    if (previous == null) {
      throw const FormatException(
        '这台手机还没连过电脑，只填地址不够。'
        '请在电脑上点「用 6 位配对码连接」，把屏幕上的 6 位数字填进「配对码」那一栏；'
        '或者扫一次电脑上的二维码。',
      );
    }
    final PairingInfo info = previous.withAddress(
      ip: parsed.ip,
      // 用户没写端口 ⇒ 沿用上次配对里的端口（大多数情况就是它）
      port: parsed.port ?? previous.port,
    );
    pairingStore.save(info);
    return info;
  }

  /// **6 位短码配对**（提案 58 · A4 乙，2026-11-01 用户裁定）。
  ///
  /// ## 流程（两条 HTTP 路由，见 `docs/sync_protocol.md` §9.4）
  ///
  /// 1. `POST /api/pair/request`，带上 `{code, device_name}` ⇒ 拿到 `request_id`；
  /// 2. 电脑前的人看到「XX 请求连接」，点「允许」（**没有这一步谁也拿不到令牌**）；
  /// 3. 本机每 [pollInterval] 问一次 `/api/pair/status`，`approved` 时拿到
  ///    `pairing_code` —— 那与二维码里是**同一段字符串**。
  ///
  /// ## 为什么最后一定要走 [pairFromCode]
  ///
  /// 落盘、换主机归档重建（F14）、写 `mirror_meta.host_id`（A5）全在那一条路上。
  /// 这里再实现一遍必然与它漂移 —— 而这类漂移的后果是「镜像和主机对不上」，
  /// 是本仓最难查的一类故障。
  ///
  /// ## 失败一律抛 [FormatException]
  ///
  /// `message` 就是给用户看的中文（对话框只负责摆出来，不造句）。
  /// 网络层的原始英文异常由 [Transport] 转成中文（`SyncHttpException.detail`）。
  Future<PairingInfo> pairFromShortCode({
    required String address,
    required String code,
    Duration pollInterval = const Duration(seconds: 2),
    Duration timeout = const Duration(minutes: 3),
  }) async {
    final ({String ip, int? port}) parsed = PairingAddress.parse(address);
    final PairingInfo? previous = pairingStore.load();
    final int? port = parsed.port ?? previous?.port;
    if (port == null) {
      throw const FormatException(
        '地址要带上端口，例如 192.168.1.5:17890 —— '
        '电脑上「主机地址」那一行就是完整的。',
      );
    }
    final String digits = PairingAddress.normalizeShortCode(code);
    if (!PairingAddress.isShortCode(digits)) {
      throw const FormatException('配对码是电脑上显示的那 6 位数字。');
    }

    final Uri base = Uri.parse('http://${parsed.ip}:$port');
    final Transport wire = transport ?? _defaultTransport();

    final TransportResponse created;
    try {
      created = await wire.send(
        TransportRequest(
          method: 'POST',
          uri: base.replace(path: '/api/pair/request'),
          headers: const <String, String>{
            'content-type': 'application/json; charset=utf-8',
          },
          body: jsonEncode(<String, Object?>{
            'code': digits,
            'device_name': _deviceLabel(),
          }),
        ),
      );
    } on SyncHttpException catch (error) {
      throw FormatException(error.detail);
    }
    if (created.statusCode == 404) {
      throw const FormatException(
        '这台电脑的软件版本太旧，还不认 6 位配对码 —— '
        '请先在电脑上把神算子升级到最新版。',
      );
    }
    if (created.statusCode != 200) {
      throw FormatException(_pairError(created.body, '电脑那边没能接受这次配对，请再试一次。'));
    }
    final Object? requestId = _decodeJson(created.body)['request_id'];
    if (requestId is! String || requestId.isEmpty) {
      throw const FormatException('电脑回的应答看不懂 —— 请再试一次。');
    }

    // 轮询：条数按「超时 ÷ 间隔」算，不用挂钟（`testWidgets` 的假时钟下也能跑）
    final int rounds = timeout.inMilliseconds ~/ pollInterval.inMilliseconds;
    for (int i = 0; i < (rounds < 1 ? 1 : rounds); i++) {
      if (i > 0) await Future<void>.delayed(pollInterval);
      final TransportResponse status;
      try {
        status = await wire.send(
          TransportRequest(
            method: 'GET',
            uri: base.replace(
              path: '/api/pair/status',
              queryParameters: <String, String>{'request_id': requestId},
            ),
          ),
        );
      } on SyncHttpException catch (error) {
        throw FormatException(error.detail);
      }
      if (status.statusCode == 404) {
        throw const FormatException('这次配对已经失效了 —— 请在手机上重新点一次「连接」。');
      }
      if (status.statusCode != 200) {
        throw FormatException(_pairError(status.body, '电脑那边出错了 —— 请再试一次。'));
      }
      final Map<String, Object?> json = _decodeJson(status.body);
      switch (json['status']) {
        case 'approved':
          final Object? pairingCode = json['pairing_code'];
          if (pairingCode is! String || pairingCode.isEmpty) {
            throw const FormatException(
              '电脑上批准了，但它现在给不出配对码 —— '
              '请在电脑上点「重新生成配对码」再试一次。',
            );
          }
          // ⚠️ 与扫码走同一条落盘路径（F14 / A5 的判据都在里面）
          return pairFromCode(pairingCode);
        case 'denied':
          throw const FormatException(
            '电脑上点了「拒绝」。如果是你自己点的，可以再试一次；'
            '不是你点的，请留意是不是有人在乱试配对码。',
          );
        case 'expired':
          throw const FormatException('电脑那边这次请求超时了 —— 请重新点一次「连接」。');
        case 'awaiting':
          break;
        default:
          throw const FormatException('电脑回的应答看不懂 —— 请再试一次。');
      }
    }
    throw const FormatException(
      '电脑上一直没人点「允许」。请确认电脑上「多设备同步」那一屏有没有出现'
      '「…请求连接」，然后再试一次。',
    );
  }

  /// 电脑上要显示「是哪台设备」—— 裁定里的「最好显示手机设备信息或请求来源」。
  ///
  /// 不引 `device_info_plus`：这个字段只用来**让人认得出是哪台**，
  /// 系统版本（+ 主机侧取的来源 IP）已经够；为一个纯展示字段加一个原生插件
  /// 不划算，而且新依赖要单独过一遍「手机能不能装」。
  String _deviceLabel() {
    final String kind = Platform.isAndroid ? '安卓手机' : '手机';
    String version = Platform.operatingSystemVersion;
    final int paren = version.indexOf(' (');
    if (paren > 0) version = version.substring(0, paren);
    version = version.trim();
    return version.isEmpty ? kind : '$kind（$version）';
  }

  /// 解析 JSON 对象；解析不了就返回空表（调用方按「字段缺失」处理）
  static Map<String, Object?> _decodeJson(String body) {
    try {
      final Object? parsed = jsonDecode(body);
      if (parsed is Map) return Map<String, Object?>.from(parsed);
    } catch (_) {
      // 落到下面的空表
    }
    return <String, Object?>{};
  }

  /// 主机回的错误文案（它已经是给用户看的中文）；拿不到就用兜底那句
  static String _pairError(String body, String fallback) {
    final Object? message = _decodeJson(body)['error'];
    if (message is String && message.trim().isNotEmpty) return message.trim();
    return fallback;
  }

  /// 上一次 [pairFromCode] 因**换主机**而挂起的队列条目数（0 = 没换主机）。
  ///
  /// UI 用它决定要不要多说一句「有 N 条单已暂停上传」—— 那几条是用户
  /// 自己开的单，不说清楚他会以为还在自动补传。
  int lastHostSwitchHeldEntries = 0;

  /// **手动重试一次**（F16 丙，2026-10-27 用户裁定）—— 三态条点开后的「立即重试」。
  ///
  /// 与 [syncNow] 的区别：只做推送对账，**不拉数据、不比对 schema、不弹遮罩**。
  /// 用户点它的场景是「徽标一直说待同步」—— 他想要的是「再试一下」，
  /// 不是再跑一遍完整同步。
  ///
  /// 返回值只用来决定提示语：`ok` = 队列已推干净。
  Future<SyncOutcome> reconcilePending() async {
    final PairingInfo? pairing = pairingStore.load();
    if (pairing == null) {
      return const SyncOutcome(SyncOutcomeKind.notPaired, '还没连接主机 —— 请先扫码配对');
    }
    if (_syncing) {
      return const SyncOutcome(SyncOutcomeKind.error, '上一次同步还在进行中');
    }
    _syncing = true;
    try {
      await _activeAutoPush?.future;
      final SyncClient client = SyncClient(
        db: openMirror(),
        transport: transport ?? _defaultTransport(),
        baseUri: pairing.baseUri,
        token: pairing.token,
      );
      final SyncPushReport report = await client.reconcilePending();
      final int left = client.queue.counts().pendingCount;
      if (report.conflicts > 0) {
        return SyncOutcome(
          SyncOutcomeKind.ok,
          '${report.conflicts} 条修改发生冲突，已采用主机版本，还有 $left 条待传。',
        );
      }
      if (left == 0) {
        return const SyncOutcome(SyncOutcomeKind.ok, '重试成功，已经全部传到电脑了');
      }
      if (report.attempts == 0) {
        return const SyncOutcome(SyncOutcomeKind.ok, '队列里没有待传的单');
      }
      return SyncOutcome(
        SyncOutcomeKind.error,
        '还是没传上去（还有 $left 条）。请确认电脑上的神算子开着、'
        '手机和电脑连的是同一个 Wi-Fi，过一会儿再试。',
      );
    } catch (error, stack) {
      onError?.call(error, stack, '手动重试失败');
      return SyncOutcome(SyncOutcomeKind.error, syncFailureMessage(error));
    } finally {
      _syncing = false;
      _drainAutoPush();
    }
  }

  /// 认证失效（401 / 403）的**唯一处置点**。
  ///
  /// P2 #8（2026-10-24，业务审查 §3.7）：**清配对收进服务一处**，三条路径
  /// （health 探测 / `syncNow` / `autoPush`）共用。从前只有「立即同步」在
  /// `app.dart` 里调 `forgetHost()` —— 开单 / 建档后的**后台自动推送**不清，
  /// 面板还显示「已连接」，每次推送都 401，用户看不到任何变化。
  SyncOutcome _authExpired() {
    forgetHost();
    return const SyncOutcome(
      SyncOutcomeKind.authExpired,
      '配对已失效 —— 主机可能重启过或重新生成了配对码，请重新扫码连接',
    );
  }
}

/// 三态条的**前置链接态**（M04，2026-10-08 · `docs/reply.md` §二·1）。
///
/// ## 为什么「队列空」不能等于「已同步」
///
/// 原判定是「队列里没有 pending / failed ⇒ 已同步」。而**全新安装、
/// 从没配对过**的手机，队列**天然是空的** ⇒ 顶栏第一天就写「已同步」，
/// 用户以为「已经连上电脑了」，他刚开的单其实还躺在本地队列里 ——
/// 直到某天发现电脑上根本没有这张单。这是**信任问题**，不是显示问题。
///
/// ## 判定顺序
///
/// 1. 有没有配对（`pairing.json` 在不在）；
/// 2. 配对过的话，**成功同步过没有**（`lastSyncAt`）；
/// 3. 只有过了前两关，队列的空 / 非空才有话语权。
enum SyncLinkState {
  /// 没配对过 —— 队列空**不代表任何事**
  notPaired,

  /// 配对过，但一次都没同步成功
  neverSynced,

  /// 至少成功同步过一次（这时队列才有话语权）
  linked,
}

/// 由「是否已配对」与「是否同步成功过」判定链接态（纯函数）。
SyncLinkState syncLinkStateOf({
  required bool paired,
  required bool everSynced,
}) {
  if (!paired) return SyncLinkState.notPaired;
  return everSynced ? SyncLinkState.linked : SyncLinkState.neverSynced;
}

/// 三态条的颜色语义（UI 只把它映射成主题色）。
enum SyncBarTone {
  /// 中性（未连接 / 没同步过 / 已同步）
  neutral,

  /// 进行中（有待同步）
  active,

  /// 出错（有失败）
  error,
}

/// 顶栏那一句话（**文案在纯 Dart**，UI 只渲染）。
String syncBarLabel({
  required SyncLinkState link,
  required SyncQueueTriage triage,
}) {
  switch (link) {
    case SyncLinkState.notPaired:
      return '尚未连接电脑';
    case SyncLinkState.neverSynced:
      return '还没同步过';
    case SyncLinkState.linked:
      if (triage.isSynced) return '已同步';
      return <String>[
        if (triage.pendingCount > 0) '待同步 ${triage.pendingCount} 条',
        if (triage.failedCount > 0) '失败 ${triage.failedCount} 条',
      ].join(' · ');
  }
}

/// 颜色语义。**未链接时恒为中性** —— 没连上不是错误，别用红色吓人。
SyncBarTone syncBarToneOf({
  required SyncLinkState link,
  required SyncQueueTriage triage,
}) {
  if (link != SyncLinkState.linked) return SyncBarTone.neutral;
  if (triage.failedCount > 0) return SyncBarTone.error;
  if (triage.pendingCount > 0) return SyncBarTone.active;
  return SyncBarTone.neutral;
}

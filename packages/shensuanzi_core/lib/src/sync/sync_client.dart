import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../dao/sync_dao.dart';
import '../reject_code.dart';
import '../db/database.dart';
import '../db/schema.dart';
import '../models/document.dart';
import '../models/sync_queue_entry.dart';
import 'sync_operation.dart';
import 'sync_pull.dart';
import 'stock_delta.dart';
import 'transport.dart';

/// 客户端同步引擎（`docs/sync_protocol.md`）。
///
/// ## 边界
///
/// - **不含传输实现**：通过注入的 [Transport] 发请求（见 `transport.dart`）。
///   于是本类可在没有网络的环境里被完整测试，core 也保持零新依赖
/// - **不含业务规则**（R-14 附带问题 3 的裁定）：客户端**不跑 `RuleEngine`**。
///   成本、往来余额、盘点一律等主机 —— 客户端只维护
///   「已发生、但权威状态还没包含」的**数量 delta**（见 [deltaOf]）
/// - **不解析游标**：游标原样来自 / 回到主机（见 `SyncCursorDao`）
///
/// ## 两条写入路径的区别（R-14 §三）
///
/// | 路径 | 谁做的 |
/// |---|---|
/// | `pull` | 主机 → 客户端**镜像**（权威状态） |
/// | `push` | 客户端 → 主机 → **回程不经过 pull**，镜像要等下次 pull 才更新 |
/// | 本地离线写 | 客户端 → 镜像 + `sync_queue`（**推送前就在本地**） |
///
/// 正因为后端两条路径存在，「用本地镜像推算游标」会**静默丢数据** ——
/// 这是 R-14 选方案 A 的直接理由。
/// **幂等地补建索引** —— 给"已经被重建坏了"的镜像自愈用（2026-10-26 真机 P0）。
///
/// 用 `CREATE INDEX IF NOT EXISTS`：索引已存在时是 no-op，所以可以每次打开镜像都跑。
/// 为什么需要自愈：只修 [SyncClient.rebuildMirror] 只能救**将来**的重建，
/// 而现网手机上的镜像**已经**没有索引了（下次重建才轮到修复 —— 那可能永远不来）。
///
/// ⚠️ 不要在这里 `DROP INDEX` 再建：索引名撞上但定义不同（schema 演进）时，
/// 那是迁移链的事，不是自愈该干的。
void ensureSchemaIndexes(Database raw) {
  for (final String sql in Schema.indexStatements) {
    raw.execute(
      sql.replaceFirst('CREATE INDEX ', 'CREATE INDEX IF NOT EXISTS '),
    );
  }
}

class SyncClient {
  SyncClient({
    required this.db,
    required this.transport,
    required this.baseUri,
    required this.token,
    int Function()? clock,
    this.pageLimit = 500,
    this.batchLimit = 200,
    this.docUpdateWindow = const Duration(days: 7),
    this.maxPullPages = defaultMaxPullPages,
    this.pushBatchCap = 5,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch),
       cursors = SyncCursorDao(db),
       queue = SyncQueueDao(db),
       clockOffset = ClockOffsetDao(db) {
    if (db.foreignKeysEnabled) {
      throw StateError(
        '客户端镜像必须用 `Db.open(path, foreignKeys: false)` 打开。\n'
        '主机是权威，完整性由主机保证；客户端一侧的 FK 会让 pull 变成**毒丸**：\n'
        '某一行引用的主数据若落在本页之外（`limit` 分页），该行永远插不进去，\n'
        '于是 pull 每次都整批回滚 —— 而回滚又把游标退回去，形成死循环。\n'
        '（`PRAGMA foreign_keys` 在事务内是 no-op，所以这一步只能在打开时定，\n'
        '无法由 pull 自己临时关闭。）',
      );
    }
  }

  final Db db;
  final Transport transport;

  /// 主机地址，如 `http://127.0.0.1:17890`（来自配对二维码）
  final Uri baseUri;

  /// 配对令牌（来自配对二维码，`sync_protocol.md` §9.1）
  final String token;

  final SyncCursorDao cursors;
  final SyncQueueDao queue;
  final ClockOffsetDao clockOffset;

  /// 一次 `pull` 每实体最大行数
  final int pageLimit;

  /// 一次 `push` 最多推送的条目数
  final int batchLimit;

  /// **最近更新窗口**的长度（`docs/reply.md` §1 甲方案，2026-10-07）。
  ///
  /// `null` = 不请求窗口（旧行为，测试里也用得上）。非 `null` 时每次 `pull`
  /// 都请主机额外返回「`updated_at` 在窗口内」的主单 —— 签收 / 拒收 / 收款
  /// 只改 `status` / `paid_amount` / `updated_at`，而 `documents` 的游标列是
  /// 不可变的 `created_at`，不这样取的话手机**永远看不到**这些变化。
  ///
  /// 7 天是「够长到覆盖手机离线一阵子，又短到不会让每页都拖一大坨」的折中；
  /// 窗口边缘漏掉的行会在下一次同步的窗口里被补上（每次都是**开区间**查询）。
  final Duration? docUpdateWindow;

  /// `pull` 一次最多循环多少页（防主机分页出错时**无限循环**）。
  ///
  /// 2000 页 × [pageLimit] 500 = **100 万行/实体**。这是一个**容量上限**，
  /// 不是对「用户十年内能攒多少单」的承诺 —— 它只负责把「主机分页出错导致的
  /// 无限循环」挡住，同时留足真实业务量的余量。
  ///
  /// ## ⚠️ 为什么从 200 提到 2000（2026-11-01，用户裁定 A5）
  ///
  /// 200 页 × 500 = **10 万条/次**，而真机实测的库有 **26.4 万单**（需 529 页）。
  /// 撞上限时这里会如实标 `hasMore: true`、UI 说「只同步了一部分」——
  /// 但用户要连点三次才拉得完，且第二次因为身份问题**根本没前进**
  /// （见 `MobileSyncService.syncNow` 里 `writeHostId` 的注释）。
  /// 上限本身是「防死循环」，不该变成「大库的墙」。
  ///
  /// 到顶仍 `has_more` ⇒ 结果如实标 `hasMore: true`，让 UI 说「还没同步完」
  /// —— 与「假装完成」相比，这是唯一诚实的处置。
  final int maxPullPages;

  /// [maxPullPages] 的默认值（**公开**：测试与文档都引用同一个数）
  static const int defaultMaxPullPages = 2000;

  /// **连续推送**的批数上限（#48，2026-10-15 裁定 3–5 批、取 5）。
  ///
  /// 5 批 × [batchLimit] 200 = 1000 条 —— 个体户离店期间攒不到这个量；
  /// 真到顶说明「手机当独立系统用」已经越界，[pushAll] 会如实报剩余、
  /// 让用户主动点下一次，而不是无界循环把同步卡死。
  final int pushBatchCap;

  final int Function() _clock;

  /// 超过此次数进死信（`sync_protocol.md` §六）
  static const int maxRetries = 10;

  static const String pushPath = '/api/sync/push';
  static const String pullPath = '/api/sync/pull';

  /// 落库顺序 —— **按引用依赖排**，与 §8.2 的字段顺序**不同**。
  ///
  /// §8.2 按「业务数据在前、主数据在后」列字段（那是**阅读顺序**：
  /// 主数据是附录）。但落库时 `document_lines` / `stock_ledger` 都引用
  /// `products`，照字段顺序写会先插子行、后插父行。
  ///
  /// 当前客户端镜像的 FK 是关闭的（见构造函数），所以顺序**不影响正确性**；
  /// 但按依赖顺序应用是**零成本**的，而且让行为不依赖那个开关 ——
  /// 将来若有人把它打开，这里不会突然炸。
  static const List<String> applyOrder = <String>[
    Schema.products,
    Schema.parties,
    Schema.accounts,
    Schema.documents,
    Schema.documentLines,
    Schema.stockLedger,
    Schema.moneyLedger,
    Schema.partyLedger,
    Schema.settlements,
  ];

  Database get _raw => db.raw;

  // ---------------------------------------------------------------- 镜像重建

  /// 每条建表语句 → 表名（首次访问时从 [Schema.createStatements] 推导；
  /// Schema 加表自动跟上，**没有手维护的映射可漂移**）。
  static final Map<String, String> _createByTable = () {
    final RegExp pattern = RegExp(r'CREATE TABLE\s+(\w+)');
    return <String, String>{
      for (final String sql in Schema.createStatements)
        if (pattern.firstMatch(sql) != null)
          pattern.firstMatch(sql)!.group(1)!: sql,
    };
  }();

  /// 镜像重建（`schema_migration.md` §六：**重建而非迁移**）。
  ///
  /// 镜像是**派生数据**（真相在主机）⇒ 客户端不写迁移逻辑：主机 schema 版本
  /// 与本地镜像不一致时，**drop 全部镜像表 + 重建 + 游标清零**（下次 pull
  /// 从头全量拉）。版本比对由应用层做（`/api/health` 的 `schema_version` vs
  /// 镜像库的 `user_version`，后者 `Db.schemaVersion` 直读）。
  ///
  /// ⚠️ **`sync_queue` 不动** —— 队列里是客户端自己创建、还没被主机确认的
  /// 操作（payload 内嵌在队列行里），不是派生数据；清了它 = 丢用户离线单。
  /// `clock_offset` 同理保留（客户端时钟校准，与镜像内容无关）。
  void rebuildMirror() {
    db.transaction<void>(() {
      for (final String table in applyOrder.reversed) {
        _raw.execute('DROP TABLE IF EXISTS $table');
      }
      for (final String table in applyOrder) {
        final String? sql = _createByTable[table];
        if (sql == null) {
          // Schema 加了表但没进 applyOrder（或反之）⇒ 立刻炸出来，不许静默
          throw StateError('镜像重建：applyOrder 里的 $table 找不到建表语句');
        }
        _raw.execute(sql);
      }
      // ⚠️ **索引必须一起重建**（2026-10-26 真机 P0）：`DROP TABLE` 会把索引
      // 连带删掉，而上面只重放了建表语句 ⇒ 重建出来的镜像没有索引。
      // `QueryDao.recentProducts` / `recentParties` 用 `INDEXED BY`（硬提示），
      // 缺索引直接报错 —— 现场是手机点「选商品」整页变错误边界。
      ensureSchemaIndexes(_raw);
      cursors.clear();
    });
  }

  Map<String, String> _headers() => <String, String>{
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
  };

  // ---------------------------------------------------------------- 推送

  /// 推送队列里到期的条目。
  ///
  /// 回执**按 `entity_id` 配对，不按下标**（§六）；某条没有回执按失败处理。
  /// [ignoreBackoff] = 不看退避时间，把所有 `pending` 都拿出来
  /// （只给 [reconcilePending] 用，见那里的说明）。
  Future<SyncPushReport> push({
    int? maxEntries,
    bool ignoreBackoff = false,
  }) async {
    final int now = _clock();
    final List<SyncQueueEntry> entries = queue.due(
      now,
      limit: maxEntries ?? batchLimit,
      ignoreBackoff: ignoreBackoff,
    );
    if (entries.isEmpty) return SyncPushReport.empty;

    final TransportResponse response;
    try {
      response = await transport.send(
        TransportRequest(
          method: 'POST',
          uri: baseUri.resolve(pushPath),
          headers: _headers(),
          body: jsonEncode(
            SyncPushRequest(
              operations: <SyncOperation>[
                for (final SyncQueueEntry entry in entries) entry.toOperation(),
              ],
            ).toJson(),
          ),
        ),
      );
    } catch (error) {
      // 连不上：整批退避，**不改业务状态**（条目仍是 pending）
      _retryAll(entries, '传输失败：$error', now);
      return SyncPushReport(
        attempts: entries.length,
        retried: entries.length,
        lastError: '$error',
      );
    }

    if (response.statusCode != 200) {
      _retryAll(entries, 'HTTP ${response.statusCode}', now);
      throw SyncHttpException(response.statusCode, response.body);
    }

    final receipts = SyncPushResponse.fromJson(
      _jsonBody(response.body),
    ).results;
    final byOperation = {
      for (final r in receipts)
        if (r.operationId != null) r.operationId!: r,
    };
    // 旧主机只回 entity_id。due() 保证一次请求中每个实体 ID 只有一个操作。
    final legacy = {
      for (final r in receipts)
        if (r.operationId == null) r.entityId: r,
    };

    int sent = 0;
    int conflicts = 0;
    int rejected = 0;
    int retried = 0;
    final List<String> errors = <String>[];

    db.transaction<void>(() {
      for (final SyncQueueEntry entry in entries) {
        final receipt = byOperation[entry.id] ?? legacy[entry.entityId];
        if (receipt == null) {
          _retry(entry, '主机未返回该条目的回执', now);
          retried++;
          errors.add('${entry.entityId}: 无回执');
          continue;
        }
        switch (receipt.status) {
          case SyncStatus.applied:
          case SyncStatus.alreadyExists:
            // ⚠️ **不删除** —— 改为 `sent`，等 pull 确认（R-14 附带问题 3）
            queue.markSent(entry.id);
            sent++;
          case SyncStatus.conflict:
            // §四：主机赢 —— 用 server_state 覆盖本地，并删掉队列条目
            final state = receipt.serverState;
            if (state != null) _upsertRow(entry.entity, state);
            // 丢回执的编辑若已原样存在于下一版本，可确认，不会再写一次。
            if (entry.operation == SyncOpType.updateMasterData &&
                state != null &&
                entry.baseVersion != null &&
                state['sync_version'] == entry.baseVersion! + 1 &&
                entry.payload.isNotEmpty &&
                entry.payload.entries.every(
                  (f) => state.containsKey(f.key) && state[f.key] == f.value,
                )) {
              queue.markSent(entry.id);
              sent++;
              break;
            }
            queue.delete(entry.id);
            conflicts++;
            if (entry.operation == SyncOpType.updateMasterData ||
                entry.operation == SyncOpType.deleteMasterData) {
              conflicts += _rebaseFollowingEdits(entry, state);
            }
          case SyncStatus.rejected:
            // P2 #7（2026-10-24，业务审查 §3.7 / `sync_protocol.md` §8.5.2）：
            // **按 `reason_code` 分类**，不再一律退避 11 次。
            // 可重试 = 「等一下再推就成功」：
            //   - `reference_missing`：引用的主数据还在队列里（协议点名）
            //   - `host_storage`：主机忙 / 满 / 只读 —— 瞬时
            //   - `null`：旧主机不带码 ⇒ 保守起见按可重试处理（不能因为读不懂就打死）
            // 其余（协议违反 / 规则拒绝）重试无意义 —— 要么是客户端 bug，
            // 要么得先改数据 ⇒ **直接进死信**，把次数留给人工处理。
            rejected++;
            final RejectCode? code = receipt.reasonCode;
            final bool retryable =
                code == null ||
                code == RejectCode.referenceMissing ||
                code == RejectCode.hostStorage;
            if (retryable) {
              _retry(entry, receipt.reason ?? 'rejected', now, code: code);
              retried++;
            } else {
              _deadLetter(entry, receipt.reason ?? 'rejected', code: code);
            }
            errors.add('${entry.entityId}: ${receipt.reason ?? 'rejected'}');
        }
      }
    });

    return SyncPushReport(
      attempts: entries.length,
      sent: sent,
      conflicts: conflicts,
      rejected: rejected,
      retried: retried,
      errors: errors,
    );
  }

  /// **有界连续推送**（#48，2026-10-15 裁定）。
  ///
  /// 单批 [push] 只推 [batchLimit] 条 —— 调用方只调一次的话，「250 待传
  /// 只传 200 却报同步完成」（外测 R09）就是它的直接后果。本方法循环推到
  /// 队空或撞上限，并守住三条裁定边界：
  ///
  /// - **上限** [maxBatches]（默认 [pushBatchCap] = 5 批 = 1000 条）：到顶仍有
  ///   待传 ⇒ [SyncPushReport.remaining] 如实 > 0，调用方必须说
  ///   「还有 N 条待传」，不许报「完成」；
  /// - **每批后拉一轮**（裁定 §一③）：让本批 `sent` 尽快被确认清掉，
  ///   否则 sent 堆积会让「未同步影响」虚高（与 #49 同一条边界）；
  /// - **无进展即停**：整批被业务拒绝 / 排了退避时，继续循环只会空转
  ///   （条目要等下次到期，不是这轮能解决的）。
  ///
  /// 返回的 [SyncPushReport] 是**各批合计**：`sent` / `conflicts` / `rejected` /
  /// `retried` / `errors` 跨批累加，[SyncPushReport.batches] = 实际推的批数，
  /// [SyncPushReport.remaining] = 推完后仍处 `pending` 的条数
  /// （`failed` 不算 —— 它们走失败提示通道，不混进「待传」）。
  Future<SyncPushReport> pushAll({int? maxBatches}) async {
    final int cap = maxBatches ?? pushBatchCap;
    int attempts = 0;
    int sent = 0;
    int conflicts = 0;
    int rejected = 0;
    int retried = 0;
    int batches = 0;
    int confirmed = 0;
    final List<String> errors = <String>[];
    while (batches < cap) {
      final SyncPushReport report = await push();
      if (report.attempts == 0) break; // 没有 due 条目 —— 队空
      attempts += report.attempts;
      sent += report.sent;
      conflicts += report.conflicts;
      rejected += report.rejected;
      retried += report.retried;
      errors.addAll(report.errors);
      batches++;
      if (report.sent + report.conflicts == 0) break; // 本批无进展 ⇒ 停
      final SyncPullReport pulled = await pull();
      confirmed += pulled.confirmedQueueEntries;
    }
    return SyncPushReport(
      attempts: attempts,
      sent: sent,
      conflicts: conflicts,
      rejected: rejected,
      retried: retried,
      errors: errors,
      batches: batches,
      remaining: queue.counts().pendingCount,
      confirmedTotal: confirmed,
    );
  }

  /// **推送后对账**（F16 乙，2026-10-27 用户裁定）—— 忽略退避，立刻再问主机一次。
  ///
  /// ## 它治的是什么
  ///
  /// 真机取证（2026-10-27）：推送请求**主机已落库**，但 200 响应在路上丢了
  ///（Wi-Fi 瞬断 / 手机切后台）。客户端只看到传输层异常 ⇒ 条目停在 `pending`
  /// 并进入退避 ⇒ 徽标如实显示「待同步 N 条」，而单据其实早就到了电脑。
  /// 全仓**没有重试定时器**，那行只能等用户碰巧触发某个动作才重试 ——
  /// 实测卡了 **2 分 40 秒**。
  ///
  /// ## 为什么是「再推一次」，而不是新加一个「你有没有这些 id」的接口
  ///
  /// 1. **推送本来就是幂等的**（`同步幂等键 = 实体 id`，主机已存在回
  ///    `already_exists`）⇒ 再推一次**就是**在问「你有这笔吗」，而且答案是机读的；
  /// 2. 新接口是**协议变更**：旧电脑 + 新手机 = 404 ⇒ 对账直接失效，
  ///    而「电脑上跑的是上一版」在真实用户那里是常态；
  /// 3. 用户点名的性能防呆：**只碰 `pending` 那几条**，不拉全量（不调 `pull`）。
  ///
  /// 与 [pushAll] 的分工：`pushAll` 是「按规则推干净」，本方法是「推不干净时
  /// **补问一次**」。调用方（`MobileSyncService.syncNow`）只在
  /// `pushAll` 之后仍有 `remaining` 时调它，**不做循环**（避免弱网下打转）。
  Future<SyncPushReport> reconcilePending() => push(ignoreBackoff: true);

  /// 整批退避（传输层失败 / 非 200）
  // 只重放后续操作真正改变、且主机仍保留其旧值的字段。旧版离线队列里
  // 存的是完整行，因此沿提交顺序比较相邻快照，不能把整行覆盖回主机。
  int _rebaseFollowingEdits(SyncQueueEntry failed, Map<String, Object?>? host) {
    final predicted = {...?host};
    var version = host?['sync_version'] as int?;
    var previous = failed.payload;
    var conflicts = 0;
    for (final next in queue.pendingEdits(failed.entity, failed.entityId)) {
      final patch = <String, Object?>{};
      bool collision =
          version == null || next.operation != SyncOpType.updateMasterData;
      if (!collision) {
        for (final field in next.payload.entries) {
          final key = field.key;
          if (previous.containsKey(key) && previous[key] == field.value ||
              predicted[key] == field.value) {
            continue;
          }
          if (!previous.containsKey(key) || predicted[key] != previous[key]) {
            collision = true;
          } else {
            patch[key] = field.value;
          }
        }
      }
      previous = next.payload;
      if (collision) conflicts++;
      if (patch.isEmpty || version == null) {
        queue.delete(next.id);
      } else {
        queue.rebaseEdit(next.id, version, patch);
        predicted.addAll(patch);
        version++;
      }
    }
    return conflicts;
  }

  void _retryAll(List<SyncQueueEntry> entries, String error, int now) {
    db.transaction<void>(() {
      for (final SyncQueueEntry entry in entries) {
        _retry(entry, error, now);
      }
    });
  }

  /// 单条排下次重试：指数退避 `1s, 4s, 16s, 64s …`，超限进死信（§六）。
  ///
  /// [code]（v8，§AR #24）：主机回执的机读拒绝码 —— 落库，供 UI 按码分支
  /// （如 `reference_missing` 说「引用的客户 / 商品还没同步成功」）。
  /// 传输层失败传 `null` ⇒ 清掉旧码，不拿上一次的码误导分支。
  void _retry(SyncQueueEntry entry, String error, int now, {RejectCode? code}) {
    final int retryCount = entry.retryCount + 1;
    queue.markFailed(
      entry.id,
      error: error,
      retryCount: retryCount,
      nextRetryAt: now + _backoffMs(retryCount),
      dead: retryCount > maxRetries,
      reasonCode: code?.wire,
    );
  }

  /// 直接进死信（P2 #7）：重试无意义的拒绝 —— `retry_count` 置为超限、
  /// `next_retry_at = 0`（不再自动到期），状态 `failed`（等人工处理）。
  void _deadLetter(SyncQueueEntry entry, String error, {RejectCode? code}) {
    queue.markFailed(
      entry.id,
      error: error,
      retryCount: maxRetries + 1,
      nextRetryAt: 0,
      dead: true,
      reasonCode: code?.wire,
    );
  }

  static int _backoffMs(int retryCount) {
    int ms = 1000;
    for (int i = 1; i < retryCount; i++) {
      ms *= 4;
    }
    return ms;
  }

  // ---------------------------------------------------------------- 拉取

  /// 增量拉取（§8.2）。**循环拉到底**（见下方 ⚠️）。
  ///
  /// **行与游标在同一个事务内落库**（R-14 §4.3）。崩溃点只有两种：
  ///
  /// - 「应用了行、没写游标」→ 下次重复拉（幂等 upsert，**无害**）
  /// - 「写了游标、没应用行」→ **静默丢数据**
  ///
  /// 同事务保证**永远不会出现后者** —— **每页**一个事务。
  Future<SyncPullReport> pull({int? limit, int? docUpdatedSinceFloor}) async {
    // ⚠️ **循环拉到 `has_more == false`**（2026-10-07，`docs/reply.md` §1）：
    // 从前只拉一页就返回，于是「首次同步」几乎必然只拉了前 500 行流水，
    // 而调用方对用户显示「同步完成」—— 库存与往来是照着**残缺镜像**算出来的
    // （审查 #8/#9、Android 报告 ③）。
    //
    // 「每页一个事务」是刻意的：页与页之间**已落库 + 游标已推进**，
    // 中断只需重跑（幂等 upsert + 开区间游标），不会退回去。
    final Map<String, int> totals = <String, int>{};
    // #49（2026-10-15）：**整轮累计**「已落镜像」的 id。从前每页新建集合、
    // 清理又只在最后一页跑 ⇒ 实体落在**非末页**的队列条目永远清不掉，
    // 卡在 `sent` 让「未同步影响」持续虚高（外测 R08：主机 1 显示 2）。
    // ⚠️ 仍守住 2026-10-07 的裁定：清理只发生在**整轮拉到底之后**——
    // 中途任何一页抛异常，[pull] 把异常直接抛出去、根本走不到清理，
    // ⇒ **「整轮失败 ⇒ 不清理」**（裁定 §二），不会出现「清了一半」。
    final Set<String> appliedAll = <String>{};
    int pages = 0;
    int cleared = 0;
    bool hasMore = true;
    // P0-3（2026-10-23）：**整轮累计**「窗口截断」。只有第一页带窗口，
    // 所以它只可能在第一页为真； 一旦为真，本轮（哪怕后面的页把
    // `has_more` 拉成 false）也**不许清队列** —— 主机最新状态还没带全。
    bool windowTruncated = false;
    // #55 B 期：窗口这一条流是否完成。主机在窗口没读完时会置 `has_more`，
    // 但**不能只靠它** —— 语义上分开记，撞上 `maxPullPages` 时也如实报告。
    bool windowDone = true;
    bool sawWindowCursor = false;
    while (hasMore || !windowDone) {
      final SyncPullReport page = await _pullPage(
        limit: limit,
        firstPage: pages == 0,
        appliedAll: appliedAll,
        docUpdatedSinceFloor: docUpdatedSinceFloor,
        suppressQueueClear: windowTruncated,
      );
      pages++;
      hasMore = page.hasMore;
      windowTruncated |= page.docWindowTruncated;
      windowDone = page.windowDone;
      sawWindowCursor |= page.sawWindowCursor;
      cleared += page.confirmedQueueEntries;
      page.entities.forEach((String entity, int count) {
        totals[entity] = (totals[entity] ?? 0) + count;
      });
      if (pages >= maxPullPages) {
        // 跑了这么多页还没到底 ⇒ 主机侧分页有问题，**如实报告为「没拉完」**
        // 而不是假装完成（宁可诚实地说「还没同步完」，也不要看起来精确的错误）

        break;
      }
    }

    return SyncPullReport(
      entities: totals,
      nextCursors: cursors.getAll(),
      confirmedQueueEntries: cleared,
      pages: pages,
      hasMore: hasMore,
      docWindowTruncated: windowTruncated,
      windowDone: windowDone,
      sawWindowCursor: sawWindowCursor,
      // 旧主机 + 截断 ⇒ 它没有续页能力，客户端**补不回来** ⇒ 上层据此提示升级
      windowIncomplete: windowTruncated && !sawWindowCursor,
    );
  }

  /// 一页 `pull`（协议层：请求 → 落库 → 存游标），由 [pull] 循环驱动。
  ///
  /// [firstPage] 决定**要不要带最近更新窗口**。窗口是「当前时刻 − 窗口长度」，
  /// 每页都带会出两个问题（都实测得到）：
  ///
  /// - 窗口本身取满一页 ⇒ `has_more` **永远是 true** ⇒ 稳态同步永远「拉不完」
  /// - 窗口取到的是**最新**那一批，若每页都带，后页会把早先跳过的行重复带回来
  ///
  /// 所以**只有第一页带窗口**：窗口是「这一轮同步开始时，最近动过的单据」，
  /// 一轮只要取一次就够（它本来就是拿来补 `created_at` 感知不到的状态变化）。
  ///
  /// [docUpdatedSinceFloor]（#50，2026-10-15）= 窗口下界的**离线兜底**：
  /// 固定 7 天窗口在「离线超过 7 天」时会把窗口外的改单**永远**漏掉
  /// （主分页游标是 `created_at`，不回头）。调用方把「上次成功同步 − 缓冲」
  /// 传进来，下界取**更早者** —— 整个离线跨度都被窗口盖住。协议不变
  /// （仍是一个 `doc_updated_since` 参数）。
  Future<SyncPullReport> _pullPage({
    int? limit,
    bool firstPage = true,
    required Set<String> appliedAll,
    int? docUpdatedSinceFloor,
    bool suppressQueueClear = false,
  }) async {
    final int now = _clock();
    final Map<String, String> since = cursors.getAll();

    // 最近更新窗口的下界 = 「现在 − [docUpdateWindow]」，但**不晚于**
    // [docUpdatedSinceFloor]（取更早者）。传绝对毫秒（不传天数）。
    //
    // P2 #9（2026-10-24，业务审查 §3.7）：**用主机估算时间，不用手机裸时钟** ——
    // `/api/health` 的 `server_time` 已经由调用方喂进 [recordClockOffset]，
    // 手机快 10 天时裸时钟会让整个窗口落在**未来**（什么都拉不到、状态永不更新）。
    // 未记录偏移（`offsetMs == 0`）时与从前等价。
    int? docUpdatedSince;
    if (docUpdateWindow != null && firstPage) {
      final int defaultBound =
          estimatedServerTime() - docUpdateWindow!.inMilliseconds;
      docUpdatedSince =
          docUpdatedSinceFloor == null || docUpdatedSinceFloor >= defaultBound
          ? defaultBound
          : docUpdatedSinceFloor;
    }

    final TransportResponse response = await transport.send(
      TransportRequest(
        method: 'GET',
        uri: baseUri
            .resolve(pullPath)
            .replace(
              queryParameters: <String, String>{
                ...since,
                if (docUpdateWindow != null &&
                    !since.containsKey(SyncCursorKeys.docUpdates))
                  SyncCursorKeys.docUpdates: 'start',
                'limit': '${limit ?? pageLimit}',
                if (docUpdatedSince != null)
                  'doc_updated_since': '$docUpdatedSince',
              },
            ),
        headers: _headers(),
      ),
    );

    if (response.statusCode != 200) {
      throw SyncHttpException(response.statusCode, response.body);
    }

    final SyncPullResult result = SyncPullResult.fromJson(
      _jsonBody(response.body),
    );

    // #55 B 期（2026-12-06）：窗口这条流自己的完成标志与能力标志。
    // 判据是**主机给的游标**，不是本地猜：`complete/…` = 本轮读完；
    // 没有这个键 = 主机不支持续页（旧主机）。
    final String? windowCursor = result.nextCursors[SyncCursorKeys.docWindow];
    final bool windowDone =
        windowCursor == null || windowCursor.startsWith('complete/');
    final bool sawWindowCursor = windowCursor != null;

    int cleared = 0;

    db.transaction<void>(() {
      // 按 [applyOrder] 落库（**不是** §8.2 的字段顺序）。
      // 行 id 加进**整轮累计**的 [appliedAll]（#49）—— 各页共用同一个集合，
      // 最后一页用它做 [SyncQueueDao.clearConfirmed]。
      for (final String table in applyOrder) {
        final List<Map<String, Object?>>? rows = result.entities[table];
        if (rows == null) continue;
        for (final Map<String, Object?> row in rows) {
          _upsertRow(table, row);
          appliedAll.add(row['id']! as String);
        }
      }
      // 游标：原样保存主机返回值，**不解析**
      cursors.upsertAll(result.nextCursors, now: now);
      // ⚠️ **队列清理只在「这一轮拉到底」时做**（2026-10-07，`docs/reply.md` §2）：
      // 从前每页都清 —— 主单排在后面的页时，队列条目先被清掉、单据后到，
      // 而且清早了会让「未同步影响」的叠加提前消失 ⇒ 库存显示**少计**
      // （Android 测试报告 ⑤）。`appliedAll` 是**本轮全部已落镜像**的 id 集合
      // （#49 整轮累计），`clearConfirmed` 只删「已 sent 且确实见到」的条目，其余照留。
      //
      // P0-3（2026-10-23，用户裁定）：再加一道闸 —— **窗口截断时不清**。
      // `doc_window_truncated` = 主机最新的状态变更没带全；此刻清掉已 sent
      // 的条目等于谎报「已同步」。`suppressQueueClear` 管多页轮次：第一页
      // 截断 ⇒ 后面每页都知道（只有第一页带窗口，截断只可能在第一页发生）。
      //
      // 2026-12-06（#55 B 期）：闸门再写显式一条 —— **窗口自己得读完**。
      // 判据 = `doc_window` 游标为 `complete/…`（或主机根本没给这个键）。
      // 与 `has_more` 是**两条流各自的完成标志**，不能只看 `has_more`。
      if (!result.hasMore &&
          windowDone &&
          !result.docWindowTruncated &&
          !suppressQueueClear) {
        cleared =
            queue.clearConfirmed(appliedAll) +
            queue.clearPreviouslyMirroredDocuments();
      }
    });

    return SyncPullReport(
      entities: <String, int>{
        for (final String table in SyncPullResult.entityNames)
          table: result.entities[table]?.length ?? 0,
      },
      nextCursors: result.nextCursors,
      confirmedQueueEntries: cleared,
      pages: 1,
      hasMore: result.hasMore,
      docWindowTruncated: result.docWindowTruncated,
      windowDone: windowDone,
      sawWindowCursor: sawWindowCursor,
    );
  }

  /// 落一行。**表名已在 [SyncPullResult.fromJson] 收窄到 9 个实体**，
  /// 所以这里拼进 SQL 的表名不可能来自客户端输入（`documents` 那一路
  /// 走的是 `createDocument`，与这里无关）。
  ///
  /// 用 `ON CONFLICT(id) DO UPDATE` 而非 `INSERT OR REPLACE`：
  /// 后者是「删了再插」，在开启外键时会被子行引用挡下
  /// （`documents` 被五张表引用）。真正的 upsert 不删行。
  void _upsertRow(String table, Map<String, Object?> row) {
    if (!SyncPullResult.entityNames.contains(table)) {
      throw ArgumentError('不在实体白名单内的表名：$table');
    }
    final Object? id = row['id'];
    if (id is! String || id.isEmpty) {
      throw FormatException('$table 的行缺少 id：$row');
    }
    // v6（2026-10-29）：`documents.business_day` 是**派生列**，主机 payload 里没有
    // （它不属于 `Document` 实体，是 `occurred_at` 的函数）。
    // 镜像侧按同一个纯函数补算 —— 与 `Document.toRow()` 逐字一致。
    //
    // ⚠️ 为什么不改同步协议让主机下发：协议变更会让「旧电脑 + 新手机」直接失效
    // （`docs/sync_protocol.md` 的兼容承诺）。而 business_day 只影响**显示顺序**、
    // 不参与任何计算，重算的偏差仅限「手机与主机不在同一时区」时的跨日边界。
    if (table == Schema.documents && row['business_day'] == null) {
      final Object? occurred = row['occurred_at'];
      if (occurred is int) {
        row = <String, Object?>{
          ...row,
          'business_day': businessDayOf(occurred),
        };
      }
    }
    final List<String> columns = row.keys.toList(growable: false);
    final String marks = List<String>.filled(columns.length, '?').join(', ');
    final String assignments = <String>[
      for (final String column in columns)
        if (column != 'id') '$column = excluded.$column',
    ].join(', ');

    try {
      _raw.execute(
        'INSERT INTO $table (${columns.join(', ')}) VALUES ($marks) '
        'ON CONFLICT(id) DO UPDATE SET $assignments',
        <Object?>[for (final String column in columns) row[column]],
      );
    } on SqliteException catch (error) {
      // 唯一的非 id 约束是 `documents.doc_no`（UNIQUE）。
      // 主机侧 `doc_no` 本身唯一，所以这条在正常同步里**不该出现** ——
      // 出现即意味着本地镜像已损坏（例如本地占位单号撞上了主机单号）。
      // 包一层 StateError 把「哪张表、哪一行、什么约束」讲清楚，
      // 否则调用方只看到一句 `SqliteException(2067)`。
      throw StateError(
        '落库 $table 的行（id=$id）失败：${error.message}\n'
        '若为 UNIQUE 冲突：主机侧 doc_no 唯一，正常同步不会撞 —— '
        '大概率是本地镜像损坏（本地占位单号与主机单号相同）。'
        '修复路径是重建镜像 + 全量重新拉取（游标清空即从头拉）。',
      );
    }
  }

  // ------------------------------------------------------- 未同步影响（delta）

  /// 一条队列条目对**库存数量**的影响（纯函数，`sync_protocol.md` §一）。
  ///
  /// C1：实现搬到了 [StockDelta.deltaOf]（手机端库存视图不依赖传输层也要用
  /// 同一份计算）；此处保留原 API 作转调 —— 行为零变化。
  ///
  /// 只做 `±quantity` 累加：**不算成本、不算往来、不算盘点**（盘点诚实贡献 0）。
  static Map<String, int> deltaOf(SyncQueueEntry entry) =>
      StockDelta.deltaOf(entry);

  /// 全部「已发生、但权威状态还没包含」的库存影响之和（`pending` + `sent` +
  /// `failed` 都算）。UI 的表达式是：
  ///
  /// ```
  /// 显示库存 = 权威镜像 + delta   ← 用 stockViewOf 一次算好
  /// ```
  ///
  /// C1：转调 [StockDelta.unsyncedDelta]（行为零变化）。
  Map<String, int> unsyncedDelta() =>
      StockDelta(db: db, queue: queue).unsyncedDelta();

  /// 给 UI 用：`权威库存 + 未同步影响`，并给出拆解（C1：转调 [StockDelta]）。
  ///
  /// 「权威镜像 10、未同步 −3」这样的拆解要能点开看到是哪几张单 ——
  /// 所以返回结构里带 [StockView.contributors]。
  StockView stockViewOf(String productId) =>
      StockDelta(db: db, queue: queue).stockViewOf(productId);

  // ---------------------------------------------------------------- 时钟

  /// 记录时钟偏移（配对 / 每次 `health` 之后调用）。
  ///
  /// `offset = server_time - client_time`；离线期间用
  /// `client_time + offset` **估算** `occurred_at` 并标记 `time_estimated = 1`
  /// （`sync_protocol.md` §七）。
  int recordClockOffset(int serverTime) {
    final int now = _clock();
    final int offset = serverTime - now;
    clockOffset.set(offset, now: now);
    return offset;
  }

  /// 估算「现在」的主机时刻
  int estimatedServerTime() => _clock() + clockOffset.offsetMs;

  static Map<String, Object?> _jsonBody(String body) {
    final Object? decoded = jsonDecode(body);
    if (decoded is! Map) {
      throw const FormatException('响应体不是 JSON 对象');
    }
    return Map<String, Object?>.from(decoded);
  }
}

/// `pull` 的结果摘要（供调用方展示 / 测试断言）
class SyncPullReport {
  const SyncPullReport({
    required this.entities,
    required this.nextCursors,
    this.confirmedQueueEntries = 0,
    this.pages = 1,
    this.hasMore = false,
    this.docWindowTruncated = false,
    this.windowDone = true,
    this.sawWindowCursor = false,
    this.windowIncomplete = false,
  });

  /// 每个实体本次落库的行数（**本次 `pull` 全部页的合计**）
  final Map<String, int> entities;

  /// 主机返回的新游标（已原样存进 `sync_cursor`）
  final Map<String, String> nextCursors;

  /// 本次清除的队列条目数（`sent` 且已确认）
  final int confirmedQueueEntries;

  /// 本次实际请求了几页（1 = 一页就到底）
  final int pages;

  /// **还没拉完**（`_pullPage` 的 `has_more`，或循环撞上 `maxPullPages`）。
  ///
  /// 调用方**不许**在它为 `true` 时说「同步完成」—— 镜像只是部分权威，
  /// 库存 / 往来都是残缺的（2026-10-07 裁定，`docs/reply.md` §1）。
  final bool hasMore;

  /// 本页的**更新窗口**是否已读完（`doc_window` 游标为 `complete/…`，或主机没给该键）。
  /// 与 [hasMore] 并列：**两条流各自完成**，清队列要两者都成立。
  final bool windowDone;

  /// 主机这次有没有给 `doc_window`（= 支持旧式窗口续页）。
  final bool sawWindowCursor;

  /// **更新没同步全，而且回不来**：窗口截断 + 主机不支持续页（旧主机）。
  /// 上层必须据此提示「升级电脑端」，**不许**显示「同步完成」（reply.md §六）。
  final bool windowIncomplete;

  /// 「最近更新窗口」取满了（P0-3，2026-10-23）—— 主机**最新**的状态变更
  /// （收款 / 签收 / 拒收）没带全。为 `true` 时本轮**没有清理同步队列**：
  /// 已 sent 的条目要留到某一轮窗口不截断（最新状态确实到了）才清。
  final bool docWindowTruncated;

  int get totalRows => entities.values.fold<int>(0, (int a, int b) => a + b);
}

/// `push` 的结果摘要
class SyncPushReport {
  const SyncPushReport({
    this.attempts = 0,
    this.sent = 0,
    this.conflicts = 0,
    this.rejected = 0,
    this.retried = 0,
    this.errors = const <String>[],
    this.lastError,
    this.batches = 0,
    this.remaining = 0,
    this.confirmedTotal = 0,
  });

  static const SyncPushReport empty = SyncPushReport();

  final int attempts;

  /// 主机收下（`applied` / `already_exists`）→ 条目转为 `sent`
  final int sent;

  /// 乐观锁冲突 → 本地已被 `server_state` 覆盖、条目已删
  final int conflicts;

  /// 业务拒绝 → 已排重试（回执分类见 `sync_protocol.md` §8.5）
  final int rejected;

  /// 排入重试（含传输失败、无回执）
  final int retried;

  final List<String> errors;
  final String? lastError;

  /// **[pushAll] 专用**：实际推了几批（单批 [push] 恒为 0）。
  /// 撞上 [SyncClient.pushBatchCap] 时它 = 上限，且 [remaining] > 0。
  final int batches;

  /// **[pushAll] 专用**：推完后仍处 `pending` 的条数。
  /// `> 0` = 撞了批数上限 ⇒ 调用方**必须**如实说「还有 N 条待传」，
  /// 不许报「同步完成」（#48，外测 R09 的直接教训）。
  final int remaining;

  /// **[pushAll] 专用**：批间 `pull` 确认清掉的队列条目总数。
  final int confirmedTotal;
}

/// 单商品的库存视图：`权威 + 未同步`
class StockView {
  const StockView({
    required this.productId,
    required this.authoritative,
    required this.unsynced,
    this.contributors = const <SyncQueueEntry>[],
  });

  final String productId;

  /// 权威镜像（来自主机）
  final int authoritative;

  /// 未同步影响（本地 ± 累加）
  final int unsynced;

  /// 贡献该影响的队列条目 —— UI 展开「这 3 件是哪张单卖的」
  final List<SyncQueueEntry> contributors;

  int get display => authoritative + unsynced;

  /// 是否有未同步影响（UI 决定是否展示那行拆解）
  bool get hasUnsynced => unsynced != 0;
}

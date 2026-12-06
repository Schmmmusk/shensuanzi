import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:sqlite3/sqlite3.dart';

/// 主机侧同步服务（`docs/sync_protocol.md`）—— **协议的服务端实现**。
///
/// ## 包边界（2026-09-25 裁定）
///
/// 本类在 **host** 而不是 core：
///
/// | 放哪 | 什么 |
/// |---|---|
/// | `shensuanzi_core` | 同步**协议**：DTO（`SyncOperation` / `SyncPushRequest` / `SyncPullResult` …）、游标编解码、白名单 |
/// | **本包** | 同步**服务端**：`SyncServer`（协议处理 + RuleEngine 分派） |
/// | 根 Flutter 应用 | HTTP 渲染层与 UI |
///
/// ## 边界
///
/// - **落库一律走 [RuleEngine]**（`Agents.md` 纪律 9）：客户端只推 `Document`，
///   主机按 `doc_type` 分派规则。`SyncServer` 自己**不写任何流水**。
/// - **表名 / 列名必须先过白名单**（纪律 10）：见 [SyncWhitelist]。
///   本文件里所有拼进 SQL 的表名都只来自白名单常量或 `Schema.*` 常量，
///   **没有任何一处来自客户端输入**。
/// - **一条 op 一个事务**。失败只影响该条，不回滚同一批里的其它条目
///   （它们是各自独立的队列条目，见 §六）。
class SyncServer {
  SyncServer(this.db, {this.onInternalError, this.onApplied})
    // ⚠️ **单一通道**（#22 裁定 §二②，2026-10-09）：`RuleEngine` 的内部错误也走
    // 这一个出口 —— 它自己不再另开日志。否则同一条错误（规则内部 bug）会在
    // 「规则层」和「同步层」各记一次，且两边标签不同，日志里看不出是一件事。
    : _engine = RuleEngine(db, onInternalError: onInternalError),
      _products = ProductService(db);

  final Db db;
  final RuleEngine _engine;

  /// **内部错误的日志出口**（§CS·五 裁定 ③，2026-10-08）。
  ///
  /// 客户端只拿到一句中文结论（[syncFailureReason]）；**原始异常 + 堆栈走这里**
  /// 进主机日志 —— 两个通道不混（与 M15 同一条纪律）。`null` = 不记（测试 /
  /// 自检里常见），不影响任何行为。
  final void Function(String label, Object error, StackTrace stack)?
  onInternalError;

  /// **真的落库了 N 条**（`applied`）时回调一次（#40⑤，2026-10-18 裁定甲）。
  ///
  /// ⚠️ **只在 `applied > 0` 时调**，且**不是**「任何认证请求」：
  /// 手机每 30 秒来 pull 一次也会过鉴权，拿那个当信号会让电脑端每半分钟
  /// 重建一次界面（`docs/reply.md` 明确要求「宁可多一个精确回调」）。
  final void Function(int appliedCount)? onApplied;

  /// 商品建档的**编码改派**（D1，2026-10-08）。
  ///
  /// ⚠️ 本类只**调用**它，不自己算编码 —— 改派逻辑的唯一出处是
  /// `ProductService.resolvePreferredCode`（`docs/reply.md` 裁定 §二②）。
  /// 自己算的话，「桌面建档」与「同步建档」会各写一套（纪律 5）。
  final ProductService _products;

  Database get _raw => db.raw;

  /// 一次拉取每个实体的最大行数
  static const int defaultPullLimit = 500;

  /// `limit` 上限（P2 #6，2026-10-24）：超过即 400 —— 一次拉全库的内存峰值
  /// 不可控，且客户端每页都按 `limit` 循环，超大值等于绕过分页。
  static const int maxPullLimit = 1000;

  /// `createDocument` 的 payload 允许出现的顶层字段（`sync_protocol.md` §8.1）
  static const Set<String> documentPayloadKeys = <String>{
    'document',
    'lines',
    'immediate_payments',
    'allocations',
  };

  /// `documentAction` 的 payload 允许出现的顶层字段（`sync_protocol.md` §三）
  static const Set<String> actionPayloadKeys = <String>{
    'action',
    'occurred_at',
  };

  /// v1 唯一落地的动作（R-3.1：动作只做**单向终态转变**）
  static const String markDeliveredAction = 'mark_delivered';

  // ------------------------------------------------------------ 推送

  /// 批量推送（`sync_protocol.md` §8.1）。**逐条独立处理**，互不影响。
  ///
  /// [now] = 主机当前时间（毫秒）。**必须由调用方传入**，不在内部取 ——
  /// 这样单测可复现，也让「主机时钟为准」成为显式约定。
  List<SyncResponse> push(List<SyncOperation> operations, {required int now}) {
    final responses = <SyncResponse>[];
    final conflicts = <(String, String), SyncResponse>{};
    for (final op in operations) {
      final key = (op.entity, op.entityId);
      final response = conflicts[key] ?? handle(op, now: now);
      responses.add(response.forOperation(op.operationId));
      if (response.status == SyncStatus.conflict) conflicts[key] = response;
    }
    // #40⑤：只有**真的写进去了**才通知界面刷新
    final int applied = responses
        .where((SyncResponse r) => r.status == SyncStatus.applied)
        .length;
    if (applied > 0) onApplied?.call(applied);
    return responses;
  }

  /// 处理单条操作。
  SyncResponse handle(SyncOperation op, {required int now}) {
    try {
      if (!SyncWhitelist.isWritableTable(op.entity)) {
        return _malformedRequest(
          op,
          '白名单',
          StateError('entity 不在白名单：${op.entity}'),
          RejectCode.notWritableTable,
        );
      }
      switch (op.operation) {
        case SyncOpType.createDocument:
          return _createDocument(op, now);
        case SyncOpType.createMasterData:
          return _createMasterData(op, now);
        case SyncOpType.updateMasterData:
          return _updateMasterData(op, now);
        case SyncOpType.deleteMasterData:
          return _deleteMasterData(op, now);
        case SyncOpType.documentAction:
          return _applyAction(op, now);
      }
    } on FormatException catch (error) {
      // 游标 / payload.lines 解析失败：`error.message` 是**开发向**的（含字段名）
      // ⇒ 只进日志，回执给码 + 通用中文。
      return _malformedRequest(
        op,
        '参数不合法',
        error,
        RejectCode.malformedParameter,
      );
    } catch (error, stack) {
      // §CS·五 裁定 ③（2026-10-08）：**领域异常先分类，再回一句中文**。
      // 原来这里写 `'操作失败：$error'` —— `SqliteException.toString()` 带着
      // 整条 SQL 与绑定参数，等于把客户端 payload 原样回传（M15 同一类问题）。
      onInternalError?.call('同步操作失败（${op.operation.wire}）', error, stack);
      return SyncResponse.rejected(
        op.entityId,
        syncFailureReason(error),
        code: storageRejectCode(error),
      );
    }
  }

  /// **协议违反的统一处置**（2026-10-09 裁定，`docs/reply_review.md` §CV·十五）。
  ///
  /// 这类分支**都不该是用户可见的 `rejected`** —— 它们全是**客户端实现的 bug**
  /// （白名单外 / entity 不符 / 字段类型不符 / 游标不合法…），**用户看了也修不了**
  /// （`ui_principles.md §五`：错误信息说怎么办，不说哪里错了）。
  ///
  /// ⇒ 与 [handle] 的兜底 catch **同一处置**：**原始细节走 `onInternalError` 进主机日志**
  /// （诊断要看的就是它），回执只给一句**通用中文** [malformedSyncRequestReason]。
  SyncResponse _malformedRequest(
    SyncOperation op,
    String cause,
    Object detail,
    RejectCode code,
  ) {
    onInternalError?.call(
      '同步操作失败（${op.operation.wire}：$cause）',
      detail,
      StackTrace.current,
    );
    return SyncResponse.malformed(op.entityId, code);
  }

  // ------------------------------------------------------------ documentAction

  /// `documentAction` 通道（R-3，2026-09-29 裁定）。
  ///
  /// **动作只做单向终态转变**：v1 唯一的动作是 [markDeliveredAction]
  /// （`in_transit → delivered`）。转变本体在 `RuleEngine.markDelivered`
  /// （**规则的实现只应有一处**，纪律 9），本方法只做协议层的两件事：
  /// **payload 校验** 与 **回执分类**（R-3.4 的分类原则）：
  ///
  /// | 情形 | 回执 |
  /// |---|---|
  /// | 转变执行 | `applied` |
  /// | 已是 `delivered` / `settled`（重复签收） | `alreadyExists` |
  /// | **状态不匹配**（draft / confirmed / cancelled） | `conflict` + `server_state` —— 客户端自动对齐 |
  /// | 规则不允许（docType 不适用 / 单据不存在 / 参数错） | `rejected` |
  /// | 未知动作名 | `rejected` + `unknown_action: <名>` |
  ///
  /// 并发语义是 **FAW（first-arrival-wins）**（R-3.3 / R-3.5）：客户端时钟不可信，
  /// **到达主机顺序是唯一可观测的真相** —— 谁先到谁生效，后到者拿
  /// `conflict` + 主机状态。v1 没有 cancel 动作，两台设备不会同时做互斥的事
  /// （R-3.5 的场景在 v1 不发生；FAW 是「将来加 cancel 时」的判定规则）。
  ///
  /// `occurred_at`（客户端提供）**仅展示用，不参与任何判定、不落库**
  /// （R-3.3：不引入 `delivered_at` —— 主机 `updated_at` 已记录状态何时变化）。
  SyncResponse _applyAction(SyncOperation op, int now) {
    if (op.entity != Schema.documents) {
      return _malformedRequest(
        op,
        'entity 不符',
        StateError(
          'documentAction 的 entity 必须是 ${Schema.documents}，实际 ${op.entity}',
        ),
        RejectCode.notWritableTable,
      );
    }
    final Set<String> unknownKeys = op.payload.keys.toSet().difference(
      actionPayloadKeys,
    );
    if (unknownKeys.isNotEmpty) {
      return _malformedRequest(
        op,
        '未知字段',
        'documentAction payload 含未知字段：${unknownKeys.join(', ')}'
            '（允许：${actionPayloadKeys.join(', ')}）',
        RejectCode.unknownField,
      );
    }
    final Object? action = op.payload['action'];
    if (action is! String || action.isEmpty) {
      return _malformedRequest(
        op,
        '缺 action',
        'payload.action 缺失或不是字符串',
        RejectCode.missingField,
      );
    }
    if (action != markDeliveredAction) {
      return _malformedRequest(
        op,
        '未知动作',
        'unknown_action: $action（v1 只支持 $markDeliveredAction）',
        RejectCode.unknownAction,
      );
    }
    final Object? occurredAt = op.payload['occurred_at'];
    if (occurredAt != null && occurredAt is! int) {
      return _malformedRequest(
        op,
        'occurred_at 类型不符',
        'payload.occurred_at 必须是 UTC 毫秒整数（实际 ${occurredAt.runtimeType}）',
        RejectCode.fieldTypeMismatch,
      );
    }

    final RuleOutcome outcome = _engine.markDelivered(
      documentId: op.entityId,
      now: now,
    );
    switch (outcome.status) {
      case RuleStatus.applied:
        return SyncResponse(entityId: op.entityId, status: SyncStatus.applied);
      case RuleStatus.alreadyExists:
        return SyncResponse(
          entityId: op.entityId,
          status: SyncStatus.alreadyExists,
        );
      case RuleStatus.rejected:
        // R-3.4 分类：引擎拒绝有两种，回执语义不同 ——
        // **状态不匹配**（单据存在、类型也对，但前提不成立）→ `conflict`，
        // 让客户端用 server_state 对齐；**规则不允许**（类型不符 / 不存在）→ `rejected`。
        //
        // P2 #10（2026-10-24，业务审查 §3.7）：判据必须**先看 `reason_code`** ——
        // 从前只看「存在且是 delivery」，主机内部错误（`rule_internal_error`）
        // 也会被判成 conflict，客户端据此用 server_state 覆盖本地并**删掉队列
        // 条目** ⇒ 那次改动静默丢失。
        // `actionNotApplicable` 同时覆盖「类型不适用」和「状态不适用」，
        // 所以还要 doc_type 是 delivery 才判 conflict（非 delivery ⇒ rejected，
        // 与「规则不允许」一致）；内部错误码不是 actionNotApplicable，天然走 rejected。
        final Row? row = _findRow(Schema.documents, op.entityId);
        final bool stateMismatch =
            outcome.code == RejectCode.actionNotApplicable &&
            row != null &&
            row['doc_type'] == DocType.delivery.wire;
        if (stateMismatch) {
          return SyncResponse(
            entityId: op.entityId,
            status: SyncStatus.conflict,
            serverState: Map<String, Object?>.from(row),
          );
        }
        return SyncResponse.rejected(
          op.entityId,
          outcome.reason ?? ruleInternalErrorReason,
          code: outcome.code ?? RejectCode.ruleInternalError,
        );
    }
  }

  // ------------------------------------------------------------ createDocument

  SyncResponse _createDocument(SyncOperation op, int now) {
    if (op.entity != Schema.documents) {
      return _malformedRequest(
        op,
        'entity 不符',
        StateError(
          'createDocument 的 entity 必须是 ${Schema.documents}，实际 ${op.entity}',
        ),
        RejectCode.notWritableTable,
      );
    }

    final Set<String> unknownKeys = op.payload.keys.toSet().difference(
      documentPayloadKeys,
    );
    if (unknownKeys.isNotEmpty) {
      return _malformedRequest(
        op,
        '未知字段',
        'createDocument payload 含未知字段：${unknownKeys.join(', ')}'
            '（允许：${documentPayloadKeys.join(', ')}）',
        RejectCode.unknownField,
      );
    }

    final Object? rawDocument = op.payload['document'];
    if (rawDocument is! Map) {
      return _malformedRequest(
        op,
        '缺 payload.document',
        'createDocument 缺少 payload.document',
        RejectCode.missingField,
      );
    }
    final Map<String, Object?> raw = Map<String, Object?>.from(rawDocument);

    final List<String> badColumns = SyncWhitelist.offendingColumns(
      Schema.documents,
      raw.keys,
    );
    if (badColumns.isNotEmpty) {
      return _malformedRequest(
        op,
        '不可写列',
        'documents 含不可写列：${badColumns.join(', ')}',
        RejectCode.unwritableColumn,
      );
    }

    final Map<String, Object?> values = SyncValueCheck.normalize(raw);
    if (values['id'] != op.entityId) {
      return _malformedRequest(
        op,
        'id 不符',
        'payload.document.id（${values['id']}）必须等于 entity_id（${op.entityId}）',
        RejectCode.idMismatch,
      );
    }

    // 主机专属字段补默认值。客户端的值不可能覆盖它们 ——
    // 白名单已把 hostOnlyColumns 挡在外面，所以展开顺序是安全的。
    final Map<String, Object?> row = <String, Object?>{
      'total_amount': 0,
      'paid_amount': 0,
      'time_estimated': 0,
      'created_at': now,
      'updated_at': now,
      ...values,
      // 3b-2（2026-10-24，业务审查 §3.5-1）：**单号只由主机分配** ——
      // 客户端发来的 `doc_no` 一律丢弃（`documents` 的可写列里有它，
      // 从前会被原样采用；空串 ⇒ `_prepare` 生成正式号）。
      'doc_no': '',
    };

    // ⚠️ **两个 try 分开**（§CV·十九 裁定）：原来合成一个 catch ⇒ detail 里分不清是
    // `document` 还是 `lines` 出的问题，而 `reason` 已是通用文案 ⇒ **日志是唯一线索**。
    // 码**不变**（都是 `fieldTypeMismatch`）：客户端对两者是同一件事（协议错误、重试无意义），
    // 拆码只会让协议面变宽；**区分只服务于排查** ⇒ 落在 detail 上。
    final Document document;
    try {
      document = Document.fromRow(row);
    } catch (error) {
      return _malformedRequest(
        op,
        'document 字段类型不符',
        'document 字段类型不符：$error'
            '（必填 id / doc_type / status / occurred_at）',
        RejectCode.fieldTypeMismatch,
      );
    }

    final List<DocumentLine> lines;
    try {
      lines = _linesFrom(op.payload['lines'], documentId: op.entityId);
    } catch (error) {
      return _malformedRequest(
        op,
        'lines 类型不符',
        'lines 类型不符：$error（元素是完整 wire 行，含客户端生成的 id）',
        RejectCode.fieldTypeMismatch,
      );
    }

    final List<PaymentEntry> immediate = _jsonList(
      op.payload['immediate_payments'],
      'immediate_payments',
      PaymentEntry.fromJson,
    );
    final List<Allocation> allocations = _jsonList(
      op.payload['allocations'],
      'allocations',
      Allocation.fromJson,
    );

    // 落库一律走 RuleEngine（纪律 9）：互斥校验、按 doc_type 分派、
    // seq_no 分配、流水写入、paid_amount 刷新全在里面。
    // 事务也由 RuleEngine 开 —— 此处**不再包一层**。
    return _mapOutcome(
      op.entityId,
      _engine.dispatch(
        document: document,
        lines: lines,
        immediatePayments: immediate,
        allocations: allocations,
        now: now,
      ),
    );
  }

  // ------------------------------------------------------------ 主数据

  /// `createMasterData`（`sync_protocol.md` §8.1）。
  ///
  /// ## 商品编码的「主机改派」（D1，2026-10-08）
  ///
  /// 手机**离线**建档时，编码由客户端按**自己镜像**的 `max(code)+1` 生成
  /// （`reply_review.md` §CH 提案 A §3）。主机的并发现实是「另一台设备
  /// （或电脑上）可能已经用了同一个码」—— 于是：
  ///
  /// - 客户端的编码**可用** ⇒ 原样采用（用户无感）；
  /// - **已被别的商品占用** ⇒ 主机**改派**一个新的编码。
  ///
  /// 客户端不为此多发一次往返：它靠 **pull 回写镜像**拿到真实编码
  /// （镜像行与这里同 id ⇒ `SyncClient._upsertRow` 直接覆盖，
  /// 见 `sync_client.dart` 的 UPSERT 说明）。
  ///
  /// ⚠️ 判定一律走 [ProductService.resolvePreferredCode]（**改派唯一出处**）；
  /// 本方法只决定「**什么时候**该改派」= 建商品时。其它主数据表原样落库。
  SyncResponse _createMasterData(SyncOperation op, int now) {
    // #31（2026-10-16 裁定甲·①）：`opening_quantity` 是**可选**的建档期初
    // （手机「新建商品 + 当前库存」）—— 它不是 products 的列，必须**先抽出来**，
    // 否则 `_requireMasterData` 的白名单会把整条 op 拒成「不可写列」。
    // 只允许 products 建；其它表 / 类型不符 / ≤ 0 都是客户端 bug ⇒ 通用中文 + 码
    //（**malformed**，不进重试 —— 与 §CV·十五 的「协议违反」同一通道）。
    final Object? rawOpening = op.payload['opening_quantity'];
    final int? openingQuantity;
    if (rawOpening == null) {
      openingQuantity = null;
    } else if (op.entity != Schema.products) {
      return _malformedRequest(
        op,
        '期初字段用错表',
        StateError('opening_quantity 只支持 products，实际 ${op.entity}'),
        RejectCode.malformedParameter,
      );
    } else if (rawOpening is! int || rawOpening <= 0) {
      return _malformedRequest(
        op,
        '期初字段类型/取值不符',
        StateError(
          'opening_quantity 必须是正整数，实际 $rawOpening'
          '（${rawOpening.runtimeType}）',
        ),
        RejectCode.malformedParameter,
      );
    } else {
      openingQuantity = rawOpening;
    }

    // 抽掉 opening 字段后才是纯行 payload（白名单校验与 INSERT 都吃它）
    final Map<String, Object?> opPayload = openingQuantity == null
        ? op.payload
        : <String, Object?>{
            for (final MapEntry<String, Object?> e in op.payload.entries)
              if (e.key != 'opening_quantity') e.key: e.value,
          };

    final SyncResponse? guard = _requireMasterData(op, payload: opPayload);
    if (guard != null) return guard;

    final Map<String, Object?> values = SyncValueCheck.normalize(opPayload);
    if (values['id'] != null && values['id'] != op.entityId) {
      return _malformedRequest(
        op,
        'id 不符',
        'payload.id（${values['id']}）必须等于 entity_id（${op.entityId}）',
        RejectCode.idMismatch,
      );
    }

    return db.transaction<SyncResponse>(() {
      if (_exists(op.entity, op.entityId)) {
        // 已存在还带期初 = 客户端 bug（期初只在建档路径处理，静默丢弃
        // 会让用户以为记了库存）⇒ 按协议违反处理。
        if (openingQuantity != null &&
            !_hasRecordedOpening(op, openingQuantity)) {
          return _malformedRequest(
            op,
            '重复建档带期初',
            StateError(
              'createMasterData 目标已存在（${op.entityId}）'
              '却带 opening_quantity —— 期初只在建档路径处理',
            ),
            RejectCode.malformedParameter,
          );
        }
        return SyncResponse(
          entityId: op.entityId,
          status: SyncStatus.alreadyExists,
        );
      }
      final SyncResponse response = _insertMasterData(op, values, now);
      // **同一事务**内落期初（裁定①的硬约束：要么都成、要么都不做）——
      // `Db.transaction` 支持嵌套（depth 计数），内层与外层合一并提交。
      // dispatch 失败 ⇒ 异常抛出 ⇒ 外层整体回滚（商品行也不会留下）。
      if (openingQuantity != null) {
        _dispatchOpeningStock(op, openingQuantity, now);
      }
      return response;
    });
  }

  /// 建档期初落账（#31 裁定甲·①）：造一张 **stocktake 文档**走
  /// [RuleEngine.dispatch] —— 与桌面期初（`StocktakeService`）**同一条数据通路**
  /// （RULE-009：总额 0；成本走 `CostPolicy.surplusCost`）。
  ///
  /// - **lines.quantity = 实际数量（最小单位）**，host 端按「实际 vs 账面」算
  ///   diff（`_actualFromLines` 的既有语义）⇒ 客户端镜像滞后不影响正确性；
  /// - **必须已在事务内调用** —— 与建档原子（裁定①）。
  /// - 失败（商品侧约束等）⇒ 抛出 ⇒ 外层事务整体回滚 + `handle` 兜底分类。
  // 旧版用了随机单据 ID；仅认可同一建档时刻、同一商品的一行建档期初。
  bool _hasRecordedOpening(SyncOperation op, int quantity) => _raw.select(
    "SELECT 1 FROM document_lines l JOIN documents d ON d.id = l.document_id "
    "JOIN products p ON p.id = l.product_id WHERE p.id = ? AND l.quantity = ? "
    "AND d.doc_type = 'stocktake' AND d.remark = '建档期初' "
    "AND (d.id = ? OR (d.id NOT LIKE 'opening-%' AND d.created_at = p.created_at)) "
    "AND (SELECT COUNT(*) FROM document_lines other WHERE other.document_id = d.id) = 1 LIMIT 1",
    [op.entityId, quantity, _openingDocId(op)],
  ).isNotEmpty;

  String _openingDocId(SyncOperation op) =>
      'opening-${op.operationId ?? op.entityId}';

  void _dispatchOpeningStock(SyncOperation op, int openingQuantity, int now) {
    final Document document = Document(
      id: _openingDocId(op),
      // 占位号：`RuleEngine._prepare` 会换成正式单号（PD 前缀，与桌面期初同款）
      docNo: '${Document.pendingDocNoPrefix}${op.entityId}',
      docType: DocType.stocktake,
      status: DocStatus.confirmed,
      totalAmount: 0,
      occurredAt: now,
      createdAt: now,
      updatedAt: now,
      remark: '建档期初',
    );
    // 录入单位 = 商品单位（客户端本批只按最小单位录入）⇒ `entryQuantity`
    // 缺省 = `quantity`（v3 口径：没切单位时录入原文就是最小单位数量）。
    final DocumentLine line = DocumentLine(
      id: newId(),
      documentId: document.id,
      productId: op.entityId,
      quantity: openingQuantity,
      unitPrice: 0,
      amount: 0,
    );
    final RuleOutcome outcome = _engine.dispatch(
      document: document,
      lines: <DocumentLine>[line],
      now: now,
    );
    if (outcome.status != RuleStatus.applied || outcome.document == null) {
      // 自己构造的单据被规则层拒绝 = 客户端 payload 问题或内部 bug ⇒
      // 抛给 `handle` 兜底（细节进日志，客户端拿通用中文 + 码；外层回滚）。
      throw StateError(
        '建档期初被规则层拒绝（${op.entityId}）：'
        '${outcome.reason ?? outcome.status.name}',
      );
    }
  }

  /// 主数据**落库**（建档路径的**唯一实现**）—— `createMasterData` 与
  /// `updateMasterData` 的 **upsert 分支**共用（§CV·3 裁定，2026-10-08）。
  ///
  /// ⚠️ **必须在事务内调用**：编码可能顺延自增（`products.code` 是 UNIQUE）。
  ///
  /// 商品编码的改派：判定一律走 [ProductService.resolvePreferredCode]
  /// （**改派唯一出处**）；本方法只决定「**什么时候**该改派」= 落库时。
  SyncResponse _insertMasterData(
    SyncOperation op,
    Map<String, Object?> values,
    int now,
  ) {
    Map<String, Object?> effective = values;
    if (op.entity == Schema.products) {
      final Object? rawCode = values['code'];
      if (rawCode != null && rawCode is! String) {
        // 不静默兜底：`code` 是 TEXT 列，塞数字会被 SQLite 存成文本，
        // 用户会看到一个莫名其妙的编码，而没人知道是谁塞的。
        // ⚠️ 这是**客户端 bug**（用户修不了）⇒ 细节进日志、回执只说通用中文（§CV·十五）。
        return _malformedRequest(
          op,
          'code 类型不符',
          StateError('products.code 必须是字符串，实际 ${rawCode.runtimeType}'),
          RejectCode.fieldTypeMismatch,
        );
      }
      effective = <String, Object?>{
        ...values,
        'code': _products.resolvePreferredCode(rawCode as String?),
      };
    }
    // created_at / updated_at / sync_version 由主机写（纪律 10 + §七）。
    //
    // C-1（2026-10-24，业务审查 §3.7 / 用户裁定 甲）：**update 触发的 upsert
    // 要接手 `base_version`** —— `sync_version = base + 1`。
    // 从前恒写 0：两次 update 乱序时，后到的**旧** update 满足 `v0 == base0`
    // ⇒ 直接覆盖新值（两个方向都会让旧值赢）。
    // `create` 没有 `base_version` ⇒ 仍从 0 起（既定契约不变）。
    // ⚠️ 写成 `op.baseVersion == null ? 0 : op.baseVersion! + 1`，
    // **不能**写 `(op.baseVersion ?? 0) + 1` —— 那会把 create 抬成 v1。
    _insertRow(op.entity, <String, Object?>{
      ...effective,
      'id': op.entityId,
      'created_at': now,
      'updated_at': now,
      'sync_version': op.baseVersion == null ? 0 : op.baseVersion! + 1,
    });
    return SyncResponse(entityId: op.entityId, status: SyncStatus.applied);
  }

  /// `updateMasterData`（`sync_protocol.md` §8.1）—— **upsert 语义**（§CV·3 裁定，2026-10-08）。
  ///
  /// | 主机该 id | 行为 |
  /// |---|---|
  /// | **存在** | 乐观锁校验 `base_version`：匹配 ⇒ 更新 + `sync_version + 1`；落后 ⇒ `conflict` + `server_state` |
  /// | **不存在** | **转为建档**（用 payload 的 id；**忽略 `base_version`**） |
  ///
  /// ## 为什么是 upsert（§CV·3 方案丙）
  ///
  /// 客户端队列**不合并**同一实体的 create / update，只保证**正常路径**按
  /// `created_at` 升序 push。一旦 create 进了重试（`next_retry_at` 后退），
  /// update 可能**先到主机** —— 旧实现（不存在 ⇒ `rejected`）会让这条编辑
  /// **永远补不上**（指数退避到死信）。
  ///
  /// upsert 把它**从根上消除**：create / update 谁先到都收敛到同一状态
  /// （`Agents.md §二·8`「主机永远赢」）。
  ///
  /// ⚠️ **仅主数据** —— 单据必须走 `RuleEngine`，**不存在** upsert 概念。
  SyncResponse _updateMasterData(SyncOperation op, int now) {
    final SyncResponse? guard = _requireMasterData(op);
    if (guard != null) return guard;

    if (op.baseVersion == null) {
      return _malformedRequest(
        op,
        '缺 base_version',
        'updateMasterData 必须带 base_version（乐观锁）',
        RejectCode.missingField,
      );
    }

    final Map<String, Object?> values = SyncValueCheck.normalize(op.payload);
    if (values['id'] != null && values['id'] != op.entityId) {
      return _malformedRequest(
        op,
        'id 不符',
        'payload.id（${values['id']}）必须等于 entity_id（${op.entityId}）',
        RejectCode.idMismatch,
      );
    }
    values.remove('id');
    // §CS·五 裁定 ①（2026-10-08）：**系统生成的字段一律以主机为准**。
    //
    // `products.code` 客户端**不该发**（`data_model.md §2.1`：由系统生成、用户不填）；
    // 就算发了也一律丢弃 —— 主机永远赢（`Agents.md §二·8`），且避免
    // 「客户端拿着**被改派前的过期 code** 来 update」撞 `products.code UNIQUE`
    // ⇒（修复前）`rejected` + 指数退避重试到死信，这张编辑永远补不上。
    //
    // 通用规则（`sync_protocol.md §8.1`）：**update payload 不含系统生成字段**。
    if (op.entity == Schema.products) {
      values.remove('code');
    }

    return db.transaction<SyncResponse>(() {
      final Row? current = _findRow(op.entity, op.entityId);
      if (current == null) {
        // upsert：主机没有该行 ⇒ 用 payload（已剥 `id` / 系统生成字段）建档。
        // `base_version` 在此**无意义**（没有可比对的版本），故不校验。
        // 编码由 `_insertMasterData` → `resolvePreferredCode(null)` 生成 / 改派。
        return _insertMasterData(op, values, now);
      }

      final int version = current['sync_version']! as int;
      if (version != op.baseVersion) {
        // 主机赢：把主机侧当前状态回给客户端（§四）
        return SyncResponse(
          entityId: op.entityId,
          status: SyncStatus.conflict,
          serverState: Map<String, Object?>.from(current),
        );
      }

      _updateRow(op.entity, op.entityId, <String, Object?>{
        ...values,
        'updated_at': now,
        'sync_version': version + 1,
      });
      return SyncResponse(entityId: op.entityId, status: SyncStatus.applied);
    });
  }

  SyncResponse _deleteMasterData(SyncOperation op, int now) {
    final SyncResponse? guard = _requireMasterData(op);
    if (guard != null) return guard;

    final Set<String> extraKeys = op.payload.keys.toSet().difference(
      const <String>{'id'},
    );
    if (extraKeys.isNotEmpty) {
      return _malformedRequest(
        op,
        '不可写列',
        'deleteMasterData 的 payload 只允许 id，实际含：${extraKeys.join(', ')}',
        RejectCode.unwritableColumn,
      );
    }

    return db.transaction<SyncResponse>(() {
      final Row? current = _findRow(op.entity, op.entityId);
      if (current == null) {
        // **幂等，不是错误**（#21 裁定「另 3 处」之 `主数据不存在`，2026-10-09）：
        // 多半是**另一台设备已经删了**，结果与本次意图一致 ⇒ 与「同一实体的
        // upsert 幂等」（§CV·五）同一口径：客户端不需要在本地合并多次操作，
        // 重推无害。原来这里 `rejected` + 指数退避重试到死信。
        return SyncResponse(
          entityId: op.entityId,
          status: SyncStatus.alreadyExists,
        );
      }
      if ((current['is_active']! as int) == 0) {
        return SyncResponse(
          entityId: op.entityId,
          status: SyncStatus.alreadyExists, // 已软删 → 幂等
        );
      }
      // 软删：只翻 is_active，**从不 DELETE**
      _updateRow(op.entity, op.entityId, <String, Object?>{
        'is_active': 0,
        'updated_at': now,
        'sync_version': (current['sync_version']! as int) + 1,
      });
      return SyncResponse(entityId: op.entityId, status: SyncStatus.applied);
    });
  }

  /// 主数据操作的公共前置：表必须是主数据表，且 payload 列名全在白名单内。
  /// 返回非 null 表示已经可以短路返回。
  SyncResponse? _requireMasterData(
    SyncOperation op, {
    Map<String, Object?>? payload,
  }) {
    // #31：`_createMasterData` 会先抽掉 `opening_quantity` 再把**纯行 payload**
    // 传进来做白名单校验（缺省 = 原样，update / delete 不受影响）。
    final Map<String, Object?> checked = payload ?? op.payload;
    if (!SyncWhitelist.isMasterData(op.entity)) {
      return _malformedRequest(
        op,
        '不支持的表',
        '${op.operation.wire} 只支持主数据表'
            '（${SyncWhitelist.masterDataTables.join(' / ')}），实际 ${op.entity}',
        RejectCode.notWritableTable,
      );
    }
    final List<String> badColumns = SyncWhitelist.offendingColumns(
      op.entity,
      checked.keys,
    );
    if (badColumns.isNotEmpty) {
      return _malformedRequest(
        op,
        '不可写列',
        '${op.entity} 含不可写列：${badColumns.join(', ')}',
        RejectCode.unwritableColumn,
      );
    }
    return null;
  }

  // ------------------------------------------------------------ 拉取

  /// 增量拉取（`sync_protocol.md` §8.2）。
  ///
  /// ## 游标语义
  ///
  /// | 实体 | 游标 | 为什么 |
  /// |---|---|---|
  /// | 四张流水 | `seq_no`（整数字符串） | `seq_no` 唯一且单调，`>` 即安全 |
  /// | `documents` | `"<created_at>\|<id>"` | `created_at` **不唯一**，见 [SyncCursor] |
  /// | `document_lines` | **无独立游标** | 明细随主单走，理由见下 |
  /// | 主数据（products / parties / accounts） | `"<updated_at>\|<id>"` | 主数据**会被改**，`created_at` 感知不到（R-13 方案 A） |
  ///
  /// **`document_lines` 没有独立游标是刻意的**：它**没有时间列**（`data_model.md`
  /// §3.2），而且明细与主单**在同一个事务里写入**，永远不会单独存在。
  /// 所以它按「本页 `documents`」取 —— 这正是 §8.2 只给了 `doc_since`
  /// 而没有 `line_since` 的原因。
  ///
  /// 因此 [limit] 限制的是**主单条数**；明细条数由「本页主单的明细总数」决定，
  /// **不额外截断** —— 截断会造出「有主单但明细不全」的镜像，
  /// 而那恰恰是「明细随主单走」要避免的状态。
  ///
  /// 对称地，明细也**不会越过本页**：`limit=1` 时只返回那 1 张主单的明细。
  /// 「不截断」与「不越界」是两件事 —— 前者指本页明细全给，后者指页边界一致。
  ///
  /// ## `has_more`（2026-10-07 新增，`docs/reply.md` §1）
  ///
  /// 任一**分页实体**本页取满 `limit` ⇒ `has_more = true`。客户端据此循环拉到底，
  /// 不再把「拉了一页」当「同步完成」（审查 #9 / Android 报告 ③）。
  ///
  /// [docUpdatedSince]（毫秒）= **最近更新窗口**的下界：非 `null` 时额外返回
  /// `updated_at > docUpdatedSince` 的主单（签收 / 拒收 / 收款后的状态变化），
  /// 与主分页并进同一个 `documents` 数组。窗口**只带主单、不带明细**——
  /// 明细没变；新单的明细由后续常规分页补齐。见 [pull] 里的说明。
  ///
  /// [limit] 对**每个分页实体独立生效**，各自推进：某一个先拉完不影响其它。
  SyncPullResult pull({
    String stockSince = '0',
    String moneySince = '0',
    String partySince = '0',
    String settleSince = '0',
    String docSince = '',
    String productsSince = '',
    String partiesSince = '',
    String accountsSince = '',
    int limit = defaultPullLimit,
    int? docUpdatedSince,
    String? docUpdates,

    /// 旧式窗口的续页游标（提案 70）；缺省 = 本轮第一页。
    String? docWindow,
    int? updatedThrough,
  }) {
    final Map<String, List<Map<String, Object?>>> entities =
        <String, List<Map<String, Object?>>>{};
    final Map<String, String> next = <String, String>{};
    bool hasMore = false;

    void bySeqNo(String table, String key, String since) {
      final int from = _parseSeqNoCursor(since, key);
      final List<Map<String, Object?>> rows = _select(
        'SELECT * FROM $table WHERE seq_no > ? ORDER BY seq_no LIMIT ?',
        <Object?>[from, limit],
      );
      entities[table] = rows;
      next[key] = rows.isEmpty ? '$from' : '${rows.last['seq_no']! as int}';
      if (rows.length == limit) hasMore = true;
    }

    /// `(column, id)` 复合游标分页。
    ///
    /// ⚠️ [column] **只接受本文件里的字面量**（`created_at` / `updated_at`），
    /// 绝不来自客户端 —— 它会被拼进 SQL。列名白名单（`SyncWhitelist`）
    /// 约束的是**客户端可写**的列，不覆盖这里的查询列，所以这层把关靠约定 + 这段注释。
    void byStampCursor(String table, String column, String key, String since) {
      final SyncCursor from = SyncCursor.parse(since);
      final List<Map<String, Object?>> rows = _select(
        'SELECT * FROM $table '
        'WHERE $column > ? OR ($column = ? AND id > ?) '
        'ORDER BY $column, id LIMIT ?',
        <Object?>[from.stamp, from.stamp, from.id, limit],
      );
      entities[table] = rows;
      next[key] = rows.isEmpty
          ? from.wire
          : SyncCursor(
              rows.last[column]! as int,
              rows.last['id']! as String,
            ).wire;
      if (rows.length == limit) hasMore = true;
    }

    bySeqNo(Schema.stockLedger, SyncCursorKeys.stock, stockSince);
    bySeqNo(Schema.moneyLedger, SyncCursorKeys.money, moneySince);
    bySeqNo(Schema.partyLedger, SyncCursorKeys.party, partySince);
    bySeqNo(Schema.settlements, SyncCursorKeys.settle, settleSince);

    // documents 与「它这一页的明细」用**同一个页边界**：明细直接从
    // 本页 documents 的结果派生（见 [_linesOf]），不重跑一遍谓词，
    // 从结构上排除「两次查询页边界不一致」。
    byStampCursor(Schema.documents, 'created_at', SyncCursorKeys.doc, docSince);
    entities[Schema.documentLines] = _linesOf(<String>[
      for (final Map<String, Object?> doc in entities[Schema.documents]!)
        doc['id']! as String,
    ]);

    // ---- 最近更新窗口（2026-10-07，`docs/reply.md` §1「甲方案」）----
    //
    // **为什么需要它**：`documents` 的游标列是 `created_at`（不可变），
    // 而主机事后会改 `status` / `paid_amount` / `updated_at`（签收 / 拒收 /
    // 收款核销）。已拉过的单因此**永远不会再被推给手机** —— 手机一直显示
    // 「未收 / 在途」的旧态（审查报告 #7 / Android 测试报告 ④）。
    //
    // 改游标为 `(updated_at, id)` 被**明确否决**（同步基石不动、旧数据漏刷新
    // `updated_at` 会漏单）。所以：主分页**一个字不变**，另按 `updated_at`
    // 拉一段「最近动过的单」，与主分页**并进同一个 `documents` 数组**
    // （客户端按 id 幂等 upsert，两条路径都对同一行说同一件事）。
    final List<Map<String, Object?>> pageDocs = entities[Schema.documents]!;
    bool windowTruncated = false;
    String? completedWindow;
    if (docUpdates != null) {
      // 固定一轮的主机时间上界。同毫秒以 ID 分页；游标和镜像在同一事务落盘。
      final through = updatedThrough ?? DateTime.now().millisecondsSinceEpoch;
      if (docUpdates.startsWith('done/')) {
        completedWindow = docUpdates.substring(5);
        int.parse(completedWindow);
      } else {
        int upper = through;
        SyncCursor after;
        if (docUpdates == 'start' || docUpdates.startsWith('complete/')) {
          int floor = docUpdatedSince ?? 0;
          if (docUpdates.startsWith('complete/')) {
            final previous =
                int.parse(docUpdates.substring(9)) -
                const Duration(days: 1).inMilliseconds;
            if (docUpdatedSince == null || previous < floor) floor = previous;
          }
          after = SyncCursor(floor, '');
        } else {
          final split = docUpdates.indexOf('/');
          if (split < 1) throw const FormatException('单据更新游标无效');
          upper = int.parse(docUpdates.substring(0, split));
          after = SyncCursor.parse(docUpdates.substring(split + 1));
        }
        final changes = _select(
          'SELECT * FROM documents WHERE (updated_at,id) > (?,?) AND updated_at <= ? '
          'ORDER BY updated_at,id LIMIT ?',
          [after.stamp, after.id, upper, limit + 1],
        );
        final batch = changes.take(limit);
        final included = {for (final row in pageDocs) row['id']};
        final fresh = [
          for (final row in batch)
            if (included.add(row['id'])) row,
        ];
        pageDocs.addAll(fresh);
        entities[Schema.documentLines]!.addAll(
          _linesOf([for (final row in fresh) row['id'] as String]),
        );
        if (changes.length > limit) {
          hasMore = true;
          final last = changes[limit - 1];
          next[SyncCursorKeys.docUpdates] =
              '$upper/${SyncCursor(last['updated_at'] as int, last['id'] as String).wire}';
        } else {
          completedWindow = '$upper';
        }
      }
    } else if (docUpdatedSince != null || (docWindow ?? '').isNotEmpty) {
      // ============================================================
      // 旧式更新窗口（`doc_updated_since`）—— 2026-12-06 加**续页**（提案 70）
      //
      // 修的是什么：旧实现在这里只取「最新 limit 条」，`doc_window_truncated`
      // 只说「没拿全」、不给出处 ⇒ 忙店队尾那条永远排在第 limit+1 位补不回来。
      //
      // 谁在用：**旧客户端 + 新主机**（新客户端第一页就带 `doc_updates`，
      // 走上面那条分支，根本到不了这里）。旧客户端会把它从 `next_cursors`
      // 读到的所有游标**原样回传**，循环只看 `has_more` —— 所以：
      //   · 窗口没读完 ⇒ 置 `has_more = true`（它自己会再拉一页）
      //   · 游标里带 `floor`（它第二页起不再发 `doc_updated_since`）
      //
      // 游标状态机（与 `doc_updates` 同形，用户 2026-12-06 reply.md §一）：
      //   缺省/`start`            → 新一轮：upper = 现在（固定），floor = doc_updated_since
      //   `<upper>/<floor>/<c>`   → 续页：向更旧的记录翻
      //   `complete/<upper>/<floor>`
      //       带 `doc_updated_since` ⇒ 新一轮（上一轮已读完，重新开窗）
      //       不带                  ⇒ **仍在本轮**（主分页还没拉完）⇒ 保持完成，不重扫
      // ============================================================
      final int windowLimit = limit; // 窗口预算独立，不再 `limit - pageDocs.length`
      int upper;
      int floor;
      SyncCursor? after;
      String? completedWindow;
      bool windowDone = false;

      final String wire = docWindow ?? '';
      if (wire.isEmpty || wire == 'start') {
        upper = updatedThrough ?? DateTime.now().millisecondsSinceEpoch;
        floor = docUpdatedSince ?? 0;
      } else if (wire.startsWith('complete/')) {
        final List<String> parts = wire.split('/');
        if (parts.length < 3) {
          throw const FormatException('单据更新窗口游标无效');
        }
        final int prevUpper = int.parse(parts[1]);
        final int prevFloor = int.parse(parts[2]);
        if (docUpdatedSince == null) {
          // 同一轮里的后续分页请求（主分页/主数据还没完）⇒ **不重开窗**
          // （用户 reply.md：否则窗口会被反复重扫，单次同步收敛不了）
          upper = prevUpper;
          floor = prevFloor;
          completedWindow = '$prevUpper/$prevFloor';
          windowDone = true;
        } else {
          // 新一轮：上界取「现在」，下界取 `min(上轮 upper − 1 天, 本轮 doc_updated_since)`
          // —— 复用 `doc_updates` 的重叠规则，**不永久沿用最初的 floor**
          // （离线很久后 floor 会一直停在很久以前，每轮重复扫长历史）
          upper = updatedThrough ?? DateTime.now().millisecondsSinceEpoch;
          final int overlap =
              prevUpper - const Duration(days: 1).inMilliseconds;
          floor = docUpdatedSince < overlap ? docUpdatedSince : overlap;
          if (prevFloor < floor) floor = prevFloor; // 保底：不比上一轮更晚
        }
      } else {
        final List<String> parts = wire.split('/');
        if (parts.length < 3) {
          throw const FormatException('单据更新窗口游标无效');
        }
        upper = int.parse(parts[0]);
        floor = int.parse(parts[1]);
        after = SyncCursor.parse(parts.sublist(2).join('/'));
      }

      if (!windowDone) {
        // 首轮/续页都向**更旧**翻（DESC）。多取一条判断「还有没有更旧的」。
        final List<Map<String, Object?>> rows = after == null
            ? _select(
                'SELECT * FROM ${Schema.documents} '
                'WHERE updated_at > ? AND updated_at <= ? '
                'ORDER BY updated_at DESC, id DESC LIMIT ?',
                <Object?>[floor, upper, windowLimit + 1],
              )
            : _select(
                'SELECT * FROM ${Schema.documents} '
                'WHERE updated_at > ? AND updated_at <= ? '
                'AND (updated_at < ? OR (updated_at = ? AND id < ?)) '
                'ORDER BY updated_at DESC, id DESC LIMIT ?',
                <Object?>[
                  floor,
                  upper,
                  after.stamp,
                  after.stamp,
                  after.id,
                  windowLimit + 1,
                ],
              );
        final bool more = rows.length > windowLimit;
        final List<Map<String, Object?>> page = more
            ? rows.sublist(0, windowLimit)
            : rows;

        // 与主分页按 id 去重（主分页优先，窗口行补在后面）
        final Set<String> mainIds = <String>{
          for (final Map<String, Object?> doc in pageDocs) doc['id']! as String,
        };
        final List<Map<String, Object?>> added = <Map<String, Object?>>[
          for (final Map<String, Object?> row in page)
            if (!mainIds.contains(row['id']! as String)) row,
        ];
        if (added.isNotEmpty) {
          pageDocs.addAll(added);
          // 窗口并进来的主单**必须补明细**（否则点开是空单）
          entities[Schema.documentLines] = <Map<String, Object?>>[
            ...entities[Schema.documentLines]!,
            ..._linesOf(<String>[
              for (final Map<String, Object?> row in added)
                row['id']! as String,
            ]),
          ];
        }

        if (more) {
          final Map<String, Object?> last = page.last;
          final SyncCursor cursor = SyncCursor(
            last['updated_at'] as int,
            last['id'] as String,
          );
          windowTruncated = true; // 客户端据此「不许清队列」
          hasMore = true; // 旧客户端据此**继续拉**（这是续页的动力）
          next[SyncCursorKeys.docWindow] = '$upper/$floor/${cursor.wire}';
        } else {
          completedWindow = '$upper/$floor';
        }
      }
      if (completedWindow != null) {
        next[SyncCursorKeys.docWindow] = 'complete/$completedWindow';
      }
    }
    // 主数据（R-13 方案 A）：软删行**照常返回**（客户端据此在本地标记删除），
    // 列**全给** —— 客户端要 `sync_version` 做下次更新的 `base_version`、
    // 要 `updated_at` 做游标。这里不筛选 `is_active`，是刻意的。
    byStampCursor(
      Schema.products,
      'updated_at',
      SyncCursorKeys.products,
      productsSince,
    );
    byStampCursor(
      Schema.parties,
      'updated_at',
      SyncCursorKeys.parties,
      partiesSince,
    );
    byStampCursor(
      Schema.accounts,
      'updated_at',
      SyncCursorKeys.accounts,
      accountsSince,
    );

    if (completedWindow != null) {
      next[SyncCursorKeys.docUpdates] =
          '${hasMore ? "done" : "complete"}/$completedWindow';
    }
    return SyncPullResult(
      entities: entities,
      nextCursors: next,
      hasMore: hasMore,
      docWindowTruncated: windowTruncated,
    );
  }

  /// 取「本页 `documents` 的全部明细」。谓词与主单页边界**完全一致**。
  /// 本页主单的明细。
  ///
  /// ⚠️ [documentIds] 直接来自**本页 `documents` 的实际结果**，
  /// 而不是把 `documents` 的谓词**再写一遍** —— 两次查询的页边界一旦
  /// 写法不同就会错位。曾经就是这样：明细查询漏了 `LIMIT`，
  /// 于是每一页都带上**后面所有主单**的明细（第 1 页就返回全量明细，
  /// 客户端还会先收到「主单还没到」的孤儿明细行）。
  ///
  /// 分批绑定参数：`IN (?, ?, …)` 的占位符数量受
  /// `SQLITE_MAX_VARIABLE_NUMBER` 约束（旧版 999），
  /// 而 `limit` 是客户端可控的，所以不假设它一定很小。
  List<Map<String, Object?>> _linesOf(List<String> documentIds) {
    const int batch = 500;
    final List<Map<String, Object?>> rows = <Map<String, Object?>>[];
    for (int start = 0; start < documentIds.length; start += batch) {
      final int end = start + batch > documentIds.length
          ? documentIds.length
          : start + batch;
      final List<String> chunk = documentIds.sublist(start, end);
      rows.addAll(
        _select(
          'SELECT * FROM ${Schema.documentLines} '
          'WHERE document_id IN '
          '(${List<String>.filled(chunk.length, '?').join(', ')}) '
          'ORDER BY document_id, id',
          chunk,
        ),
      );
    }
    return rows;
  }

  // ------------------------------------------------------------ 内部

  /// 规则结果 → 回执。
  ///
  /// ⚠️ 这里是 **#21 / #22 的汇合点**：`RuleEngine` 的 `RuleOutcome.reason`
  /// 与 `RuleOutcome.code` 一起透传成 `SyncResponse.reason` / `reason_code`
  ///（`docs/sync_protocol.md` §8.5）—— **两边的码是同一份枚举**（[RejectCode]），
  /// 所以不需要任何映射表。
  SyncResponse _mapOutcome(String entityId, RuleOutcome outcome) {
    switch (outcome.status) {
      case RuleStatus.applied:
        return SyncResponse(entityId: entityId, status: SyncStatus.applied);
      case RuleStatus.alreadyExists:
        return SyncResponse(
          entityId: entityId,
          status: SyncStatus.alreadyExists,
        );
      case RuleStatus.rejected:
        return SyncResponse.rejected(
          entityId,
          outcome.reason ?? ruleInternalErrorReason,
          // 兜底只防「有人用裸构造器造了个带 reason 的 rejected」——
          // 正常路径（`RuleOutcome.rejected`）**强制**给了码。
          code: outcome.code ?? RejectCode.ruleInternalError,
        );
    }
  }

  /// `payload.lines` → `DocumentLine` 列表。
  ///
  /// `document_id` 缺省时补成 [documentId] —— 它由 payload 结构唯一确定，
  /// 且 `RuleEngine` 还会再校验一次它是否等于主单 id，所以补默认值不会掩盖错误。
  List<DocumentLine> _linesFrom(Object? raw, {required String documentId}) {
    if (raw == null) return const <DocumentLine>[];
    if (raw is! List) throw const FormatException('payload.lines 必须是数组');
    return <DocumentLine>[
      for (final Object? item in raw)
        DocumentLine.fromRow(_lineRow(item, documentId)),
    ];
  }

  Map<String, Object?> _lineRow(Object? item, String documentId) {
    if (item is! Map) {
      throw const FormatException('payload.lines 的元素必须是对象');
    }
    final Map<String, Object?> row = Map<String, Object?>.from(item);
    final List<String> badColumns = SyncWhitelist.offendingColumns(
      Schema.documentLines,
      row.keys,
    );
    if (badColumns.isNotEmpty) {
      throw FormatException('document_lines 含不可写列：${badColumns.join(', ')}');
    }
    row['document_id'] ??= documentId;
    return SyncValueCheck.normalize(row);
  }

  List<T> _jsonList<T>(
    Object? raw,
    String field,
    T Function(Map<String, Object?>) fromJson,
  ) {
    if (raw == null) return <T>[];
    if (raw is! List) {
      throw FormatException('payload.$field 必须是数组');
    }
    return <T>[
      for (final Object? item in raw)
        if (item is Map)
          fromJson(SyncValueCheck.normalize(Map<String, Object?>.from(item)))
        else
          throw FormatException('payload.$field 的元素必须是对象'),
    ];
  }

  int _parseSeqNoCursor(String raw, String key) {
    final int? value = int.tryParse(raw);
    if (value == null) {
      throw FormatException('游标 $key 必须是整数，实际 "$raw"');
    }
    return value;
  }

  List<Map<String, Object?>> _select(String sql, List<Object?> args) =>
      <Map<String, Object?>>[
        for (final Row row in _raw.select(sql, args))
          Map<String, Object?>.from(row),
      ];

  /// ⚠️ [id] 是绑定参数，但 [table] 会拼进 SQL —— 调用点必须先过白名单。
  bool _exists(String table, String id) => _raw.select(
    'SELECT 1 FROM $table WHERE id = ? LIMIT 1',
    <Object?>[id],
  ).isNotEmpty;

  /// ⚠️ 同 [_exists]：`table` 必须已过白名单。
  Row? _findRow(String table, String id) {
    final ResultSet rows = _raw.select(
      'SELECT * FROM $table WHERE id = ?',
      <Object?>[id],
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// ⚠️ `table` 与 `row.keys` 必须已过白名单。
  void _insertRow(String table, Map<String, Object?> row) {
    final List<String> columns = row.keys.toList(growable: false);
    _raw.execute(
      'INSERT INTO $table (${columns.join(', ')}) '
      'VALUES (${List<String>.filled(columns.length, '?').join(', ')})',
      <Object?>[for (final String column in columns) row[column]],
    );
  }

  /// ⚠️ 同 [_insertRow]。
  void _updateRow(String table, String id, Map<String, Object?> values) {
    if (values.isEmpty) return;
    final List<String> columns = values.keys.toList(growable: false);
    _raw.execute(
      'UPDATE $table SET '
      '${columns.map((String column) => '$column = ?').join(', ')} '
      'WHERE id = ?',
      <Object?>[for (final String column in columns) values[column], id],
    );
  }
}

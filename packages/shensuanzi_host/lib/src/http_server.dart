import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'auth.dart';
import 'pair_requests.dart';
import 'sync_server.dart';

/// 端口范围（`docs/sync_protocol.md` §9.1：**从 17890 起探测到 17900**）。
class PortRange {
  const PortRange({this.start = 17890, this.end = 17900})
    : assert(start <= end, '端口范围起点不得大于终点');

  static const PortRange defaults = PortRange();

  final int start;
  final int end;

  List<int> get ports => <int>[for (int p = start; p <= end; p++) p];
}

/// 主机 HTTP 服务（`docs/sync_protocol.md` §八 / §九）。
///
/// ## 职责
///
/// 只做**传输**：路由、Bearer 鉴权、JSON ↔ DTO。所有协议语义都在
/// [SyncServer]，所有业务规则都在 `shensuanzi_core` 的 `RuleEngine`。
///
/// ## 路由
///
/// | 方法 | 路径 | 鉴权 | 说明 |
/// |---|---|---|---|
/// | GET | `/api/health` | **否** | 连通性探测（配对前就要能探到） |
/// | POST | `/api/pair/request` | **否**（限次） | 6 位短码 → 建一条待确认请求 |
/// | GET | `/api/pair/status` | **否** | 手机轮询确认结果（批准后才下发配对码） |
/// | POST | `/api/sync/push` | 是 | 推送队列条目 |
/// | GET | `/api/sync/pull` | 是 | 增量拉取 |
///
/// `health` 不鉴权是刻意的：客户端在**扫码之前**就要能判断
/// 「这个 IP:端口是不是主机」。它只返回 `ok` / 服务器时间 / schema 版本，
/// 不含任何业务数据。
///
/// 两条 `pair` 路由同样免鉴权 —— **手机此时还没有令牌**，这正是它们存在的意义。
/// 安全靠三层（提案 58 · A4 用户裁定的六条约束，实现见 [PairRequests]）：
/// 6 位密码学随机码 5 分钟一次性、限次防爆破、**必须由电脑前的人点允许**。
class HostHttpServer {
  HostHttpServer._(this._server, this.sync, this.identity, this.pairRequests);

  static const String apiVersion = '1';

  final HttpServer _server;

  /// 供测试直接调用（HTTP 层只是搬运）
  final SyncServer sync;

  final HostIdentity identity;

  /// 6 位短码的状态机。
  ///
  /// **公开**是为了让宿主（设置页）能显示码、批准设备，也让测试不必绕 HTTP
  /// 就能把「限次 / 串号」这类分支钉住。没注入时 [start] 会自己建一个。
  final PairRequests pairRequests;

  int get port => _server.port;

  InternetAddress get address => _server.address;

  /// 绑定成功后实际生效的基址，如 `http://192.168.1.5:17890`
  String get baseUrl => 'http://${_server.address.address}:${_server.port}';

  /// 在 [ports] 范围内找到第一个可用端口并开始监听。
  ///
  /// **逐个真正 `serve`，不做「先探测再绑」**：先探测再绑存在竞态，
  /// 而这里只可能失败一次，代价可以忽略。
  ///
  /// [onAuthenticated] 每有一次**通过鉴权**的请求就回调一次 —— 给
  /// `HostServiceController` 统计「有没有手机在连」用。**只在鉴权通过后调**：
  /// 拿它当「有活动」的判据，就不能把被人乱扫端口也算进来。
  static Future<HostHttpServer> start({
    required Db db,
    required HostIdentity identity,
    PortRange ports = PortRange.defaults,

    /// **优先试这个端口**（换地址重绑时传旧端口）。
    ///
    /// 为什么要有它：下面的循环是**升序**取第一个能绑的端口。若不指定偏好，
    /// 「range 里更靠前的那个端口刚空出来」时，重绑会悄悄换端口 ——
    /// 而手机上用户可能**手填过** `ip:port`，换端口就得让他重填。
    /// 见 `HostServiceController.selectAddress` 的第 6 条不变量。
    ///
    /// 超出 `ports` 范围时忽略（配置只有 `PortRange` 一个出处）。
    int? preferredPort,
    InternetAddress? address,
    int Function()? clock,
    void Function()? onAuthenticated,
    void Function(int appliedCount)? onDataApplied,
    void Function(String label, Object error, StackTrace stack)?
    onInternalError,
    PairRequests? pairRequests,
    String? Function()? pairingUri,
  }) async {
    final int Function() now =
        clock ?? () => DateTime.now().millisecondsSinceEpoch;
    final _HostRoutes routes = _HostRoutes(
      // `onInternalError` = 主机侧「原始异常只进日志」的出口（§CS·五 ③）
      sync: SyncServer(
        db,
        onInternalError: onInternalError,
        // #40⑤：**真的落库了**才通知界面刷新（纯 pull 不触发）
        onApplied: onDataApplied,
      ),
      identity: identity,
      clock: now,
      onAuthenticated: onAuthenticated,
      // HTTP 层自己的 400 / 500 也走同一出口（§CV·十五：响应体不许有动态异常内容）
      onInternalError: onInternalError,
      pairRequests: pairRequests ?? PairRequests(clock: now),
      // 批准之后要下发的配对码：**由调用方现取**（端口要等绑完才知道，
      // 而且用户可能换过网卡地址 —— 现取才能与二维码里那张逐字相同）
      pairingUri: pairingUri,
    );
    // 2026-11-16（提案 62 第一刀）：**调用方正常会传真地址**（探测到的局域网网卡）；
    // `null` 只剩「探不到地址」这一条路径（控制器据此置 `bindFallback`）。
    final InternetAddress bind = address ?? InternetAddress.anyIPv4;

    // 端口顺序：**先试偏好的那个**，再按 range 升序补齐（不重复）。
    final List<int> candidates = <int>[
      if (preferredPort != null &&
          preferredPort >= ports.start &&
          preferredPort <= ports.end)
        preferredPort,
      for (final int p in ports.ports)
        if (p != preferredPort) p,
    ];

    SocketException? lastError;
    for (final int port in candidates) {
      try {
        final HttpServer server = await shelf_io.serve(
          routes.handler,
          bind,
          port,
        );
        // ⚠️ 时钟**只交给 _HostRoutes**：它才是真正取时间的地方
        // （`health` 的 `server_time`、`occurred_at` 回填）。
        // 这里曾经也存了一份 `_clock` 字段，但从未读过 —— 死状态，已删。
        return HostHttpServer._(
          server,
          routes.sync,
          identity,
          routes.pairRequests,
        );
      } on SocketException catch (error) {
        lastError = error;
      }
    }
    throw StateError('端口 ${ports.start}~${ports.end} 全部不可用。最后一个错误：$lastError');
  }

  Future<void> close({bool force = false}) => _server.close(force: force);
}

/// 路由与中间件。抽成独立类是为了让 [HostHttpServer.start] 能把
/// 实例交给返回的服务器 —— handler 需要先于 `serve` 构建。
class _HostRoutes {
  _HostRoutes({
    required this.sync,
    required this.identity,
    required this.clock,
    required this.pairRequests,
    this.pairingUri,
    this.onAuthenticated,
    this.onInternalError,
  });

  final SyncServer sync;
  final HostIdentity identity;
  final int Function() clock;

  /// 6 位短码状态机（与宿主共用同一个实例 —— 设置页点「允许」改的就是它）
  final PairRequests pairRequests;

  /// 批准后下发的那段配对码；`null` = 主机此刻拿不出明文令牌
  ///（重启后只有哈希），此时手机端会说「请在电脑上重新生成配对码」。
  final String? Function()? pairingUri;

  /// 鉴权通过一次调一次（`null` = 不关心）
  final void Function()? onAuthenticated;

  /// 「原始异常只进日志」的出口（`null` = 不关心）。
  ///
  /// ⚠️ HTTP 层的 400 / 500 **响应体只放固定文案**，动态的异常细节 ——
  /// 包括「哪条 SQL / 哪个字段 / 游标是什么」—— 一律走这里（§CV·十五）。
  final void Function(String label, Object error, StackTrace stack)?
  onInternalError;

  /// **请求格式有误**的固定响应体（客户端 bug，用户修不了）—— 只讲「怎么办」。
  static const String _badRequestReason = '请求格式有误，请重试。';

  /// **服务端内部错误**的固定响应体 —— 同上。
  static const String _internalErrorReason = '服务器内部错误，请重试。';

  /// 记日志 + 回固定的 400 文案（**不回显 `error.message`**）
  Response _badRequest(String label, Object error, StackTrace stack) {
    onInternalError?.call(label, error, stack);
    return _error(400, _badRequestReason);
  }

  /// 记日志 + 回固定的 500 文案（**不回显 `error.toString()`**）
  Response _internalError(String label, Object error, StackTrace stack) {
    onInternalError?.call(label, error, stack);
    return _error(500, _internalErrorReason);
  }

  Handler get handler {
    final Router router = Router()
      ..get('/api/health', _health)
      // 6 位短码配对（提案 58 · A4 乙）—— 手机此时还没有令牌，所以免鉴权
      ..post('/api/pair/request', _pairRequest)
      ..get('/api/pair/status', _pairStatus)
      ..post('/api/sync/push', _withAuth(_push))
      ..get('/api/sync/pull', _withAuth(_pull));

    return const Pipeline()
        // 未捕获异常 → 500 JSON，而不是把 stack trace 泄给客户端
        .addMiddleware(_catchErrors())
        .addHandler(router.call);
  }

  // ------------------------------------------------------------ 路由

  Response _health(Request request) => _json(<String, Object?>{
    'ok': true,
    'api_version': HostHttpServer.apiVersion,
    'server_time': clock(),
    'schema_version': Schema.version,
  });

  // ---------------------------------------------------- 6 位短码配对（A4）

  /// `POST /api/pair/request` —— 手机带着 6 位码来建一条**待确认**请求。
  ///
  /// 请求体：`{"code":"482913","device_name":"安卓手机（Android 14）"}`
  /// 成功：`{"request_id":"…","status":"awaiting","expires_in":300}`
  ///
  /// ⚠️ 拿到 `request_id` **不等于配对成功** —— 令牌要等电脑前的人点「允许」，
  /// 手机再去 [statusOf] 那条路由取（约束 4）。
  Future<Response> _pairRequest(Request request) async {
    final Map<String, Object?> body;
    try {
      final String raw = await request.readAsString();
      body = Map<String, Object?>.from(
        jsonDecode(raw) as Map<Object?, Object?>,
      );
    } catch (error, stack) {
      // ⚠️ **原文不进日志**（约束 5）：`jsonDecode` 抛的 `FormatException`
      // 会在 message 里带一小段源文本，而这段请求体里就有短码。只记类型。
      onInternalError?.call(
        '配对请求体解析失败（内容不入日志：可能含短码）',
        error.runtimeType,
        stack,
      );
      return _error(400, _badRequestReason);
    }

    final Object? code = body['code'];
    final Object? device = body['device_name'];
    final PairRequestResult result = pairRequests.request(
      code: code is String ? code : '',
      deviceName: device is String ? device : '',
      // 来源地址由**服务端**从 socket 取，不信请求体（约束 4 的「请求来源」）
      ip: _remoteAddress(request),
      now: clock(),
    );

    final PairPending? pending = result.request;
    if (pending != null) {
      return _json(<String, Object?>{
        'request_id': pending.id,
        'status': pending.status.name,
        'expires_in': PairRequests.requestTtl.inSeconds,
      });
    }
    return _pairRejected(result.rejection!, result.remaining);
  }

  /// `GET /api/pair/status?request_id=…` —— 手机轮询确认结果。
  ///
  /// 批准后才带 `pairing_code`（与二维码里那段**逐字相同**，含 host_id / 令牌）。
  Response _pairStatus(Request request) {
    final String id = request.url.queryParameters['request_id'] ?? '';
    final PairRequestStatus? status = pairRequests.statusOf(id, now: clock());
    if (status == null) {
      return _error(404, '这次配对已经失效了 —— 请在手机上重新点一次「连接」。');
    }
    return _json(<String, Object?>{
      'status': status.name,
      if (status == PairRequestStatus.approved)
        'pairing_code': pairingUri?.call(),
    });
  }

  /// 拒绝时的**固定文案 + 状态码**（每一句都说清「下一步做什么」）。
  ///
  /// ⚠️ 这些字符串会被手机端**原样展示**给用户（领域层给话、UI 不造句），
  /// 所以不许出现 `bad_code` 这类内部代号，也不许带任何动态内容。
  Response _pairRejected(PairRejection rejection, int remaining) {
    switch (rejection) {
      case PairRejection.badCode:
        return _json(<String, Object?>{
          'error': '配对码不对，请在电脑上再看一眼那 6 位数字。',
          'remaining': remaining,
        }, status: 400);
      case PairRejection.codeExhausted:
        return _error(409, '这个配对码试错的次数太多了，已经作废 —— 请在电脑上点「换一个新码」。');
      case PairRejection.codeExpired:
        return _error(400, '这个配对码过期了（只有 5 分钟）—— 请在电脑上点「换一个新码」。');
      case PairRejection.codeConsumed:
        return _error(409, '这个码已经被用掉了 —— 请在电脑上点「换一个新码」。');
      case PairRejection.noCode:
        return _error(
          409,
          '电脑上还没显示配对码 —— 请在电脑上打开「设置 → 多设备同步」，'
          '点「用 6 位配对码连接」。',
        );
      case PairRejection.rateLimited:
        return _error(429, '试的次数太多了，请等一分钟再试。');
      case PairRejection.tooManyPending:
        return _error(409, '电脑上还有几台手机等着确认 —— 请先在电脑上处理完。');
    }
  }

  /// 请求的**真实来源地址**（`shelf_io` 在 context 里塞的 `HttpConnectionInfo`）。
  ///
  /// 拿不到就写「未知地址」—— 宁可少显示一项，也不拿客户端自报的值冒充。
  static String _remoteAddress(Request request) {
    final Object? info = request.context['shelf.io.connection_info'];
    if (info is HttpConnectionInfo) return info.remoteAddress.address;
    return '未知地址';
  }

  Future<Response> _push(Request request) async {
    final String body = await request.readAsString();
    final SyncPushRequest payload;
    try {
      payload = SyncPushRequest.fromJson(
        Map<String, Object?>.from(jsonDecode(body) as Map<Object?, Object?>),
      );
    } catch (error, stack) {
      // ⚠️ 响应体**只放固定文案**：`error.message` 是英文 Dart 消息、
      // `'$error'` 可能带 SQL / 路径 —— 都走日志（§CV·十五）
      return _badRequest('push 请求体解析失败', error, stack);
    }

    // 逐条独立处理（SyncServer.push 保证一条失败不拖累其它条目）
    final List<SyncResponse> results = sync.push(
      payload.operations,
      now: clock(),
    );
    return _json(SyncPushResponse(results: results).toJson());
  }

  Response _pull(Request request) {
    final Map<String, String> q = request.url.queryParameters;
    try {
      // P2 #6（业务审查 §3.7）：`limit` 必须校验 —— `limit = 0` 时每个分页
      // 实体都「取满」（`rows.length == 0 == limit`）⇒ `has_more` 恒 true ⇒
      // 客户端死循环；超大 limit 一次拉全库。越界按参数不合法拒绝（400）。
      final int limit =
          int.tryParse(q['limit'] ?? '') ?? SyncServer.defaultPullLimit;
      if (limit < 1 || limit > SyncServer.maxPullLimit) {
        throw FormatException(
          'limit 越界：$limit（允许 1..${SyncServer.maxPullLimit}）',
        );
      }
      return _json(
        sync
            .pull(
              stockSince: q[SyncCursorKeys.stock] ?? '0',
              moneySince: q[SyncCursorKeys.money] ?? '0',
              partySince: q[SyncCursorKeys.party] ?? '0',
              settleSince: q[SyncCursorKeys.settle] ?? '0',
              docSince: q[SyncCursorKeys.doc] ?? '',
              productsSince: q[SyncCursorKeys.products] ?? '',
              partiesSince: q[SyncCursorKeys.parties] ?? '',
              accountsSince: q[SyncCursorKeys.accounts] ?? '',
              limit: limit,
              // 最近更新窗口（2026-10-07，`docs/reply.md` §1 甲方案）：
              // 客户端传「现在 − 窗口天数」，拿了之后按 updated_at 再取一遍
              // 动过的主单（签收 / 拒收 / 收款的状态变化）。缺省不传 = 旧行为。
              docUpdatedSince: int.tryParse(q['doc_updated_since'] ?? ''),
              docUpdates: q[SyncCursorKeys.docUpdates],
              // 旧式窗口续页游标（提案 70）：旧客户端把它当普通游标原样回传
              docWindow: q[SyncCursorKeys.docWindow],
              updatedThrough: clock(),
            )
            .toJson(),
      );
    } on FormatException catch (error, stack) {
      // 「游标不合法」这类也走这里 —— 细节（哪个游标、什么值）进日志，
      // 响应体只给固定文案（§CV·十五）
      return _badRequest('pull 参数不合法', error, stack);
    }
  }

  // ------------------------------------------------------------ 中间件

  /// Bearer 鉴权（§9.1：`Authorization: Bearer <token>`）
  Handler _withAuth(Handler inner) => (Request request) {
    final String? token = _bearerToken(request.headers['authorization']);
    if (!identity.authorizes(token)) {
      return _error(401, '令牌无效或缺失');
    }
    onAuthenticated?.call();
    return inner(request);
  };

  Middleware _catchErrors() =>
      (Handler inner) => (Request request) async {
        try {
          return await inner(request);
        } catch (error, stack) {
          // ⚠️ 响应体**只放固定文案**：`'$error'` 可能带 SQL / 路径 / 堆栈（§CV·十五）
          return _internalError('未捕获异常', error, stack);
        }
      };

  static String? _bearerToken(String? header) {
    if (header == null) return null;
    const String prefix = 'Bearer ';
    if (!header.startsWith(prefix)) return null;
    final String token = header.substring(prefix.length).trim();
    return token.isEmpty ? null : token;
  }

  static Response _json(Map<String, Object?> body, {int status = 200}) =>
      Response(
        status,
        body: jsonEncode(body),
        headers: const <String, String>{
          'content-type': 'application/json; charset=utf-8',
        },
      );

  static Response _error(int status, String message) =>
      _json(<String, Object?>{'error': message}, status: status);
}

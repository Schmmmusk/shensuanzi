// 客户端同步引擎（`docs/sync_protocol.md` + R-14 裁定）。
//
// 覆盖：游标原样保存（B8）、pull 的事务原子性、push 的状态流转与退避、
// 未同步影响（delta）—— 全部**不依赖真实网络**（假的 Transport）。
//
// ⚠️ 纯 Dart 测试：先 `dart pub get`；需要可用的 SQLite 原生库，见 `lib/sqlite_local.dart`。
import 'dart:convert';

import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

/// 可编程的假传输层：记录请求，按脚本返回响应。
class FakeTransport implements Transport {
  final List<TransportRequest> requests = <TransportRequest>[];
  final List<Object> _script = <Object>[];

  /// 入队一个 JSON 响应（200）
  void replyJson(Map<String, Object?> body) =>
      _script.add(TransportResponse(statusCode: 200, body: jsonEncode(body)));

  void replyRaw(int statusCode, String body) =>
      _script.add(TransportResponse(statusCode: statusCode, body: body));

  /// 入队一个「传输层异常」（模拟断网）
  void replyThrow(Object error) => _script.add(error);

  TransportRequest get last => requests.last;

  @override
  Future<TransportResponse> send(TransportRequest request) async {
    requests.add(request);
    if (_script.isEmpty) {
      throw StateError('FakeTransport 脚本已用尽（第 ${requests.length} 次请求）');
    }
    final Object next = _script.removeAt(0);
    if (next is TransportResponse) return next;
    throw next;
  }
}

/// 一条 §8.2 形状的拉取响应（只给需要的实体）
Map<String, Object?> pullBody({
  List<Map<String, Object?>> documents = const <Map<String, Object?>>[],
  List<Map<String, Object?>> lines = const <Map<String, Object?>>[],
  List<Map<String, Object?>> stock = const <Map<String, Object?>>[],
  List<Map<String, Object?>> products = const <Map<String, Object?>>[],
  Map<String, String> cursors = const <String, String>{},
  bool hasMore = false,
  bool docWindowTruncated = false,
}) => <String, Object?>{
  'documents': documents,
  'document_lines': lines,
  'stock_ledger': stock,
  'money_ledger': <Object?>[],
  'party_ledger': <Object?>[],
  'settlements': <Object?>[],
  'products': products,
  'parties': <Object?>[],
  'accounts': <Object?>[],
  'next_cursors': cursors,
  // 旧主机不带这个字段（客户端按 false 处理）；新主机一定带
  'has_more': hasMore,
  'doc_window_truncated': docWindowTruncated,
};

Map<String, Object?> docRow(
  String id, {
  int createdAt = 1700000000000,
  String docNo = 'CG20260926-001',
}) => <String, Object?>{
  'id': id,
  'doc_no': docNo,
  'doc_type': 'purchase',
  'status': 'confirmed',
  'party_id': null,
  'account_id': null,
  'total_amount': 1000,
  'paid_amount': 0,
  'ref_doc_id': null,
  'occurred_at': createdAt,
  'time_estimated': 0,
  'created_at': createdAt,
  'updated_at': createdAt,
  'remark': null,
};

Map<String, Object?> lineRow(String id, String documentId, String product) =>
    <String, Object?>{
      'id': id,
      'document_id': documentId,
      'product_id': product,
      'quantity': 10,
      'unit_price': 100,
      'amount': 1000,
      'remark': null,
    };

Map<String, Object?> stockRow(
  String id,
  String product,
  String document, {
  int seqNo = 1,
}) => <String, Object?>{
  'id': id,
  'product_id': product,
  'document_id': document,
  'quantity': 10,
  'unit_cost': 100,
  'total_cost': 1000,
  'seq_no': seqNo,
  'occurred_at': 1700000000000,
  'time_estimated': 0,
  'created_at': 1700000000000,
};

Map<String, Object?> productRow(String id, {int updatedAt = 1700000000000}) =>
    <String, Object?>{
      'id': id,
      'code': 'P001',
      'name': '商品',
      'barcode': null,
      'unit': '件',
      'cost_price': 100,
      'sell_price': 200,
      'safety_stock': 0,
      'category': null,
      'is_active': 1,
      'remark': null,
      'created_at': updatedAt,
      'updated_at': updatedAt,
      'sync_version': 0,
    };

void main() {
  setUpAll(useLocalSqlite);

  late Db db;
  late FakeTransport transport;
  late SyncClient client;

  setUp(() {
    resetClock();
    // 客户端镜像是**副本**：完整性由主机保证，本地 FK 关闭（见 SyncClient 构造函数）
    db = newMemoryDb(foreignKeys: false);
    transport = FakeTransport();
    client = SyncClient(
      db: db,
      transport: transport,
      baseUri: Uri.parse('http://127.0.0.1:17890'),
      token: 'tok-abc',
      clock: now,
    );
  });

  tearDown(() => db.close());

  test('镜像开着外键 → 构造时明确拒绝（否则 pull 会变成毒丸）', () {
    final Db strict = newMemoryDb();

    expect(
      () => SyncClient(
        db: strict,
        transport: FakeTransport(),
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 't',
      ),
      throwsA(
        isA<StateError>().having(
          (StateError e) => e.message,
          'message',
          contains('foreignKeys: false'),
        ),
      ),
    );
    strict.close();
  });

  // ============================================================ 游标表
  group('SyncCursorDao', () {
    test('空表 → 空 map（= 从头拉，不需要「已初始化」标志）', () {
      expect(client.cursors.getAll(), isEmpty);
    });

    test('upsertAll 写入并可覆盖，值原样保存', () {
      client.cursors.upsertAll(<String, String>{
        SyncCursorKeys.stock: '200',
        SyncCursorKeys.doc: '1700000000000|0192abc',
      }, now: now());

      expect(client.cursors.getAll(), <String, String>{
        SyncCursorKeys.stock: '200',
        SyncCursorKeys.doc: '1700000000000|0192abc',
      });

      client.cursors.upsertAll(<String, String>{
        SyncCursorKeys.stock: '500',
      }, now: now());

      expect(client.cursors.getAll()[SyncCursorKeys.stock], '500');
      expect(client.cursors.getAll().length, 2, reason: '覆盖不是新增');
    });

    test('游标是**不透明**的：换成主机不认识的编码也照样存与回传', () {
      const String opaque = 'eyJzZXEiOjEyMywiayI6ImFiYyJ9';
      client.cursors.upsertAll(<String, String>{
        SyncCursorKeys.stock: opaque,
      }, now: now());

      expect(client.cursors.getAll()[SyncCursorKeys.stock], opaque);
    });

    test('clear 清空', () {
      client.cursors.upsertAll(<String, String>{
        SyncCursorKeys.stock: '1',
      }, now: now());
      client.cursors.clear();
      expect(client.cursors.getAll(), isEmpty);
    });
  });

  // ============================================================ 队列
  group('SyncQueueDao', () {
    SyncOperation purchaseOp(String id) => SyncOperation(
      entity: Schema.documents,
      entityId: id,
      operation: SyncOpType.createDocument,
      payload: <String, Object?>{
        'document': <String, Object?>{'id': id, 'doc_type': 'purchase'},
        'lines': <Object?>[
          <String, Object?>{
            'product_id': productId,
            'quantity': 10,
            'unit_price': 100,
            'amount': 1000,
          },
        ],
      },
    );

    test('入队 → pending、立即可送', () {
      client.queue.enqueue(SyncQueueEntry.create(purchaseOp('d1'), now: now()));

      final List<SyncQueueEntry> due = client.queue.due(now());
      expect(due, hasLength(1));
      expect(due.single.status, SyncQueueStatus.pending);
      expect(due.single.retryCount, 0);
      expect(due.single.toOperation().entityId, 'd1');
      expect(due.single.toOperation().payload['lines'], isA<List<Object?>>());
    });

    test('markSent 后不再是「到期」条目（但仍在表里）', () {
      final SyncQueueEntry entry = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d1'), now: now()),
      );

      client.queue.markSent(entry.id);

      expect(client.queue.due(now()), isEmpty);
      expect(client.queue.withStatus(SyncQueueStatus.sent), hasLength(1));
    });

    test('markFailed：dead=false → 仍 pending 但退避；dead=true → 死信', () {
      final SyncQueueEntry entry = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d1'), now: now()),
      );

      client.queue.markFailed(
        entry.id,
        error: '规则拒绝',
        retryCount: 1,
        nextRetryAt: 5000,
        dead: false,
      );
      SyncQueueEntry? current = client.queue.findById(entry.id);
      expect(current!.status, SyncQueueStatus.pending);
      expect(current.retryCount, 1);
      expect(current.lastError, '规则拒绝');
      expect(current.isDue(4999), isFalse);
      expect(current.isDue(5000), isTrue);

      client.queue.markFailed(
        entry.id,
        error: '重试超限',
        retryCount: 11,
        nextRetryAt: 0,
        dead: true,
      );
      current = client.queue.findById(entry.id);
      expect(current!.status, SyncQueueStatus.failed);
    });

    test('clearConfirmed：只清 sent 且 id 命中的条目', () {
      final SyncQueueEntry a = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d-a'), now: now()),
      );
      final SyncQueueEntry b = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d-b'), now: now()),
      );
      final SyncQueueEntry c = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d-c'), now: now()),
      );
      client.queue.markSent(a.id);
      client.queue.markSent(b.id);
      client.queue.markSent(c.id);

      // 只确认了 d-a
      final int removed = client.queue.clearConfirmed(<String>{'d-a'});

      expect(removed, 1);
      expect(client.queue.findById(a.id), isNull);
      expect(client.queue.findById(b.id), isNotNull, reason: '没确认的必须留着');
      expect(client.queue.findById(c.id), isNotNull);
    });

    test('clearConfirmed：pending 的条目即使 id 命中也不清（它还没推送成功）', () {
      final SyncQueueEntry entry = client.queue.enqueue(
        SyncQueueEntry.create(purchaseOp('d-x'), now: now()),
      );

      expect(client.queue.clearConfirmed(<String>{'d-x'}), 0);
      expect(client.queue.findById(entry.id), isNotNull);
    });
  });

  // ============================================================ 拉取
  group('pull', () {
    test('请求形状：GET /api/sync/pull + Bearer + limit；无游标时不带 since 参数', () async {
      transport.replyJson(pullBody());
      // 夹具时钟 `now()` 每次调用 +1；`_pullPage` 只在开头取一次时钟（窗口下界
      // 就是它），所以**发请求之后**再取才对得上（之前取会正好差 1 ms）。
      await client.pull(limit: 100);
      final int clockAtRequest = now();

      expect(transport.last.method, 'GET');
      expect(transport.last.uri.path, SyncClient.pullPath);
      expect(transport.last.headers['Authorization'], 'Bearer tok-abc');
      expect(transport.last.uri.queryParameters['limit'], '100');
      expect(
        transport.last.uri.queryParameters.containsKey(SyncCursorKeys.stock),
        isFalse,
        reason: '首次拉取没有游标 —— 缺失即从头拉',
      );
      // ⚠️ 夹具时钟 `now()` 每次调用 +1，而下游（`pullBody` 默认参数之外还有
      // 若干取时钟的点）让「取几次」不稳定 ⇒ **不断言精确值**，只钉住
      // 「窗口下界 ≈ 客户端当时时间 − 7 天」（±2 ms 足够证明它按当前时间算）。
      final int expectedSince =
          clockAtRequest - const Duration(days: 7).inMilliseconds;
      final int? actualSince = int.tryParse(
        transport.last.uri.queryParameters['doc_updated_since'] ?? '',
      );
      expect(actualSince, isNotNull, reason: '窗口下界必须存在');
      expect(
        (actualSince! - expectedSince).abs() <= 2,
        isTrue,
        reason: '窗口下界 = 客户端当前时间 − 7 天（实际 $actualSince / 期望 $expectedSince）',
      );
    });

    // P2 #9（2026-10-24，业务审查 §3.7）：窗口下界曾用**手机裸时钟**，
    // 而 `recordClockOffset` / `estimatedServerTime` 生产零调用 ⇒ 手机时钟
    // 快 > 7 天时，整个窗口落在未来，什么都拉不到（状态永不更新）。
    test('P2 #9：手机快 10 天 ⇒ 窗口下界按**主机时间**算', () async {
      const int hostNow = 1700000000000;
      const Duration tenDays = Duration(days: 10);
      final SyncClient skewed = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: () => hostNow + tenDays.inMilliseconds, // 手机快 10 天
      );
      skewed.recordClockOffset(hostNow); // health 回来的 server_time
      transport.replyJson(pullBody());

      await skewed.pull();

      final int? since = int.tryParse(
        transport.last.uri.queryParameters['doc_updated_since'] ?? '',
      );
      final int expected = hostNow - const Duration(days: 7).inMilliseconds;
      expect(since, isNotNull, reason: '窗口下界必须存在');
      expect(
        (since! - expected).abs() <= 2,
        isTrue,
        reason:
            'P2 #9：窗口按主机时间 —— 裸时钟会让窗口整段落在未来'
            '（实际 $since / 期望 $expected）',
      );
    });

    test('docUpdateWindow = null ⇒ 不带窗口参数（旧行为，可退）', () async {
      final SyncClient bare = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
        docUpdateWindow: null,
      );
      transport.replyJson(pullBody());

      await bare.pull();

      expect(
        transport.last.uri.queryParameters.containsKey('doc_updated_since'),
        isFalse,
      );
    });

    test('已存游标时带进查询串（原样回传，不解析）', () async {
      client.cursors.upsertAll(<String, String>{
        SyncCursorKeys.stock: '200',
        SyncCursorKeys.doc: '1700000000000|0192abc',
      }, now: now());
      transport.replyJson(pullBody());

      await client.pull();

      expect(transport.last.uri.queryParameters[SyncCursorKeys.stock], '200');
      expect(
        transport.last.uri.queryParameters[SyncCursorKeys.doc],
        '1700000000000|0192abc',
      );
    });

    test('落库 9 个实体中的行，并保存游标', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d1')],
          lines: <Map<String, Object?>>[lineRow('l1', 'd1', productId)],
          stock: <Map<String, Object?>>[stockRow('s1', productId, 'd1')],
          products: <Map<String, Object?>>[productRow(productId)],
          cursors: <String, String>{
            SyncCursorKeys.stock: '1',
            SyncCursorKeys.doc: '1700000000000|d1',
            SyncCursorKeys.products: '1700000000000|p1',
          },
        ),
      );

      final SyncPullReport report = await client.pull();

      expect(report.totalRows, 4);
      expect(report.entities[Schema.documents], 1);
      expect(report.entities[Schema.documentLines], 1);
      expect(report.entities[Schema.stockLedger], 1);
      expect(report.entities[Schema.products], 1);
      expect(report.entities[Schema.accounts], 0);

      expect(client.cursors.getAll(), <String, String>{
        SyncCursorKeys.stock: '1',
        SyncCursorKeys.doc: '1700000000000|d1',
        SyncCursorKeys.products: '1700000000000|p1',
      });
    });

    test('落库按依赖顺序（主数据先），不是 §8.2 的字段顺序', () {
      // 断言的是**顺序常量本身**：§8.2 把主数据列在最后，而 applyOrder 把它提前。
      // 若有人「顺手」把 applyOrder 改回 entityNames，这条会失败。
      expect(
        SyncClient.applyOrder.indexOf(Schema.products),
        lessThan(SyncClient.applyOrder.indexOf(Schema.documentLines)),
      );
      expect(
        SyncClient.applyOrder.indexOf(Schema.documents),
        lessThan(SyncClient.applyOrder.indexOf(Schema.stockLedger)),
      );
      expect(SyncClient.applyOrder.toSet(), SyncPullResult.entityNames.toSet());
    });

    test('B8：pull 后 sync_cursor 与 next_cursors 逐字段一致', () async {
      const Map<String, String> cursors = <String, String>{
        SyncCursorKeys.stock: '200',
        SyncCursorKeys.money: '88',
        SyncCursorKeys.party: '134',
        SyncCursorKeys.settle: '25',
        SyncCursorKeys.doc: '1700000000100|0192def',
        SyncCursorKeys.products: '1700000000100|0192ghi',
        SyncCursorKeys.parties: '1700000000100|0192jkl',
        SyncCursorKeys.accounts: '1700000000100|0192mno',
      };
      transport.replyJson(pullBody(cursors: cursors));

      final SyncPullReport report = await client.pull();

      expect(report.nextCursors, cursors);
      expect(client.cursors.getAll(), cursors, reason: '不变量 B8');
    });

    test('has_more = true ⇒ 循环拉到 false，行数按页累加', () async {
      // 第 1 页：满页（has_more）
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d1', docNo: 'CG-1')],
          cursors: <String, String>{SyncCursorKeys.doc: '1700000000001|d1'},
          hasMore: true,
        ),
      );
      // 第 2 页：到底
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d2', docNo: 'CG-2')],
          cursors: <String, String>{SyncCursorKeys.doc: '1700000000002|d2'},
        ),
      );

      final SyncPullReport report = await client.pull();

      expect(transport.requests.length, 2, reason: '必须发两次请求');
      expect(report.pages, 2);
      expect(report.hasMore, isFalse);
      expect(report.entities[Schema.documents], 2, reason: '两页合计');
      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        2,
      );
      expect(
        client.cursors.getAll()[SyncCursorKeys.doc],
        '1700000000002|d2',
        reason: '第 2 页的游标必须推进',
      );
    });

    // 2026-11-01 用户裁定 A5（P0）：上限从 200 页提到 2000 页。
    // 真机实测的库是 **26.4 万单 / 529 页** —— 旧上限 200 页把它拦腰截断，
    // 而且第二次同步还因为身份问题从头拉（见 app 包那条）。
    test('A5：默认上限 2000 页 ⇒ 26.4 万单的页数（529）能一轮拉到底', () async {
      // 用「每页 1 条 × 529 页」等价模拟那个页数（不必真造 26 万行）
      const int pages = 529;
      for (int i = 0; i < pages; i++) {
        transport.replyJson(
          pullBody(
            documents: <Map<String, Object?>>[
              docRow('d$i', createdAt: 1700000000000 + i, docNo: 'CG-$i'),
            ],
            cursors: <String, String>{
              SyncCursorKeys.doc: '${1700000000000 + i}|d$i',
            },
            hasMore: i < pages - 1,
          ),
        );
      }

      final SyncPullReport report = await client.pull();

      expect(report.pages, pages);
      expect(
        report.hasMore,
        isFalse,
        reason: '529 页必须拉到底 —— 旧上限 200 页会停在第 200 页并说「只同步了一部分」',
      );
      expect(report.entities[Schema.documents], pages);
      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        pages,
      );
    });

    test('A5：默认上限是 2000 页（=100 万行/实体），不再是 10 万', () {
      expect(SyncClient.defaultMaxPullPages, 2000);
      expect(client.maxPullPages, SyncClient.defaultMaxPullPages);
      expect(
        SyncClient.defaultMaxPullPages * client.pageLimit,
        greaterThanOrEqualTo(1000000),
        reason: '2000 页 × 500 = 100 万行，这才是「容量上限」该有的量级',
      );
    });

    test('循环撞上 maxPullPages ⇒ hasMore 仍为 true（不许假装拉完）', () async {
      final SyncClient capped = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
        maxPullPages: 2,
      );
      // 页页都说「还有」
      for (int i = 0; i < 2; i++) {
        transport.replyJson(
          pullBody(
            documents: <Map<String, Object?>>[
              docRow('d$i', docNo: 'CG-cap-$i'),
            ],
            hasMore: true,
          ),
        );
      }

      final SyncPullReport report = await capped.pull();

      expect(report.pages, 2);
      expect(report.hasMore, isTrue, reason: '到顶没拉完 —— 必须如实上报');
    });

    test('has_more = true 时**不清队列**（分页中提前清理会少计库存）', () async {
      final SyncQueueDao queue = SyncQueueDao(db);
      const String docId = 'd-offline-1';
      final int stamp = now();
      queue.enqueue(
        SyncQueueEntry(
          id: 'q1',
          entity: Schema.documents,
          entityId: docId,
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{
            'document': <String, Object?>{'id': docId},
          },
          createdAt: stamp,
        ),
      );
      queue.markSent('q1');

      // 第 1 页：条目对应的单据**不在**这一页，且还有下一页
      transport.replyJson(pullBody(hasMore: true));
      // 第 2 页：单据到了，到底
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow(docId, docNo: 'CG-offline-1'),
          ],
        ),
      );

      await client.pull();

      expect(queue.all(), isEmpty, reason: '拉到底且确实见到了该单据 ⇒ 才允许清掉 sent 条目');
    });

    // P0-3：DTO 解析。旧主机不带 `doc_window_truncated` ⇒ false（对称
    // `has_more` 的缺省处理）；带了就按布尔收。
    test('SyncPullResult.fromJson：doc_window_truncated 三态', () {
      Map<String, Object?> bodyWith(bool? truncated) {
        final Map<String, Object?> body = pullBody();
        if (truncated != null) body['doc_window_truncated'] = truncated;
        return body;
      }

      expect(
        SyncPullResult.fromJson(bodyWith(true)).docWindowTruncated,
        isTrue,
        reason: '主机说截断了，客户端必须认',
      );
      expect(
        SyncPullResult.fromJson(bodyWith(false)).docWindowTruncated,
        isFalse,
      );
      expect(
        SyncPullResult.fromJson(bodyWith(null)).docWindowTruncated,
        isFalse,
        reason: '旧主机不带这个字段 ⇒ 按「没截断」处理（与 has_more 对称）',
      );
    });

    test('重复拉同一页 → 幂等（不产生重复行）', () async {
      final Map<String, Object?> body = pullBody(
        documents: <Map<String, Object?>>[docRow('d1')],
        lines: <Map<String, Object?>>[lineRow('l1', 'd1', productId)],
        products: <Map<String, Object?>>[productRow(productId)],
      );
      transport.replyJson(body);
      transport.replyJson(body);

      await client.pull();
      await client.pull();

      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        1,
      );
      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM document_lines').first['n'],
        1,
      );
    });

    test('已存在的行被主机版本覆盖（含 doc_no 回填）', () async {
      // 本地乐观写入的占位单据
      db.raw.execute(
        'INSERT INTO documents (id, doc_no, doc_type, status, total_amount, '
        'occurred_at, created_at, updated_at, business_day) '
        'VALUES (?,?,?,?,?,?,?,?,?)',
        <Object?>['d1', '~local-1', 'purchase', 'confirmed', 0, 1, 1, 1, 0],
      );

      transport.replyJson(
        pullBody(documents: <Map<String, Object?>>[docRow('d1')]),
      );
      await client.pull();

      final Map<String, Object?> row = Map<String, Object?>.from(
        db.raw.select('SELECT * FROM documents WHERE id = ?', <Object?>[
          'd1',
        ]).first,
      );
      expect(row['doc_no'], 'CG20260926-001', reason: '主机分配的正式单号回填');
      expect(row['total_amount'], 1000);
      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        1,
      );
    });

    test('未知实体键被忽略（主机新增实体不会让旧客户端崩，也不落库）', () async {
      final Map<String, Object?> body =
          pullBody(documents: <Map<String, Object?>>[docRow('d1')])
            ..['warehouses'] = <Object?>[
              <String, Object?>{'id': 'w1', 'name': '仓库'},
            ];
      transport.replyJson(body);

      final SyncPullReport report = await client.pull();

      expect(report.totalRows, 1, reason: '只落白名单内的实体');
      expect(report.entities.containsKey('warehouses'), isFalse);
      expect(
        db.raw
            .select(
              "SELECT COUNT(*) AS n FROM sqlite_master WHERE name = 'warehouses'",
            )
            .first['n'],
        0,
      );
    });

    test('非法行（缺 id）→ 整批回滚：行与游标都不落库', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d1')],
          products: <Map<String, Object?>>[
            <String, Object?>{'code': 'P-no-id', 'name': '坏行'},
          ],
          cursors: <String, String>{SyncCursorKeys.stock: '1'},
        ),
      );

      await expectLater(client.pull(), throwsA(isA<FormatException>()));

      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        0,
        reason: '同事务回滚 —— 不能出现「行落了一半、游标已推进」',
      );
      expect(client.cursors.getAll(), isEmpty);
    });

    test('清理已确认的 sent 条目；本页没见到的留着', () async {
      final SyncQueueEntry seen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      final SyncQueueEntry notSeen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd2',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      client.queue.markSent(seen.id);
      client.queue.markSent(notSeen.id);

      transport.replyJson(
        pullBody(documents: <Map<String, Object?>>[docRow('d1')]),
      );
      final SyncPullReport report = await client.pull();

      expect(report.confirmedQueueEntries, 1);
      expect(client.queue.findById(seen.id), isNull);
      expect(
        client.queue.findById(notSeen.id),
        isNotNull,
        reason: '分页之外的单据还没确认 —— 一刀切会提前归零未同步影响',
      );
    });

    // P0-3（用户裁定）：窗口截断 ⇒ **拉到底也不清队列**。
    // 窗口取满 = 主机最新的状态变更没带全；此刻清掉已 sent 的条目，
    // 「未同步影响」提前归零，库存 / 往来按旧态少计。必须等某一轮
    // 窗口没截断（最新状态确实到了）才清。
    test('P0-3：doc_window_truncated ⇒ 拉到底也不清队列', () async {
      final SyncQueueEntry seen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      client.queue.markSent(seen.id);

      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d1')],
          docWindowTruncated: true,
        ),
      );
      final SyncPullReport report = await client.pull();

      expect(report.hasMore, isFalse, reason: '主分页拉到底了 —— 但窗口没有');
      expect(
        report.docWindowTruncated,
        isTrue,
        reason: '报告要把这个信号带出来（UI / 调用方要看）',
      );
      expect(report.confirmedQueueEntries, 0, reason: 'P0-3：窗口截断 ⇒ 本轮不许清队列');
      expect(
        client.queue.findById(seen.id),
        isNotNull,
        reason: '条目照留 —— 主机最新状态还没见到，清了就是谎报「已同步」',
      );
    });

    // ==================================== #55 B 期：旧式窗口续页（客户端侧）
    //
    // 客户端**不改循环主干**：主机把 `doc_window` 写进 `next_cursors`，
    // 客户端整份回传（`cursors.getAll()` 展开进 query），`has_more` 驱动继续拉。
    // 这里钉住「续页真的发生」「重启能续」「旧主机退化不谎报」。

    String? windowOf(TransportRequest r) =>
        r.uri.queryParameters[SyncCursorKeys.docWindow];

    test('#55-B1：窗口续页 ⇒ 第二页请求带上游标，读完停在 complete', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          cursors: <String, String>{SyncCursorKeys.docWindow: '1000/0/900|d1'},
          hasMore: true,
          docWindowTruncated: true,
        ),
      );
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d2', docNo: 'CG20261206-002'),
          ],
          cursors: <String, String>{
            SyncCursorKeys.docWindow: 'complete/1000/0',
          },
        ),
      );

      final SyncPullReport report = await client.pull();

      expect(transport.requests, hasLength(2), reason: 'has_more 驱动第二页');
      expect(
        windowOf(transport.requests[1]),
        '1000/0/900|d1',
        reason: '第二页必须把续页游标原样带回去',
      );
      expect(report.pages, 2);
      expect(report.windowDone, isTrue);
      expect(report.windowIncomplete, isFalse, reason: '有续页能力 ⇒ 不算残缺');
    });

    test('#55-B2：中途断网 ⇒ 重试从已提交的游标继续，不漏', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          cursors: <String, String>{SyncCursorKeys.docWindow: '1000/0/900|d1'},
          hasMore: true,
          docWindowTruncated: true,
        ),
      );
      transport.replyThrow(StateError('断网'));
      await expectLater(client.pull(), throwsStateError);

      // 重试：第一页就该从断点游标继续
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d2', docNo: 'CG20261206-002'),
          ],
          cursors: <String, String>{
            SyncCursorKeys.docWindow: 'complete/1000/0',
          },
        ),
      );
      final SyncPullReport retry = await client.pull();
      expect(
        windowOf(transport.requests.last),
        '1000/0/900|d1',
        reason: '重试要接着断点，不许退回 start',
      );
      expect(retry.windowDone, isTrue);
    });

    test('#55-B3：重启（新实例、同一个库）⇒ 从持久化游标继续', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          cursors: <String, String>{SyncCursorKeys.docWindow: '1000/0/900|d1'},
          hasMore: true,
          docWindowTruncated: true,
        ),
      );
      transport.replyThrow(StateError('进程被杀'));
      await expectLater(client.pull(), throwsStateError);

      // 模拟重启：同一 db 新建 client
      final FakeTransport t2 = FakeTransport();
      final SyncClient revived = SyncClient(
        db: db,
        transport: t2,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
      );
      t2.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d2', docNo: 'CG20261206-002'),
          ],
          cursors: <String, String>{
            SyncCursorKeys.docWindow: 'complete/1000/0',
          },
        ),
      );
      await revived.pull();
      expect(
        t2.last.uri.queryParameters[SyncCursorKeys.docWindow],
        '1000/0/900|d1',
        reason: '游标落库了 ⇒ 重启后能从断点继续',
      );
    });

    test('#55-B4：同一页重复到达 ⇒ 镜像幂等（行数不变）', () async {
      final Map<String, Object?> page = pullBody(
        documents: <Map<String, Object?>>[
          docRow('d1', docNo: 'CG20261206-001'),
        ],
        cursors: <String, String>{SyncCursorKeys.docWindow: 'complete/1000/0'},
      );
      transport.replyJson(page);
      await client.pull();
      transport.replyJson(page);
      await client.pull();

      final int rows =
          db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n']!
              as int;
      expect(rows, 1, reason: '重复页不许炸出两行');
    });

    test('#55-B5：回填未完成（truncated + 有游标）⇒ 不清队列、不谎报残缺', () async {
      final SyncQueueEntry seen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      client.queue.markSent(seen.id);

      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          cursors: <String, String>{SyncCursorKeys.docWindow: '1000/0/900|d1'},
          hasMore: true,
          docWindowTruncated: true,
        ),
      );
      transport.replyJson(
        pullBody(
          cursors: <String, String>{
            SyncCursorKeys.docWindow: 'complete/1000/0',
          },
        ),
      );
      final SyncPullReport report = await client.pull();

      expect(report.docWindowTruncated, isTrue, reason: '第一页截断过 ⇒ 整轮带着');
      expect(report.confirmedQueueEntries, 0, reason: '回填期间不许清队列');
      expect(client.queue.findById(seen.id), isNotNull);
      expect(report.windowIncomplete, isFalse, reason: '能续页就不算残缺');
    });

    test('#55-B6：窗口读完且主分页到底 ⇒ 队列照常清理', () async {
      final SyncQueueEntry seen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      client.queue.markSent(seen.id);

      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          cursors: <String, String>{
            SyncCursorKeys.docWindow: 'complete/1000/0',
          },
        ),
      );
      final SyncPullReport report = await client.pull();

      expect(report.confirmedQueueEntries, 1);
      expect(client.queue.findById(seen.id), isNull, reason: '读完就该清');
    });

    test('#55-B7：旧主机（无 doc_window + 截断）⇒ windowIncomplete，不假报完整', () async {
      final SyncQueueEntry seen = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
          ),
          now: now(),
        ),
      );
      client.queue.markSent(seen.id);

      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
          docWindowTruncated: true, // 旧主机：截断了但不会续
        ),
      );
      final SyncPullReport report = await client.pull();

      expect(report.hasMore, isFalse);
      expect(
        report.windowIncomplete,
        isTrue,
        reason: '旧主机补不回来 —— 上层要据此提示升级，别显示「同步完成」',
      );
      expect(report.confirmedQueueEntries, 0);
      expect(client.queue.findById(seen.id), isNotNull);
    });

    test('非 200 → SyncHttpException（401 可识别为需要重新配对）', () async {
      transport.replyRaw(401, '{"error":"令牌错误"}');

      await expectLater(
        client.pull(),
        throwsA(
          isA<SyncHttpException>()
              .having((SyncHttpException e) => e.statusCode, 'statusCode', 401)
              .having(
                (SyncHttpException e) => e.isUnauthorized,
                'isUnauthorized',
                isTrue,
              ),
        ),
      );
    });

    test('响应缺 next_cursors → FormatException', () async {
      transport.replyJson(<String, Object?>{'documents': <Object?>[]});

      await expectLater(client.pull(), throwsA(isA<FormatException>()));
    });

    test('游标值不是字符串 → FormatException（不静默接受数字）', () async {
      transport.replyJson(<String, Object?>{
        'next_cursors': <String, Object?>{SyncCursorKeys.stock: 200},
      });

      await expectLater(client.pull(), throwsA(isA<FormatException>()));
    });

    test('doc_no 撞车 → 明确的 StateError（不是裸的 SqliteException），并整批回滚', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG20261206-001'),
          ],
        ),
      );
      await client.pull();

      // 主机侧 doc_no 唯一，所以「另一张单用了同一个 doc_no」只可能是本地镜像损坏
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d2', docNo: 'CG20261206-001'), // 故意撞车
          ],
        ),
      );

      await expectLater(
        client.pull(),
        throwsA(
          isA<StateError>().having(
            (StateError e) => e.message,
            'message',
            contains('doc_no'),
          ),
        ),
      );
      expect(
        db.raw.select('SELECT COUNT(*) AS n FROM documents').first['n'],
        1,
        reason: '整批回滚 —— 不能留下半页',
      );
    });

    test('#49：sent 条目的实体落在**非末页** ⇒ 整轮拉完后仍被确认清掉（R08）', () async {
      final SyncClient paged = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
        pageLimit: 1,
      );
      final SyncQueueEntry entry = paged.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'd1',
            operation: SyncOpType.createDocument,
            payload: <String, Object?>{
              'document': <String, Object?>{'id': 'd1', 'doc_type': 'sale'},
              'lines': <Object?>[],
            },
          ),
          now: now(),
        ),
      );
      paged.queue.markSent(entry.id);

      // 两页：d1 在第 1 页、d2 在末页。旧实现每页新建集合、只在末页清理
      // ⇒ d1 的条目永远清不掉（卡 sent ⇒ 「未同步影响」虚高，主机 1 显示 2）。
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d1', docNo: 'CG-49-1')],
          hasMore: true,
          cursors: <String, String>{'documents': 'c1'},
        ),
      );
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d2', docNo: 'CG-49-2')],
          cursors: <String, String>{'documents': 'c2'},
        ),
      );

      final SyncPullReport report = await paged.pull();

      expect(report.pages, 2);
      expect(
        paged.queue.findById(entry.id),
        isNull,
        reason: '整轮累计清理 —— 实体在第 1 页也要清（旧实现清 0 条）',
      );
      expect(paged.queue.counts().pendingCount, 0);
    });

    test('#50：floor 早于默认窗口 ⇒ 窗口下界取 floor（离线 8 天兜底）', () async {
      transport.replyJson(pullBody());
      final int floor = now() - const Duration(days: 9).inMilliseconds;

      await client.pull(docUpdatedSinceFloor: floor);

      final int? actual = int.tryParse(
        transport.last.uri.queryParameters['doc_updated_since'] ?? '',
      );
      expect(actual, isNotNull);
      expect(
        (actual! - floor).abs() <= 2,
        isTrue,
        reason: '下界 = min(默认 7 天窗口, floor) —— floor 更早 ⇒ 取 floor',
      );
    });

    test('#50：floor 晚于默认窗口 ⇒ 仍取默认窗口（不许收紧）', () async {
      transport.replyJson(pullBody());
      await client.pull(
        docUpdatedSinceFloor: now() - const Duration(days: 1).inMilliseconds,
      );
      final int clockAtRequest = now();
      final int expected =
          clockAtRequest - const Duration(days: 7).inMilliseconds;
      final int? actual = int.tryParse(
        transport.last.uri.queryParameters['doc_updated_since'] ?? '',
      );
      expect(
        (actual! - expected).abs() <= 2,
        isTrue,
        reason: 'floor 比默认窗口晚 ⇒ 忽略 floor（用 7 天窗口）',
      );
    });
  });

  // ============================================================ 推送
  group('push', () {
    SyncQueueEntry enqueueDoc(String id) => client.queue.enqueue(
      SyncQueueEntry.create(
        SyncOperation(
          entity: Schema.documents,
          entityId: id,
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{
            'document': <String, Object?>{'id': id, 'doc_type': 'sale'},
            'lines': <Object?>[
              <String, Object?>{
                'product_id': productId,
                'quantity': 3,
                'unit_price': 100,
                'amount': 300,
              },
            ],
          },
        ),
        now: now(),
      ),
    );

    Map<String, Object?> pushBody(List<Map<String, Object?>> results) =>
        <String, Object?>{'results': results};

    Map<String, Object?> receipt(
      String entityId,
      String status, {
      String? reason,
      String? reasonCode,
    }) => <String, Object?>{
      'entity_id': entityId,
      'status': status,
      // `?reason` = 空值感知元素：`reason` 为 null 时整个键都不出现
      // （等价于 `if (reason != null) 'reason': reason`，见 lint use_null_aware_elements）
      'reason': ?reason,
      'reason_code': ?reasonCode,
    };

    test('队列为空 → 不发请求', () async {
      final SyncPushReport report = await client.push();

      expect(report.attempts, 0);
      expect(transport.requests, isEmpty);
    });

    test('applied → 条目转 sent（**不删除**，等 pull 确认）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'applied')]),
      );

      final SyncPushReport report = await client.push();

      expect(report.sent, 1);
      expect(report.attempts, 1);
      final SyncQueueEntry? after = client.queue.findById(entry.id);
      expect(after, isNotNull);
      expect(after!.status, SyncQueueStatus.sent);
    });

    test('请求体形状：operations 数组 + payload 原样', () async {
      enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'applied')]),
      );

      await client.push();

      expect(transport.last.method, 'POST');
      final Map<String, Object?> body =
          jsonDecode(transport.last.body!) as Map<String, Object?>;
      final List<Object?> ops = body['operations']! as List<Object?>;
      expect(ops, hasLength(1));
      final Map<String, Object?> op = Map<String, Object?>.from(
        ops.single! as Map,
      );
      expect(op['entity'], Schema.documents);
      expect(op['entity_id'], 'd1');
      expect(op['operation'], 'createDocument');
      expect((op['payload']! as Map)['lines'], isA<List<Object?>>());
    });

    test('回执按 entity_id 配对，**顺序打乱也不影响**', () async {
      final SyncQueueEntry a = enqueueDoc('d-a');
      final SyncQueueEntry b = enqueueDoc('d-b');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d-b', 'applied'),
          receipt('d-a', 'rejected', reason: '规则拒绝'),
        ]),
      );

      final SyncPushReport report = await client.push();

      expect(report.sent, 1);
      expect(report.rejected, 1);
      expect(client.queue.findById(b.id)!.status, SyncQueueStatus.sent);
      expect(client.queue.findById(a.id)!.status, SyncQueueStatus.pending);
      expect(client.queue.findById(a.id)!.lastError, '规则拒绝');
    });

    // P2 #7（业务审查 §3.7 / `sync_protocol.md` §8.5.2）：rejected 要**按
    // `reason_code` 分类** —— 只有「等一下再推就成功」的码才退避重试；
    // 其余（客户端 bug / 得先改数据）重试无意义，直接进死信，不白烧 11 次。
    test('P2 #7：reason_code 不可重试（规则拒绝）⇒ 立即死信，不进退避', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt(
            'd1',
            'rejected',
            reason: '退货数量超过原单',
            reasonCode: 'rule_validation_failed',
          ),
        ]),
      );

      final SyncPushReport report = await client.push();

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(report.rejected, 1);
      expect(
        after.status,
        SyncQueueStatus.failed,
        reason: 'P2 #7：不可重试的码 ⇒ 直接死信（等人工处理）',
      );
      expect(after.retryCount, greaterThan(SyncClient.maxRetries));
      expect(after.nextRetryAt, 0, reason: '死信不再自动到期');
      expect(
        client.queue.due(now()).where((SyncQueueEntry e) => e.id == entry.id),
        isEmpty,
      );
      expect(after.lastError, '退货数量超过原单');
    });

    test('P2 #7：reference_missing ⇒ 仍退避重试（等主数据先落地）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt(
            'd1',
            'rejected',
            reason: '引用的客户还没同步',
            reasonCode: 'reference_missing',
          ),
        ]),
      );

      await client.push();

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(
        after.status,
        SyncQueueStatus.pending,
        reason: 'P2 #7：唯一「等一下再推就成功」的码',
      );
      expect(after.retryCount, 1);
      expect(after.nextRetryAt, greaterThan(0));
    });

    test('P2 #7：host_storage ⇒ 仍退避重试（主机忙 / 满，属瞬时）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt(
            'd1',
            'rejected',
            reason: '主机存储忙',
            reasonCode: 'host_storage',
          ),
        ]),
      );

      await client.push();

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.status, SyncQueueStatus.pending);
      expect(after.retryCount, 1);
    });

    test('rejected → 重试计数 +1、退避 1s、记原因', () async {
      // 固定时钟：退避是「从本次尝试时刻起算」，而 `push` 自己会读一次时钟 ——
      // 用会推进的时钟做算术，差值里会混进「调用次数」而不是退避长度。
      const int fixed = 1700000000000;
      final SyncClient c = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 't',
        clock: () => fixed,
      );
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d1', 'rejected', reason: 'unknown_action: un_cancel'),
        ]),
      );

      await c.push();

      final SyncQueueEntry after = c.queue.findById(entry.id)!;
      expect(after.retryCount, 1);
      expect(after.lastError, 'unknown_action: un_cancel');
      expect(after.nextRetryAt, fixed + 1000, reason: '首次退避 1s');
      expect(after.isDue(after.nextRetryAt - 1), isFalse);
    });

    test('退避序列 1s / 4s / 16s / 64s', () async {
      // 用**固定时钟**的客户端：否则每次 `now()` 都会推进，
      // 差值里会混进「调用次数」而不是纯粹的退避长度。
      const int fixed = 1700000000000;
      final SyncClient c = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 't',
        clock: () => fixed,
      );
      final SyncQueueEntry entry = enqueueDoc('d1');
      final List<int> delays = <int>[];

      for (int i = 0; i < 4; i++) {
        transport.replyJson(
          pushBody(<Map<String, Object?>>[
            receipt('d1', 'rejected', reason: 'x'),
          ]),
        );
        await c.push();
        final SyncQueueEntry current = c.queue.findById(entry.id)!;
        delays.add(current.nextRetryAt - fixed);
        // 把退避时间归零 —— 模拟「等到期了再试一次」（否则条目不可送，push 不发请求）
        c.queue.markFailed(
          entry.id,
          error: current.lastError!,
          retryCount: current.retryCount,
          nextRetryAt: 0,
          dead: false,
        );
      }

      expect(delays, <int>[1000, 4000, 16000, 64000]);
    });

    test('重试超限（>10）→ 死信，且**退出自动重试**（等人工处理）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');

      for (int i = 0; i <= SyncClient.maxRetries; i++) {
        transport.replyJson(
          pushBody(<Map<String, Object?>>[
            receipt('d1', 'rejected', reason: 'x'),
          ]),
        );
        await client.push();
        final SyncQueueEntry current = client.queue.findById(entry.id)!;
        client.queue.markFailed(
          entry.id,
          error: current.lastError!,
          retryCount: current.retryCount,
          nextRetryAt: 0,
          dead: current.retryCount > SyncClient.maxRetries,
        );
      }

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.retryCount, SyncClient.maxRetries + 1);
      expect(after.status, SyncQueueStatus.failed);
      expect(after.isDue(now()), isFalse);
      expect(client.queue.due(now()), isEmpty, reason: '死信不再自动重试');

      // 人工处理之后放回队列
      client.queue.requeue(entry.id);
      final SyncQueueEntry requeued = client.queue.findById(entry.id)!;
      expect(requeued.status, SyncQueueStatus.pending);
      expect(requeued.retryCount, 0);
      expect(requeued.lastError, isNull);
      expect(requeued.isDue(now()), isTrue);
    });

    test('conflict → 用 server_state 覆盖本地并删除条目', () async {
      final SyncQueueEntry entry = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.products,
            entityId: productId,
            operation: SyncOpType.updateMasterData,
            baseVersion: 3,
            payload: <String, Object?>{'id': productId, 'name': '我的名字'},
          ),
          now: now(),
        ),
      );
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          <String, Object?>{
            'entity_id': productId,
            'status': 'conflict',
            'server_state': productRow(productId),
          },
        ]),
      );

      final SyncPushReport report = await client.push();

      expect(report.conflicts, 1);
      expect(client.queue.findById(entry.id), isNull, reason: '冲突已解决 → 条目删除');
      final Map<String, Object?> row = Map<String, Object?>.from(
        db.raw.select('SELECT * FROM products WHERE id = ?', <Object?>[
          productId,
        ]).first,
      );
      expect(row['name'], '商品', reason: '本地被主机状态覆盖（主机赢）');
    });

    test('某条没有回执 → 该条排重试，其它条不受影响', () async {
      final SyncQueueEntry a = enqueueDoc('d-a');
      final SyncQueueEntry b = enqueueDoc('d-b');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d-a', 'applied')]),
      );

      final SyncPushReport report = await client.push();

      expect(report.sent, 1);
      expect(report.retried, 1);
      expect(client.queue.findById(a.id)!.status, SyncQueueStatus.sent);
      expect(client.queue.findById(b.id)!.status, SyncQueueStatus.pending);
      expect(client.queue.findById(b.id)!.lastError, '主机未返回该条目的回执');
    });

    test('传输层异常 → 整批退避、状态仍 pending、**不抛异常**', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyThrow(StateError('断网'));

      final SyncPushReport report = await client.push();

      expect(report.attempts, 1);
      expect(report.retried, 1);
      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.status, SyncQueueStatus.pending, reason: '断网不是业务拒绝');
      expect(after.retryCount, 1);
      expect(after.lastError, contains('断网'));
    });

    test('非 200 → 整批退避并抛出 SyncHttpException（不伪装成业务拒绝）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyRaw(500, 'boom');

      await expectLater(client.push(), throwsA(isA<SyncHttpException>()));
      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.status, SyncQueueStatus.pending);
      expect(after.lastError, contains('HTTP 500'));
    });

    test('已 sent 的条目不会被再次推送', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      client.queue.markSent(entry.id);
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'applied')]),
      );

      final SyncPushReport report = await client.push();

      expect(report.attempts, 0);
      expect(transport.requests, isEmpty);
    });

    test('#48：pushAll 连续推到队空；每批后拉一轮让 sent 被确认', () async {
      // batchLimit=2、3 条待传 ⇒ 两批；每批后各一轮 pull（回传对应文档
      // ⇒ 本批 sent 全部被确认清掉）
      final SyncClient small = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
        batchLimit: 2,
      );
      void enqueueDoc(String id) => small.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: id,
            operation: SyncOpType.createDocument,
            payload: <String, Object?>{
              'document': <String, Object?>{'id': id, 'doc_type': 'sale'},
              'lines': <Object?>[],
            },
          ),
          now: now(),
        ),
      );
      enqueueDoc('d1');
      enqueueDoc('d2');
      enqueueDoc('d3');

      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d1', 'applied'),
          receipt('d2', 'applied'),
        ]),
      );
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            docRow('d1', docNo: 'CG-48-1'),
            docRow('d2', docNo: 'CG-48-2'),
          ],
        ),
      );
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d3', 'applied')]),
      );
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[docRow('d3', docNo: 'CG-48-3')],
        ),
      );

      final SyncPushReport report = await small.pushAll();

      expect(report.batches, 2, reason: 'batchLimit=2 ⇒ 3 条要两批');
      expect(report.sent, 3);
      expect(report.confirmedTotal, 3, reason: '每批后的 pull 把 sent 全部确认清掉');
      expect(report.remaining, 0, reason: '队空 ⇒ 不许报「还有待传」');
      expect(small.queue.counts().pendingCount, 0);
    });

    test('#48：撞批数上限 ⇒ remaining 如实 > 0（不许假装完成）', () async {
      final SyncClient small = SyncClient(
        db: db,
        transport: transport,
        baseUri: Uri.parse('http://127.0.0.1:17890'),
        token: 'tok-abc',
        clock: now,
        batchLimit: 2,
      );
      void enqueueDoc(String id) => small.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: id,
            operation: SyncOpType.createDocument,
            payload: <String, Object?>{
              'document': <String, Object?>{'id': id, 'doc_type': 'sale'},
              'lines': <Object?>[],
            },
          ),
          now: now(),
        ),
      );
      enqueueDoc('d1');
      enqueueDoc('d2');
      enqueueDoc('d3');

      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d1', 'applied'),
          receipt('d2', 'applied'),
        ]),
      );
      transport.replyJson(pullBody());

      final SyncPushReport report = await small.pushAll(maxBatches: 1);

      expect(report.batches, 1);
      expect(report.sent, 2);
      expect(
        report.remaining,
        1,
        reason: 'd3 仍 pending —— 调用方必须说「还有 N 条待传」，不许报完成',
      );
      expect(small.queue.counts().pendingCount, 1);
    });

    // ---------------------------------------------------------------- F16 乙
    //
    // 真机取证（2026-10-27）：推送请求主机**已落库**，但 200 响应在路上丢了
    //（Wi-Fi 瞬断 / 切后台）⇒ 客户端只看到 SocketException ⇒ 条目停在 `pending`。
    // 主机是幂等的（`already_exists`），所以「再问一次」就能确认 —— 这就是对账。
    test('F16 乙：响应丢了 ⇒ 停 pending；对账（忽略退避再问一次）⇒ 转 sent', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');

      // ① 主机已经落库，但客户端没收到回执（只看到传输层异常）
      transport.replyThrow(Exception('响应丢了（主机其实已落库）'));
      final SyncPushReport first = await client.push();
      expect(first.sent, 0);
      expect(
        client.queue.findById(entry.id)!.status,
        SyncQueueStatus.pending,
        reason: '这是问题的起点：徽标会如实显示「待同步 1 条」',
      );

      // ② 对账：忽略退避再问一次。主机答 already_exists = 「我有这笔」
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'already_exists')]),
      );
      final SyncPushReport reconciled = await client.reconcilePending();

      expect(reconciled.attempts, 1);
      expect(reconciled.sent, 1);
      expect(
        client.queue.findById(entry.id)!.status,
        SyncQueueStatus.sent,
        reason: '对账成功 ⇒ 条目转 sent ⇒ counts() 不再计入 ⇒ 徽标变「已同步」',
      );
      expect(client.queue.counts().pendingCount, 0);
    });

    test('F16 乙：普通 push 会被退避挡住，对账不会（否则永远等不到重试）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyThrow(Exception('断网'));
      await client.push(); // 失败 ⇒ 写 next_retry_at（1s 后）

      // 退避期内普通 push 选不到它 ⇒ 不发请求
      final SyncPushReport skipped = await client.push();
      expect(skipped.attempts, 0, reason: '退避期内不该再试 —— 这正是"卡几分钟"的成因');

      // 对账绕过退避
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'already_exists')]),
      );
      final SyncPushReport reconciled = await client.reconcilePending();
      expect(reconciled.attempts, 1);
      expect(client.queue.findById(entry.id)!.status, SyncQueueStatus.sent);
    });

    test('F16 乙护栏：主机**真没有**这笔 ⇒ 对账重推会 applied（不是只查不推）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyThrow(Exception('断网'));
      await client.push();

      // 主机这次真的没有（上一次请求根本没到）⇒ 正常创建
      transport.replyJson(
        pushBody(<Map<String, Object?>>[receipt('d1', 'applied')]),
      );
      final SyncPushReport reconciled = await client.reconcilePending();
      expect(reconciled.sent, 1);
      expect(client.queue.findById(entry.id)!.status, SyncQueueStatus.sent);
    });
  });

  // ============================================================ 未同步影响
  group('未同步影响（delta）', () {
    SyncQueueEntry queueDoc(String id, String docType, List<int> quantities) =>
        client.queue.enqueue(
          SyncQueueEntry.create(
            SyncOperation(
              entity: Schema.documents,
              entityId: id,
              operation: SyncOpType.createDocument,
              payload: <String, Object?>{
                'document': <String, Object?>{'id': id, 'doc_type': docType},
                'lines': <Object?>[
                  for (int i = 0; i < quantities.length; i++)
                    <String, Object?>{
                      'product_id': 'p$i',
                      'quantity': quantities[i],
                      'unit_price': 100,
                      'amount': quantities[i] * 100,
                    },
                ],
              },
            ),
            now: now(),
          ),
        );

    test('符号：进货 / 销售退货为正，销售 / 送货 / 采购退货为负', () {
      expect(
        SyncClient.deltaOf(queueDoc('a', 'purchase', <int>[10])),
        <String, int>{'p0': 10},
      );
      expect(SyncClient.deltaOf(queueDoc('b', 'sale', <int>[3])), <String, int>{
        'p0': -3,
      });
      expect(
        SyncClient.deltaOf(queueDoc('c', 'sale_return', <int>[2])),
        <String, int>{'p0': 2},
      );
      expect(
        SyncClient.deltaOf(queueDoc('d', 'purchase_return', <int>[4])),
        <String, int>{'p0': -4},
      );
      expect(
        SyncClient.deltaOf(queueDoc('e', 'delivery', <int>[5])),
        <String, int>{'p0': -5},
      );
    });

    test('盘点与资金单据贡献 0（客户端算不出盘点影响，也不该估算资金）', () {
      expect(SyncClient.deltaOf(queueDoc('a', 'stocktake', <int>[7])), isEmpty);
      expect(SyncClient.deltaOf(queueDoc('b', 'receipt', <int>[7])), isEmpty);
      expect(SyncClient.deltaOf(queueDoc('c', 'payment', <int>[7])), isEmpty);
    });

    test('多行分别累计', () {
      expect(
        SyncClient.deltaOf(queueDoc('a', 'sale', <int>[3, 2])),
        <String, int>{'p0': -3, 'p1': -2},
      );
    });

    test('主数据操作不影响库存', () {
      final SyncQueueEntry entry = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.products,
            entityId: productId,
            operation: SyncOpType.createMasterData,
            payload: <String, Object?>{'id': productId, 'name': 'x'},
          ),
          now: now(),
        ),
      );
      expect(SyncClient.deltaOf(entry), isEmpty);
    });

    test('unsyncedDelta 合计 pending + sent + failed', () {
      final SyncQueueEntry a = queueDoc('a', 'purchase', <int>[10]); // +10
      final SyncQueueEntry b = queueDoc('b', 'sale', <int>[3]); // -3
      final SyncQueueEntry c = queueDoc('c', 'sale', <int>[2]); // -2
      client.queue.markSent(b.id);
      client.queue.markFailed(
        c.id,
        error: 'x',
        retryCount: 11,
        nextRetryAt: 0,
        dead: true,
      );
      // a 仍 pending

      expect(client.unsyncedDelta(), <String, int>{'p0': 5});
      expect(a.status, SyncQueueStatus.pending);
      expect(client.queue.findById(c.id)!.status, SyncQueueStatus.failed);
    });

    test('stockViewOf：权威 + 未同步，并给出贡献者', () {
      // 权威镜像：stock_ledger 有 +10（`seedMinimal` 建的就是 `productId`）
      seedMinimal(db);
      insertStock(db.raw, 's1', quantity: 10, totalCost: 1000);
      // ⚠️ 这里必须用**真实的 `productId`**：`queueDoc` 助手的明细用的是
      // `p0` / `p1`（为多行累加用例设计的），拿它断言 `productId` 会得到 0。
      final SyncQueueEntry sale = client.queue.enqueue(
        SyncQueueEntry.create(
          SyncOperation(
            entity: Schema.documents,
            entityId: 'a',
            operation: SyncOpType.createDocument,
            payload: <String, Object?>{
              'document': <String, Object?>{'id': 'a', 'doc_type': 'sale'},
              'lines': <Object?>[
                <String, Object?>{
                  'product_id': productId,
                  'quantity': 3,
                  'unit_price': 100,
                  'amount': 300,
                },
              ],
            },
          ),
          now: now(),
        ),
      );

      final StockView view = client.stockViewOf(productId);

      expect(view.authoritative, 10);
      expect(view.unsynced, -3);
      expect(view.display, 7, reason: '用户卖掉的 3 件立刻可见');
      expect(view.hasUnsynced, isTrue);
      expect(view.contributors.map((SyncQueueEntry e) => e.entityId), <String>[
        'a',
      ]);
      expect(sale.entityId, 'a');
    });
  });

  // ============================================================ 时钟
  group('时钟偏移', () {
    // 固定时钟：偏移是「两个时刻之差」，用会推进的时钟算不出确定值
    const int fixed = 1700000000000;
    SyncClient fixedClockClient() => SyncClient(
      db: db,
      transport: transport,
      baseUri: Uri.parse('http://127.0.0.1:17890'),
      token: 't',
      clock: () => fixed,
    );

    test('默认 0（尚未配对）', () {
      expect(fixedClockClient().clockOffset.offsetMs, 0);
      expect(fixedClockClient().estimatedServerTime(), fixed);
    });

    test('recordClockOffset 记录 server − client，并可用于估算主机时刻', () {
      final SyncClient c = fixedClockClient();
      final int offset = c.recordClockOffset(fixed + 3600000);

      expect(offset, 3600000);
      expect(c.clockOffset.offsetMs, 3600000);
      expect(c.estimatedServerTime(), fixed + 3600000);
    });

    test('重复记录会覆盖（每次握手更新）', () {
      final SyncClient c = fixedClockClient();
      c.recordClockOffset(fixed + 1000);
      c.recordClockOffset(fixed + 2000);
      expect(c.clockOffset.offsetMs, 2000);
    });
  });

  group('白名单 v3 列（§BD / §8.4）', () {
    test('products：包装换算两列已可写（成对启用，客户端镜像需要）', () {
      final Set<String> columns = SyncWhitelist.columns[Schema.products]!;
      expect(columns, containsAll(<String>['package_unit', 'package_size']));
    });

    test('document_lines：让价 + 录入原文三列已可写', () {
      final Set<String> columns = SyncWhitelist.columns[Schema.documentLines]!;
      expect(
        columns,
        containsAll(<String>[
          'discount_amount',
          'entry_quantity',
          'entry_unit',
        ]),
      );
    });

    test('旧列一个没少（白名单只追加）', () {
      expect(
        SyncWhitelist.columns[Schema.documentLines]!,
        containsAll(<String>['quantity', 'unit_price', 'amount']),
      );
      expect(
        SyncWhitelist.columns[Schema.products]!,
        containsAll(<String>['package_note', 'sell_price']),
      );
    });
  });

  group('rebuildMirror：重建而非迁移（§BL·一，schema_migration.md §六）', () {
    test('drop 九表 + 重建 + 游标清零；sync_queue 保留', () async {
      // 先放一些镜像数据 + 游标 + 一条队列（客户端自己的离线单）
      transport.replyJson(
        pullBody(
          products: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'p1',
              'code': 'P0001',
              'name': '牛奶',
              'unit': '瓶',
              'cost_price': 250,
              'sell_price': 350,
              'safety_stock': 0,
              'is_active': 1,
              'created_at': 1,
              'updated_at': 1,
            },
          ],
          cursors: <String, String>{'documents': '2026-01-01 00:00:00'},
        ),
      );
      await client.pull();
      db.raw.execute(
        "INSERT INTO sync_queue (id, entity, entity_id, operation, payload, "
        "status, retry_count, created_at) "
        "VALUES ('q1', 'documents', 'd9', 'create', '{}', 'pending', 0, 1)",
      );
      expect(db.raw.select('SELECT COUNT(*) c FROM products').first['c'], 1);
      expect(db.raw.select('SELECT COUNT(*) c FROM sync_cursor').first['c'], 1);

      client.rebuildMirror();

      // 镜像数据清零
      expect(db.raw.select('SELECT COUNT(*) c FROM products').first['c'], 0);
      expect(db.raw.select('SELECT COUNT(*) c FROM documents').first['c'], 0);
      // 游标清零（下次 pull 从头全量拉）
      expect(db.raw.select('SELECT COUNT(*) c FROM sync_cursor').first['c'], 0);
      // 表结构还在（重建不是消失）—— 能再插一行
      db.raw.execute(
        "INSERT INTO products (id, code, name, unit, cost_price, sell_price, "
        "safety_stock, is_active, created_at, updated_at) "
        "VALUES ('p2', 'P0002', '可乐', '瓶', 200, 300, 0, 1, 1, 1)",
      );
      // 队列保留（客户端离线单不是派生数据）
      expect(db.raw.select('SELECT COUNT(*) c FROM sync_queue').first['c'], 1);
    });

    test('重建后能再 pull（游标清零 = 从头全量拉）', () async {
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'd1',
              'doc_no': 'XS20260101-001',
              'doc_type': 'sale',
              'party_id': null,
              'total_amount': 100,
              'paid_amount': 100,
              'status': 'settled',
              'occurred_at': 1,
              'created_at': 1,
              'updated_at': 1,
            },
          ],
          cursors: <String, String>{'documents': '2026-06-01 00:00:00'},
        ),
      );
      await client.pull();
      final String cursorBefore =
          db.raw
                  .select(
                    "SELECT cursor FROM sync_cursor WHERE entity = 'documents'",
                  )
                  .first['cursor']!
              as String;
      expect(cursorBefore, '2026-06-01 00:00:00');

      client.rebuildMirror();
      transport.replyJson(
        pullBody(
          documents: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'd1',
              'doc_no': 'XS20260101-001',
              'doc_type': 'sale',
              'party_id': null,
              'total_amount': 100,
              'paid_amount': 100,
              'status': 'settled',
              'occurred_at': 1,
              'created_at': 1,
              'updated_at': 1,
            },
          ],
          cursors: <String, String>{'documents': '2026-01-01 00:00:00'},
        ),
      );
      await client.pull();
      // 游标回到主机给的初始值 ⇒ 这次 pull 确实是「从头拉」
      final String cursorAfter =
          db.raw
                  .select(
                    "SELECT cursor FROM sync_cursor WHERE entity = 'documents'",
                  )
                  .first['cursor']!
              as String;
      expect(cursorAfter, '2026-01-01 00:00:00');
      expect(db.raw.select('SELECT COUNT(*) c FROM documents').first['c'], 1);
    });
  });

  // ===== #47 丁（2026-10-16 裁定）：挂起条目的「重试 / 放弃」双出口 =====
  //
  // 切主机挂起（`markHeld` ⇒ failed + reason）按**设计语义继续计入**未同步影响
  //（「已发生、但权威状态还没包含」—— 货真的出了店；外测报告的「排除」方向
  // 被裁定否决）。两个出口改变的是条目本身：
  // `requeue` ⇒ 回 pending（会再被推）；`delete` ⇒ 从估算中退出（放弃）。
  group('#47 丁：挂起条目的重试 / 放弃出口', () {
    SyncQueueEntry heldDoc(String id) => client.queue.enqueue(
      SyncQueueEntry.create(
        SyncOperation(
          entity: Schema.documents,
          entityId: id,
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{
            'document': <String, Object?>{'id': id, 'doc_type': 'sale'},
            'lines': <Object?>[
              <String, Object?>{
                'product_id': productId,
                'quantity': 3,
                'unit_price': 100,
                'amount': 300,
              },
            ],
          },
        ),
        now: now(),
      ),
    );

    test('挂起条目仍计入未同步影响（设计语义，不排除）', () {
      final SyncQueueEntry entry = heldDoc('d-held');
      client.queue.markHeld(entry.id, reason: '这条单是在连接上一台主机时开的');
      expect(
        client.unsyncedDelta()[productId],
        -3,
        reason: 'held = 已发生未包含 ⇒ 计入（这是显示「这里有货悬着」的唯一通道）',
      );
    });

    test('放弃（delete）⇒ 从未同步影响中退出', () {
      final SyncQueueEntry entry = heldDoc('d-gone');
      client.queue.markHeld(entry.id, reason: 'x');
      expect(client.unsyncedDelta()[productId], -3);
      client.queue.delete(entry.id);
      expect(
        client.unsyncedDelta()[productId],
        isNull,
        reason: '放弃后估算立刻恢复准确（裁定快路径：先删；discarded 待办）',
      );
      expect(client.queue.findById(entry.id), isNull);
    });

    test('重试（requeue）⇒ 回 pending、立即到期、delta 仍在（未确认前）', () {
      final SyncQueueEntry entry = heldDoc('d-retry');
      client.queue.markHeld(entry.id, reason: 'x');
      client.queue.requeue(entry.id);
      final SyncQueueEntry requeued = client.queue.findById(entry.id)!;
      expect(requeued.status, SyncQueueStatus.pending);
      expect(requeued.isDue(now()), isTrue, reason: 'requeue 清了退避 ⇒ 立即到期');
      expect(client.queue.due(now()), isNotEmpty, reason: '重试后会被再次推送');
      expect(
        client.unsyncedDelta()[productId],
        -3,
        reason: '还没被主机收下 ⇒ 仍计入（重试后显示不跳变）',
      );
    });
  });

  // v8（§AR #24 + #56，2026-11-03 裁定）：`sync_queue` 加 `reason_code` / `discarded`。
  group('v8：reason_code 落库 + 用户放弃（discarded）', () {
    SyncQueueEntry enqueueDoc(String id) => client.queue.enqueue(
      SyncQueueEntry.create(
        SyncOperation(
          entity: Schema.documents,
          entityId: id,
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{
            'document': <String, Object?>{'id': id, 'doc_type': 'sale'},
            'lines': <Object?>[
              <String, Object?>{
                'product_id': productId,
                'quantity': 3,
                'unit_price': 100,
                'amount': 300,
              },
            ],
          },
        ),
        now: now(),
      ),
    );

    Map<String, Object?> pushBody(List<Map<String, Object?>> results) =>
        <String, Object?>{'results': results};

    Map<String, Object?> receipt(
      String entityId,
      String status, {
      String? reason,
      String? reasonCode,
    }) => <String, Object?>{
      'entity_id': entityId,
      'status': status,
      'reason': ?reason,
      'reason_code': ?reasonCode,
    };

    test('#24：rejected 后 reason_code 落库（机读码，供 UI 按码分支）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt(
            'd1',
            'rejected',
            reason: '退货数量超过原单',
            reasonCode: 'rule_validation_failed',
          ),
        ]),
      );

      await client.push();

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(
        after.reasonCode,
        'rule_validation_failed',
        reason: '#24：机读码必须落库，UI 才能按码分支（不能靠解析中文 last_error）',
      );
      expect(after.lastError, '退货数量超过原单');
    });

    test('#24：reference_missing 落库 reason_code，且仍退避重试', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt(
            'd1',
            'rejected',
            reason: '引用的客户还没同步',
            reasonCode: 'reference_missing',
          ),
        ]),
      );

      await client.push();

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.reasonCode, 'reference_missing');
      expect(after.status, SyncQueueStatus.pending);
      expect(after.retryCount, 1);
    });

    test('#24：传输层失败 ⇒ reason_code 清空（不拿上一次的码误导分支）', () async {
      final SyncQueueEntry entry = enqueueDoc('d1');
      // 先被拒绝一次，落一个码
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d1', 'rejected', reason: 'x', reasonCode: 'host_storage'),
        ]),
      );
      await client.push();
      expect(client.queue.findById(entry.id)!.reasonCode, 'host_storage');

      // 把退避归零（模拟「等到期了再试」），否则第二次 push 时条目还在退避期、
      // `due()` 返回空、不发请求，`reason_code` 不会被清
      final SyncQueueEntry mid = client.queue.findById(entry.id)!;
      client.queue.markFailed(
        entry.id,
        error: mid.lastError!,
        retryCount: mid.retryCount,
        nextRetryAt: 0,
        dead: false,
      );

      // 再传输失败（连不上）⇒ 码应被清掉
      transport.replyThrow(Exception('connection reset'));
      await client.push();
      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.reasonCode, isNull, reason: '#24：传输失败不是主机拒绝，不能留着上一次的码误导分支');
    });

    test('#24（N-e 附带）：markHeld 挂起 ⇒ 清掉上一次的 reason_code', () async {
      // 先被主机拒绝一次，落一个码
      final SyncQueueEntry entry = enqueueDoc('d1');
      transport.replyJson(
        pushBody(<Map<String, Object?>>[
          receipt('d1', 'rejected', reason: '磁盘满', reasonCode: 'host_storage'),
        ]),
      );
      await client.push();
      expect(client.queue.findById(entry.id)!.reasonCode, 'host_storage');

      // 换主机 ⇒ 挂起。挂起原因写在 lastError，**不是**主机拒绝
      client.queue.markHeld(entry.id, reason: '这条单是在连接上一台主机时开的');

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(
        after.reasonCode,
        isNull,
        reason:
            'N-e：UI 按 reason_code 分支后，挂起条目若留着上一次的码，'
            '会显示「电脑存不下这笔数据」而不是挂起原因 —— 与传输失败同一条纪律',
      );
      expect(after.lastError, '这条单是在连接上一台主机时开的');
    });

    test('#56：discard ⇒ 转 failed + discarded=1，且 due 永不返回它', () {
      final SyncQueueEntry entry = enqueueDoc('d-discard');
      client.queue.discard(entry.id, reason: '用户决定不要这张单了');

      final SyncQueueEntry after = client.queue.findById(entry.id)!;
      expect(after.status, SyncQueueStatus.failed);
      expect(after.discarded, isTrue);
      expect(after.lastError, '用户决定不要这张单了');
      expect(client.queue.due(now()), isEmpty, reason: '#56：放弃的条目永不自动重推');
      expect(
        client.queue.due(now(), ignoreBackoff: true),
        isEmpty,
        reason: '#56：连对账（ignoreBackoff）也不该碰它',
      );
    });

    test('#56：requeue 清掉 discarded ⇒ 重新参与推送', () {
      final SyncQueueEntry entry = enqueueDoc('d-requeue');
      client.queue.discard(entry.id, reason: 'x');
      expect(client.queue.findById(entry.id)!.discarded, isTrue);

      client.queue.requeue(entry.id);
      final SyncQueueEntry requeued = client.queue.findById(entry.id)!;
      expect(requeued.discarded, isFalse);
      expect(requeued.status, SyncQueueStatus.pending);
      expect(
        client.queue.due(now()),
        isNotEmpty,
        reason: '#56：用户改主意后，这条重新参与推送',
      );
    });
  });
}

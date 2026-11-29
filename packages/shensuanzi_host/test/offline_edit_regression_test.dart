import 'dart:async';
import 'dart:convert';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

class _Wire implements Transport {
  _Wire(this.server);
  final SyncServer server;
  bool drop = false;
  final responses = <List<String>>[];
  @override
  Future<TransportResponse> send(TransportRequest req) async {
    final ops = SyncPushRequest.fromJson(
      jsonDecode(req.body!) as Map<String, Object?>,
    ).operations;
    final rows = server.push(ops, now: 1000);
    responses.add(rows.map((r) => r.status.name).toList());
    if (drop) {
      drop = false;
      throw TimeoutException('synthetic lost reply');
    }
    return TransportResponse(
      statusCode: 200,
      body: jsonEncode(SyncPushResponse(results: rows).toJson()),
    );
  }
}

void main() {
  useLocalSqlite();
  late Db host, mirror;
  late SyncServer server;
  late _Wire wire;
  late SyncQueueDao queue;
  late SyncClient client;
  late QueueMasterSink sink;
  setUp(() {
    host = Db.openInMemory();
    mirror = Db.openInMemory(foreignKeys: false);
    server = SyncServer(host);
    wire = _Wire(server);
    queue = SyncQueueDao(mirror);
    client = SyncClient(
      db: mirror,
      transport: wire,
      baseUri: Uri.parse('http://localhost'),
      token: 'fixture',
      clock: () => 1000,
    );
    sink = QueueMasterSink(mirror: mirror, queue: queue);
  });
  tearDown(() {
    mirror.close();
    host.close();
  });
  test('带期初建档的回执丢失，重试只确认同一份期初', () async {
    sink.createProduct(
      const ProductDraft(name: '样品', sellPrice: '10'),
      now: 1,
      openingQuantity: 5,
    );
    wire.drop = true;
    await client.push(ignoreBackoff: true);
    final report = await client.push(ignoreBackoff: true);
    expect(report.sent, 1);
    expect(report.rejected, 0);
    expect(wire.responses.last, ['alreadyExists']);
    expect(QueryDao(host).stockByProduct().values.single, 5);
    expect(host.raw.select('SELECT id FROM documents'), hasLength(1));
    final op = queue.all().single.toOperation();
    final mismatch = server.handle(
      SyncOperation(
        entity: op.entity,
        entityId: op.entityId,
        operation: op.operation,
        payload: {...op.payload, 'opening_quantity': 7},
      ),
      now: 1001,
    );
    expect(mismatch.status, SyncStatus.rejected);
  });
  for (final remoteChange in [true, false]) {
    test('同毫秒的两次离线编辑保持因果顺序，主机是否另有修改 $remoteChange', () async {
      const item = Product(
        id: 'same',
        code: 'P0001',
        name: '商品',
        sellPrice: 1000,
        createdAt: 1,
        updatedAt: 1,
      );
      for (final db in [host, mirror]) {
        ProductDao(db).insert(item);
      }
      if (remoteChange) {
        server.handle(
          const SyncOperation(
            entity: 'products',
            entityId: 'same',
            operation: SyncOpType.updateMasterData,
            baseVersion: 0,
            payload: {'sell_price': 2000},
          ),
          now: 2,
        );
      }
      final local = ProductDraft.of(item).copyWith(name: '新名称');
      sink.updateProduct('same', local, now: 3);
      sink.updateProduct('same', local.copyWith(barcode: 'TEST0001'), now: 3);
      final first = await client.push(ignoreBackoff: true);
      final second = await client.push(ignoreBackoff: true);
      expect(wire.responses.every((r) => r.length == 1), isTrue);
      final stored = ProductDao(host).findById('same')!;
      if (remoteChange) {
        expect(first.conflicts, 1);
        expect(second.sent, 1);
        expect(stored.barcode, 'TEST0001');
        expect(stored.name, item.name);
        expect(stored.sellPrice, 2000);
        expect(ProductDao(mirror).findById('same')!.sellPrice, 2000);
      } else {
        expect(first.sent + second.sent, 2);
        expect(stored.name, '新名称');
        expect(stored.barcode, 'TEST0001');
      }
    });
  }
}

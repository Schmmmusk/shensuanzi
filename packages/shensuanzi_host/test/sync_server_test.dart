// SyncServer（`docs/sync_protocol.md`）—— 主机侧同步领域层。
//
// 覆盖：五类操作、白名单、幂等、乐观锁、拉取与游标。
// 核心主张：**落库一律走 RuleEngine**（纪律 9），同步层自己不写流水；
// **表名/列名必须先过白名单**（纪律 10）。
//
// ⚠️ 纯 Dart 测试：先 `dart pub get`（`test` 是 dev_dependency），
// 且 Windows 需要可用的 SQLite 原生库，见 `lib/sqlite_local.dart`。
import 'dart:convert';

import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:test/test.dart';

import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';
import 'support/dev_terms.dart';
import 'support/fixtures.dart';

void main() {
  setUpAll(useLocalSqlite);

  late Db db;
  late SyncServer server;

  /// 主机侧**内部错误日志**的捕获（#22 裁定，2026-10-09）。
  ///
  /// 协议违反 / 规则内部 bug 的**细节只进日志**（进 `reason` 的是通用中文）
  /// ⇒ 「原因点出列名 X」那类断言改成查这里，**分支区分能力**由此保住。
  final List<String> internalErrors = <String>[];

  setUp(() {
    resetClock();
    db = newMemoryDb();
    internalErrors.clear();
    server = SyncServer(
      db,
      onInternalError: (String label, Object error, StackTrace stack) =>
          internalErrors.add('$label｜$error'),
    );
  });

  tearDown(() => db.close());

  // ------------------------------------------------------------ 夹具

  /// 客户端会推的 document 主体 = **`toRow()` 去掉主机专属列**。
  ///
  /// 这条等式就是 wire 约定的核心（见 `sync_operation.dart` 的文档注释）：
  /// 测试里也照此构造，于是「wire = row」不再只是注释里的一句话。
  /// 客户端推的 `document` 行 —— **直接调生产代码那一份**
  /// （`documentWireRow`），不在这里复制一份摘列逻辑。
  /// 2026-10-31：两份复制品一起漂，`business_day` 漏摘 ⇒ 26 条测试同时红。
  Map<String, Object?> wireDocument(Document d) => documentWireRow(d);

  Document pending({
    required DocType type,
    String? partyId,
    String? accountId,
    int totalAmount = 0,
    String? refDocId,
  }) => Document(
    id: newId(),
    docNo: '${Document.pendingDocNoPrefix}abc123',
    docType: type,
    status: DocStatus.confirmed,
    partyId: partyId,
    accountId: accountId,
    totalAmount: totalAmount,
    refDocId: refDocId,
    occurredAt: now(),
    createdAt: now(),
    updatedAt: now(),
  );

  List<DocumentLine> oneLine(
    String docId,
    String productId,
    int qty,
    int price,
  ) => <DocumentLine>[
    DocumentLine.create(
      documentId: docId,
      productId: productId,
      quantity: qty,
      unitPrice: price,
    ),
  ];

  SyncOperation opCreateDocument(
    Document d, {
    List<DocumentLine> lines = const <DocumentLine>[],
    Object? immediatePayments,
    Object? allocations,
    Map<String, Object?>? document,
    String? entityId,
  }) => SyncOperation(
    entity: 'documents',
    entityId: entityId ?? d.id,
    operation: SyncOpType.createDocument,
    payload: <String, Object?>{
      'document': document ?? wireDocument(d),
      'lines': <Object?>[for (final DocumentLine line in lines) line.toRow()],
      'immediate_payments': ?immediatePayments,
      'allocations': ?allocations,
    },
  );

  SyncOperation opMaster(
    String entity,
    String id,
    SyncOpType type, {
    Map<String, Object?> payload = const <String, Object?>{},
    int? baseVersion,
  }) => SyncOperation(
    entity: entity,
    entityId: id,
    operation: type,
    baseVersion: baseVersion,
    payload: <String, Object?>{'id': id, ...payload},
  );

  /// 经同步通道建主数据，返回 id
  String syncProduct({String code = 'P001', int costPrice = 0}) {
    final String id = newId();
    final SyncResponse response = server.handle(
      opMaster(
        'products',
        id,
        SyncOpType.createMasterData,
        payload: {'code': code, 'name': '商品-$code', 'cost_price': costPrice},
      ),
      now: now(),
    );
    expect(response.status, SyncStatus.applied, reason: response.reason);
    return id;
  }

  String syncParty() {
    final String id = newId();
    final SyncResponse response = server.handle(
      opMaster(
        'parties',
        id,
        SyncOpType.createMasterData,
        payload: {'name': '往来方'},
      ),
      now: now(),
    );
    expect(response.status, SyncStatus.applied, reason: response.reason);
    return id;
  }

  String syncAccount({int initialBalance = 0}) {
    final String id = newId();
    final SyncResponse response = server.handle(
      opMaster(
        'accounts',
        id,
        SyncOpType.createMasterData,
        payload: {
          'name': '现金',
          'type': 'cash',
          'initial_balance': initialBalance,
        },
      ),
      now: now(),
    );
    expect(response.status, SyncStatus.applied, reason: response.reason);
    return id;
  }

  void syncPurchase(String productId, String partyId, int qty, int unitPrice) {
    final Document d = pending(
      type: DocType.purchase,
      partyId: partyId,
      totalAmount: qty * unitPrice,
    );
    final SyncResponse response = server.handle(
      opCreateDocument(d, lines: oneLine(d.id, productId, qty, unitPrice)),
      now: now(),
    );
    expect(response.status, SyncStatus.applied, reason: response.reason);
  }

  int countOf(String table) =>
      db.raw.select('SELECT COUNT(*) AS c FROM $table').first['c']! as int;

  // ============================================================ createDocument

  group('createDocument', () {
    test('applied，且流水由 RuleEngine 写入（同步层自己不写）', () {
      final String p = syncProduct();
      final String party = syncParty();

      final Document purchase = pending(
        type: DocType.purchase,
        partyId: party,
        totalAmount: 1000,
      );
      final SyncResponse response = server.handle(
        opCreateDocument(purchase, lines: oneLine(purchase.id, p, 10, 100)),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);

      final Document saved = DocumentDao(db).findById(purchase.id)!;
      expect(
        saved.docNo,
        isNot(startsWith(Document.pendingDocNoPrefix)),
        reason: '主机分配了正式单号',
      );
      expect(countOf('stock_ledger'), 1);
      expect(countOf('party_ledger'), 1);
      expect(StockLedgerDao(db).stockOf(p), 10);
    });

    test('幂等：同 entity_id 推两次 → already_exists，且不产生重复流水', () {
      final String p = syncProduct();
      final String party = syncParty();
      final Document purchase = pending(
        type: DocType.purchase,
        partyId: party,
        totalAmount: 1000,
      );
      final SyncOperation op = opCreateDocument(
        purchase,
        lines: oneLine(purchase.id, p, 10, 100),
      );

      expect(server.handle(op, now: now()).status, SyncStatus.applied);
      final SyncResponse second = server.handle(op, now: now());

      expect(second.status, SyncStatus.alreadyExists);
      expect(countOf('stock_ledger'), 1, reason: '没有重复流水');
      expect(StockLedgerDao(db).stockOf(p), 10);
    });

    test('落库走 RuleEngine：无 party_id 的赊账销售被规则拒绝', () {
      final String p = syncProduct();
      final Document sale = pending(type: DocType.sale, totalAmount: 500);
      final SyncResponse response = server.handle(
        opCreateDocument(sale, lines: oneLine(sale.id, p, 1, 500)),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(
        response.reasonCode,
        RejectCode.ruleInternalError,
        reason: response.reason,
      );
      expect(DocumentDao(db).findById(sale.id), isNull);
    });

    test('immediate_payments → 主机自动生成 receipt 单', () {
      final String p = syncProduct();
      final String party = syncParty();
      final String account = syncAccount();
      final Document sale = pending(
        type: DocType.sale,
        partyId: party,
        totalAmount: 500,
      );
      final SyncResponse response = server.handle(
        opCreateDocument(
          sale,
          lines: oneLine(sale.id, p, 1, 500),
          immediatePayments: <Map<String, Object?>>[
            <String, Object?>{'account_id': account, 'amount': 500},
          ],
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      expect(
        db.raw
            .select(
              "SELECT COUNT(*) AS c FROM documents WHERE doc_type = 'receipt'",
            )
            .first['c'],
        1,
      );
      expect(DocumentDao(db).findById(sale.id)!.paidAmount, 500);
    });

    test('immediate_payments 与 allocations 同时非空 → rejected', () {
      final String p = syncProduct();
      final String party = syncParty();
      final String account = syncAccount();
      final Document sale = pending(
        type: DocType.sale,
        partyId: party,
        totalAmount: 500,
      );
      final SyncResponse response = server.handle(
        opCreateDocument(
          sale,
          lines: oneLine(sale.id, p, 1, 500),
          immediatePayments: <Map<String, Object?>>[
            <String, Object?>{'account_id': account, 'amount': 500},
          ],
          allocations: <Map<String, Object?>>[
            <String, Object?>{'target_doc_id': null, 'amount': 500},
          ],
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.payloadMutuallyExclusive);
    });

    test('entity_id 与 payload.document.id 不一致 → rejected', () {
      final String p = syncProduct();
      final Document sale = pending(type: DocType.sale, totalAmount: 100);
      final SyncResponse response = server.handle(
        opCreateDocument(
          sale,
          lines: oneLine(sale.id, p, 1, 100),
          entityId: newId(), // 故意不一致
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.idMismatch);
    });

    test('缺 payload.document → rejected', () {
      final SyncResponse response = server.handle(
        const SyncOperation(
          entity: 'documents',
          entityId: 'd-1',
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.missingField);
    });

    test('payload 含未知顶层字段 → rejected', () {
      final SyncResponse response = server.handle(
        const SyncOperation(
          entity: 'documents',
          entityId: 'd-1',
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{'document': null, 'lines_': <Object?>[]},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unknownField);
    });

    test('document 含主机专属列（created_at）→ rejected', () {
      final String p = syncProduct();
      final Document sale = pending(type: DocType.sale, totalAmount: 100);
      final Map<String, Object?> document = wireDocument(sale)
        ..['created_at'] = 1;
      final SyncResponse response = server.handle(
        opCreateDocument(
          sale,
          lines: oneLine(sale.id, p, 1, 100),
          document: document,
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unwritableColumn);
      // 列名细节**只进日志**（#22 裁定）：改查日志
      expect(
        internalErrors.any((String e) => e.contains('created_at')),
        isTrue,
        reason: '列名只进日志',
      );
    });

    test('document 缺必填列（doc_type）→ rejected，列名只进日志', () {
      final String p = syncProduct();
      final Document sale = pending(type: DocType.sale, totalAmount: 100);
      final Map<String, Object?> document = wireDocument(sale)
        ..remove('doc_type');
      final SyncResponse response = server.handle(
        opCreateDocument(
          sale,
          lines: oneLine(sale.id, p, 1, 100),
          document: document,
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(
        response.reasonCode,
        RejectCode.fieldTypeMismatch,
        reason: response.reason,
      );
      // 列名细节**只进日志** —— 照抄上面「含主机专属列（created_at）」那条的完整模式
      // （#22 裁定；用例名原来写「且原因点出列名」却没断，属**用例名撒谎**，§CV·十九）。
      // ⚠️ 断**精确子串**：`doc_type` 也出现在 detail 的「必填 id / doc_type / …」提示里，
      // 只断 `contains('doc_type')` 会在 `$error` 丢失时**照样绿**（空心断言，
      // 判据见 `docs/testing.md`）。
      // #42 补正（2026-10-16）：#42 把缺列异常改成 `RowDecodeException`（旧文案
      // 「缺少必填列 doc_type」消失），这对镜像当时漏改 ⇒ 按裁定「漏改一侧 ⇒
      // 补齐 = 完成批次」补上；新子串只可能由被测路径给出（非空心）。
      // tool 侧镜像是 `tool/selfcheck_sync.dart:390`（**不是** `selfcheck_host` ——
      // 那个是「明细漏 id」= `lines` 路径）。
      expect(
        internalErrors.any(
          (String e) => e.contains('RowDecodeException(doc_type: 缺少这一列)'),
        ),
        isTrue,
        reason: '缺了哪个列只进日志，且必须点到具体列名',
      );
    });

    test('entity 不是 documents ⇒ **通用回执**，细节只进日志（§CV·十五）', () {
      final List<Object> logged = <Object>[];
      final SyncServer logging = SyncServer(
        db,
        onInternalError: (String label, Object error, StackTrace stack) =>
            logged.add(error),
      );
      final SyncResponse response = logging.handle(
        const SyncOperation(
          entity: 'products',
          entityId: 'p-1',
          operation: SyncOpType.createDocument,
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      // 客户端 bug（协议违反）—— 用户修不了 ⇒ 只回**通用中文**
      expect(response.reason, malformedSyncRequestReason);
      expect(response.reasonCode, RejectCode.notWritableTable);
      expectNoDevTerms(response.reason!);
      // 诊断细节（哪条 op / 什么 entity / 什么值）完整走主机日志
      expect(logged, hasLength(1), reason: '排障要看的就是它');
      expect('${logged.single}', contains('必须是 documents'));
    });
  });

  // ============================================================ 主数据

  group('createMasterData', () {
    test('applied，created_at / updated_at / sync_version 由主机写', () {
      final int before = now();
      final String id = syncProduct(code: 'P900');

      final Product saved = ProductDao(db).findById(id)!;
      expect(saved.code, 'P900');
      expect(saved.syncVersion, 0);
      expect(saved.createdAt, greaterThanOrEqualTo(before));
    });

    test('幂等：同 id 两次 → already_exists', () {
      final String id = newId();
      final SyncOperation op = opMaster(
        'products',
        id,
        SyncOpType.createMasterData,
        payload: {'code': 'P901', 'name': '商品'},
      );
      expect(server.handle(op, now: now()).status, SyncStatus.applied);
      expect(server.handle(op, now: now()).status, SyncStatus.alreadyExists);
      expect(countOf('products'), 1);
    });

    test('含主机专属列（sync_version）→ rejected', () {
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 'P902', 'name': '商品', 'sync_version': 5},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unwritableColumn);
    });

    test('未知列 → rejected', () {
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 'P903', 'name': '商品', 'nope': 1},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unwritableColumn);
    });

    test('bool 值被拒（wire 约定布尔用 1/0）', () {
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 'P904', 'name': '商品', 'is_active': true},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.malformedParameter);
    });

    test('target 是 documents → rejected（只支持主数据表）', () {
      final SyncResponse response = server.handle(
        opMaster('documents', newId(), SyncOpType.createMasterData),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.notWritableTable);
    });
  });

  // ============================================================ 编码改派（D1）
  //
  // 手机离线建档按自己镜像的 max(code)+1 生成编码（reply_review.md §CH 提案 A §3）；
  // 主机的并发现实是「这个码可能已经被别的商品占了」⇒ 主机改派，
  // 客户端靠 pull 回写镜像拿到真码（同一 id，`SyncClient._upsertRow` 覆盖）。
  group('createMasterData · 商品编码的主机改派（D1）', () {
    test('客户端编码可用 ⇒ 原样采用（手机显示什么就是什么）', () {
      final String id = syncProduct(code: 'P777');
      expect(ProductDao(db).findById(id)!.code, 'P777');
    });

    test('同 code 异 id ⇒ 主机改派；原占用者**不受影响**', () {
      final String firstId = syncProduct(code: 'P001');

      final String secondId = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          secondId,
          SyncOpType.createMasterData,
          payload: {'code': 'P001', 'name': '商品乙'},
        ),
        now: now(),
      );

      // 仍是 applied：改派对客户端**不是错误**，真码由 pull 带回去
      expect(response.status, SyncStatus.applied, reason: response.reason);
      expect(response.serverState, isNull, reason: '真码不靠 push 回执传，靠 pull');
      expect(
        ProductDao(db).findById(secondId)!.code,
        isNot('P001'),
        reason: '被占用 ⇒ 改派',
      );
      expect(
        ProductDao(db).findById(secondId)!.code,
        'P0002',
        reason: '顺延自增（补零 4 位）',
      );
      expect(
        ProductDao(db).findById(firstId)!.code,
        'P001',
        reason: '原占用者的编码一个字都不许动',
      );
    });

    test('两台设备先后推同一 code ⇒ 先后改派，都成功且不撞 UNIQUE', () {
      final String idA = newId();
      final String idB = newId();

      final SyncResponse a = server.handle(
        opMaster(
          'products',
          idA,
          SyncOpType.createMasterData,
          payload: {'code': 'P001', 'name': 'A 的商品'},
        ),
        now: now(),
      );
      final SyncResponse b = server.handle(
        opMaster(
          'products',
          idB,
          SyncOpType.createMasterData,
          payload: {'code': 'P001', 'name': 'B 的商品'},
        ),
        now: now(),
      );

      expect(a.status, SyncStatus.applied, reason: a.reason);
      expect(b.status, SyncStatus.applied, reason: b.reason);
      expect(
        <String>{
          ProductDao(db).findById(idA)!.code,
          ProductDao(db).findById(idB)!.code,
        },
        hasLength(2),
        reason: '两个商品必须拿到不同的编码',
      );
    });

    test('code 不是字符串 ⇒ **通用回执**，细节只进日志（§CV·十五）', () {
      final List<Object> logged = <Object>[];
      final SyncServer logging = SyncServer(
        db,
        onInternalError: (String label, Object error, StackTrace stack) =>
            logged.add(error),
      );
      final SyncResponse response = logging.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 5, 'name': '商品'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reason, malformedSyncRequestReason);
      expect(response.reasonCode, RejectCode.fieldTypeMismatch);
      expect(logged, hasLength(1));
      expect('${logged.single}', contains('code'));
    });

    test('改派只作用于 products：parties 照旧落库', () {
      final String partyId = syncParty();
      expect(
        db.raw.select('SELECT name FROM parties WHERE id = ?', <Object?>[
          partyId,
        ]).first['name'],
        '往来方',
      );
    });
  });

  group('updateMasterData', () {
    test('base_version 匹配 → applied，sync_version + 1', () {
      final String id = syncProduct(code: 'P910');

      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'sell_price': 1234},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      final Product saved = ProductDao(db).findById(id)!;
      expect(saved.sellPrice, 1234);
      expect(saved.syncVersion, 1);
    });

    test('base_version 落后 → conflict，并回传 server_state', () {
      final String id = syncProduct(code: 'P911');
      // 先成功改一次 → 主机版本变成 1
      server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'sell_price': 100},
        ),
        now: now(),
      );

      // 客户端仍以为版本是 0
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'sell_price': 999},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.conflict);
      expect(response.serverState, isNotNull);
      expect(response.serverState!['sync_version'], 1);
      expect(response.serverState!['sell_price'], 100, reason: '主机赢');
      expect(ProductDao(db).findById(id)!.sellPrice, 100, reason: '未被覆盖');
    });

    test('缺 base_version → rejected', () {
      final String id = syncProduct(code: 'P912');
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          payload: {'sell_price': 1},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.missingField);
    });

    // §CV·3 裁定（方案丙，2026-10-08）：不存在 ⇒ **upsert 建档**（不再 `rejected`）。
    test('目标不存在 ⇒ upsert：用 payload 的 id 建档（返回 applied）', () {
      final String id = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'name': '离线建的商品', 'sell_price': 350},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      final Product saved = ProductDao(db).findById(id)!;
      expect(saved.name, '离线建的商品');
      expect(saved.sellPrice, 350);
      // C-1（2026-10-24，用户裁定 甲）：update 触发的 upsert **接手 base**
      // ⇒ base 0 落 v1（从前恒写 0，导致后到的旧 update 也能覆盖）。
      expect(saved.syncVersion, 1, reason: 'C-1：upsert 建档 = base + 1');
      expect(saved.code, isNotEmpty, reason: '编码由主机生成（update payload 不带 code）');
    });

    // ================================================== C-1 主数据乱序收敛
    // 业务审查 §3.7 C-1（用户裁定 甲，2026-10-24）：upsert 建档时
    // `sync_version = base_version + 1`（create 仍 0）—— 版本「接手」客户端的
    // base，后到的旧 update 才会被 conflict 挡住，而不是覆盖新值。
    test('C-1 分支 A：U2(base 1) 先到、U1(base 0) 后到 ⇒ 新值不被旧值覆盖', () {
      final String id = newId();
      // U2 先到（create 还在重试 ⇒ 行不存在 ⇒ upsert 建档）
      final SyncResponse u2 = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 1,
          payload: {'name': '新价', 'sell_price': 1150},
        ),
        now: now(),
      );
      expect(u2.status, SyncStatus.applied, reason: u2.reason);
      expect(
        ProductDao(db).findById(id)!.syncVersion,
        2,
        reason: 'C-1：upsert 接手 base ⇒ 1 + 1',
      );

      // U1 后到（旧编辑，base 0）
      final SyncResponse u1 = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'name': '旧价', 'sell_price': 1200},
        ),
        now: now(),
      );
      expect(
        u1.status,
        SyncStatus.conflict,
        reason: 'C-1：旧编辑必须被挡住（从前 v0 == base0 会让它覆盖新值）',
      );
      expect(u1.serverState!['sell_price'], 1150);
      expect(
        ProductDao(db).findById(id)!.sellPrice,
        1150,
        reason: '主机值 = 新值（U2）',
      );
    });

    test('C-1 分支 B：U1(base 0) 先到、U2(base 1) 后到 ⇒ 收敛到新值', () {
      final String id = newId();
      final SyncResponse u1 = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'name': '旧价', 'sell_price': 1200},
        ),
        now: now(),
      );
      expect(u1.status, SyncStatus.applied, reason: u1.reason);
      expect(ProductDao(db).findById(id)!.syncVersion, 1);

      final SyncResponse u2 = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 1,
          payload: {'name': '新价', 'sell_price': 1150},
        ),
        now: now(),
      );
      expect(u2.status, SyncStatus.applied, reason: u2.reason);
      final Product saved = ProductDao(db).findById(id)!;
      expect(saved.sellPrice, 1150, reason: '后到的更新编辑生效');
      expect(saved.syncVersion, 2);
    });

    test('C-1：两种顺序终态相同（都收敛到 11.50）', () {
      // 序列元素 = (base_version, sell_price)
      int runOrder(List<MapEntry<int, int>> sequence) {
        final String id = newId();
        for (final MapEntry<int, int> step in sequence) {
          server.handle(
            opMaster(
              'products',
              id,
              SyncOpType.updateMasterData,
              baseVersion: step.key,
              payload: <String, Object?>{
                'name': 'C-1 商品',
                'sell_price': step.value,
              },
            ),
            now: now(),
          );
        }
        return ProductDao(db).findById(id)!.sellPrice;
      }

      expect(
        runOrder(<MapEntry<int, int>>[
          const MapEntry<int, int>(1, 1150), // 新编辑先到
          const MapEntry<int, int>(0, 1200), // 旧编辑后到
        ]),
        1150,
        reason: 'U2 → U1：旧编辑被 conflict 挡住',
      );
      expect(
        runOrder(<MapEntry<int, int>>[
          const MapEntry<int, int>(0, 1200), // 旧编辑先到
          const MapEntry<int, int>(1, 1150), // 新编辑后到
        ]),
        1150,
        reason: 'U1 → U2：版本匹配，新编辑生效',
      );
    });

    test('C-1 回归：create 仍写 v0（无 base_version）', () {
      final String id = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.createMasterData,
          payload: {'name': '新商品', 'sell_price': 100},
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.applied, reason: response.reason);
      expect(
        ProductDao(db).findById(id)!.syncVersion,
        0,
        reason: 'C-1 修正：create 没有 base_version ⇒ 仍从 0 起（不是 1）',
      );
    });

    test('乱序收敛：update 先到 ⇒ 建档；create 后到 ⇒ already_exists，只有一行', () {
      final String id = newId();
      // ① update 先到（create 进重试被排到后面 —— 正是 §CV·3 要消除的乱序）
      final SyncResponse first = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'name': '张三', 'sell_price': 100},
        ),
        now: now(),
      );
      expect(first.status, SyncStatus.applied, reason: first.reason);

      // ② create 后到 ⇒ 已存在
      final SyncResponse second = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.createMasterData,
          payload: {'name': '张三', 'code': 'P0042', 'sell_price': 100},
        ),
        now: now(),
      );
      expect(second.status, SyncStatus.alreadyExists);

      final int rows =
          db.raw.select(
                'SELECT COUNT(*) AS n FROM products WHERE id = ?',
                <Object?>[id],
              ).first['n']!
              as int;
      expect(rows, 1, reason: 'upsert + already_exists ⇒ 收敛到一行');
    });

    test('upsert 遇缺必填（name）⇒ rejected 且回执不含 SQL / 表名', () {
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {
            'sell_price': 1, // 缺 name（NOT NULL）
          },
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      // 通用术语走**共用表**（core 的 `forbiddenDevTermsInUserText`）—— 单一来源；
      // 表名是**模块特有** ⇒ `extra`（§CV·十三·六）
      final String reason = response.reason ?? '';
      expect(reason, isNotEmpty, reason: 'rejected 必须给一句中文');
      expectNoDevTerms(reason, extra: <String>['products']);
    });

    // §CS·五 裁定 ①（2026-10-08）：**系统生成的字段一律以主机为准**。
    test('payload 里的 code **一律丢弃**（客户端拿到的是被改派前的过期值）', () {
      final String keep = syncProduct(code: 'P810');
      final String other = syncProduct(code: 'P811');

      // 用**别人正在用**的 code 去 update —— 修复前这会撞 `code UNIQUE` ⇒
      // rejected + 指数退避重试到死信（这张编辑永远补不上）
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          other,
          SyncOpType.updateMasterData,
          baseVersion: 0,
          payload: {'code': 'P810', 'sell_price': 999},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      final Product saved = ProductDao(db).findById(other)!;
      expect(saved.code, 'P811', reason: '系统生成的字段以主机为准');
      expect(saved.sellPrice, 999, reason: '其它字段照常更新');
      expect(saved.syncVersion, 1);
      expect(
        ProductDao(db).findById(keep)!.code,
        'P810',
        reason: '别人的编码一个字都不许动',
      );
    });
  });

  // ============================================================ 内部错误的回执口径
  //
  // §CS·五 裁定 ③：领域异常**先分类再回一句中文**；原始异常只进日志。
  // 修复前是 `'操作失败：$error'` —— `SqliteException.toString()` 带着整条 SQL
  // 与绑定参数，等于把客户端 payload 原样回传（M15 同一类问题）。
  group('内部错误的回执口径（§CS·五 ③）', () {
    test('约束冲突 ⇒ 中文原因；原始异常只走 onInternalError', () {
      final List<String> labels = <String>[];
      final List<Object> logged = <Object>[];
      final SyncServer logging = SyncServer(
        db,
        onInternalError: (String label, Object error, StackTrace stack) {
          labels.add(label);
          logged.add(error);
        },
      );

      // products.name 是 NOT NULL ⇒ 缺 name 触发 SQLITE_CONSTRAINT_NOTNULL
      final SyncResponse response = logging.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 'P820'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      final String reason = response.reason ?? '';
      expect(reason, contains('不完整或不合法'), reason: reason);
      // 通用术语（`constraint` / `INSERT` / `SqliteException` …）走**共用表**；
      // **表名**与 SQLite **方言词**是模块特有 ⇒ `extra`（§CV·十三·六）
      expectNoDevTerms(
        reason,
        extra: <String>['products', 'Sqlite', 'NOT NULL'],
      );

      // 原始异常（含 SQL 细节）走日志
      expect(logged, hasLength(1));
      expect(
        logged.single.toString().toLowerCase(),
        contains('constraint'),
        reason: '原始异常进日志 —— 那才是排障要看的东西',
      );
      expect(labels, hasLength(1));
    });

    test('没给 onInternalError 也不崩（测试 / 自检默认场景）', () {
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          newId(),
          SyncOpType.createMasterData,
          payload: {'code': 'P821'},
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.rejected);
      expect(response.reason, isNotEmpty);
    });
  });

  group('deleteMasterData', () {
    test('applied，是软删（is_active = 0），行还在', () {
      final String id = syncProduct(code: 'P920');

      final SyncResponse response = server.handle(
        opMaster('products', id, SyncOpType.deleteMasterData),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      expect(ProductDao(db).findById(id)!.isActive, isFalse);
      expect(countOf('products'), 1, reason: '从不 DELETE');
    });

    test('已删 → already_exists（幂等）', () {
      final String id = syncProduct(code: 'P921');
      final SyncOperation op = opMaster(
        'products',
        id,
        SyncOpType.deleteMasterData,
      );

      expect(server.handle(op, now: now()).status, SyncStatus.applied);
      expect(server.handle(op, now: now()).status, SyncStatus.alreadyExists);
      expect(ProductDao(db).findById(id)!.syncVersion, 1, reason: '不再 +1');
    });

    test('payload 含 id 以外的字段 → rejected', () {
      final String id = syncProduct(code: 'P922');
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.deleteMasterData,
          payload: {'name': '改个名'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unwritableColumn);
      expect(ProductDao(db).findById(id)!.isActive, isTrue);
    });

    test('目标不存在 → **already_exists（幂等，不再 rejected）**', () {
      final SyncResponse response = server.handle(
        opMaster('products', newId(), SyncOpType.deleteMasterData),
        now: now(),
      );

      expect(response.status, SyncStatus.alreadyExists);
      // #21 裁定（2026-10-09）：目标不在主机上 ⇒ **不是错误**（多半是另一台
    });
  });

  // ============================================================ documentAction

  // 3b-2（2026-10-24，业务审查 §3.5-1）：**单号只由主机分配** ——
  // 客户端发来的 `doc_no` 从前会被原样采用（`documents` 可写列里有它），
  // 与「单号主机生成」不一致，还能撞 UNIQUE 变成内部错误。
  group('3b-2 客户端不能指定单号', () {
    test('payload 带正式号 ⇒ 落库的是主机号（≠ 客户端那个）', () {
      final String id = newId();
      final String partyId = syncParty();
      final String productId = syncProduct(code: 'P977');
      final SyncResponse response = server.handle(
        SyncOperation(
          entity: Schema.documents,
          entityId: id,
          operation: SyncOpType.createDocument,
          payload: <String, Object?>{
            'document': <String, Object?>{
              'id': id,
              'doc_no': 'XS20260101-001', // 客户端硬塞
              'doc_type': 'sale',
              'status': 'confirmed',
              'party_id': partyId,
              'total_amount': 100,
              'occurred_at': now(),
            },
            'lines': <Object?>[
              <String, Object?>{
                'id': newId(),
                'document_id': id,
                'product_id': productId,
                'quantity': 1,
                'unit_price': 100,
                'amount': 100,
              },
            ],
          },
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.applied, reason: response.reason);
      final Document saved = DocumentDao(db).findById(id)!;
      expect(
        saved.docNo,
        isNot('XS20260101-001'),
        reason: '3b-2：客户端指定的单号必须被丢弃',
      );
      expect(saved.docNo, startsWith('XS'), reason: '主机按自己的规则生成');
    });
  });

  group('documentAction（R-3 已裁定：mark_delivered）', () {
    test('in_transit → applied，单据落到 delivered（R-3.1：归约为状态判定）', () {
      final String p = syncProduct();
      final String party = syncParty();
      final Document delivery = pending(
        type: DocType.delivery,
        partyId: party,
        totalAmount: 1000,
      );
      expect(
        server
            .handle(
              opCreateDocument(
                delivery,
                lines: oneLine(delivery.id, p, 2, 500),
              ),
              now: now(),
            )
            .status,
        SyncStatus.applied,
      );
      expect(
        DocumentDao(db).findById(delivery.id)!.status,
        DocStatus.inTransit,
        reason: '送货单一律以 in_transit 起步',
      );

      final SyncResponse response = server.handle(
        SyncOperation(
          entity: Schema.documents,
          entityId: delivery.id,
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{
            'action': 'mark_delivered',
            'occurred_at': now(),
          },
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.applied, reason: response.reason);
      expect(
        DocumentDao(db).findById(delivery.id)!.status,
        DocStatus.delivered,
      );
    });

    test('已是 delivered → already_exists（重复签收是 no-op，R-3.1）', () {
      final String p = syncProduct();
      final String party = syncParty();
      final Document delivery = pending(
        type: DocType.delivery,
        partyId: party,
        totalAmount: 1000,
      );
      expect(
        server
            .handle(
              opCreateDocument(
                delivery,
                lines: oneLine(delivery.id, p, 2, 500),
              ),
              now: now(),
            )
            .status,
        SyncStatus.applied,
      );
      final SyncOperation action = SyncOperation(
        entity: Schema.documents,
        entityId: delivery.id,
        operation: SyncOpType.documentAction,
        payload: <String, Object?>{'action': 'mark_delivered'},
      );

      expect(server.handle(action, now: now()).status, SyncStatus.applied);
      expect(
        server.handle(action, now: now()).status,
        SyncStatus.alreadyExists,
      );
    });

    test('cancelled 收到签收 → conflict + server_state（R-3.4：状态不匹配，'
        '让客户端自动对齐，不是 rejected）', () {
      final String p = syncProduct();
      final String party = syncParty();
      final Document delivery = pending(
        type: DocType.delivery,
        partyId: party,
        totalAmount: 1000,
      );
      expect(
        server
            .handle(
              opCreateDocument(
                delivery,
                lines: oneLine(delivery.id, p, 2, 500),
              ),
              now: now(),
            )
            .status,
        SyncStatus.applied,
      );
      // 取消（主机本地路径 —— v1 没有 cancel 动作，R-3.5）
      DocumentDao(db).updateStatusAndPaid(
        id: delivery.id,
        status: DocStatus.cancelled,
        updatedAt: now(),
      );

      final SyncResponse response = server.handle(
        SyncOperation(
          entity: Schema.documents,
          entityId: delivery.id,
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{'action': 'mark_delivered'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.conflict);
      expect(response.serverState, isNotNull);
      expect(
        response.serverState!['status'],
        DocStatus.cancelled.wire,
        reason: 'server_state 必须带主机当前状态 —— 客户端拿它对齐',
      );
      expect(
        DocumentDao(db).findById(delivery.id)!.status,
        DocStatus.cancelled,
        reason: 'conflict 不改主机状态',
      );
    });

    test('未知动作名 → rejected + unknown_action（R-3.4：规则不允许）', () {
      final SyncResponse response = server.handle(
        const SyncOperation(
          entity: Schema.documents,
          entityId: 'd-x',
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{'action': 'un_cancel'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.unknownAction);
    });

    test('payload 含未知字段 / action 缺失 → rejected', () {
      final SyncResponse extra = server.handle(
        const SyncOperation(
          entity: Schema.documents,
          entityId: 'd-x',
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{
            'action': 'mark_delivered',
            'note': '自带的字段',
          },
        ),
        now: now(),
      );
      expect(extra.status, SyncStatus.rejected);
      expect(extra.reasonCode, RejectCode.unknownField);

      final SyncResponse noAction = server.handle(
        const SyncOperation(
          entity: Schema.documents,
          entityId: 'd-x',
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{'occurred_at': 1},
        ),
        now: now(),
      );
      expect(noAction.status, SyncStatus.rejected);
      expect(noAction.reasonCode, RejectCode.missingField);
    });

    test('purchase 单收到签收 → rejected（规则不允许：docType 不适用）', () {
      final String p = syncProduct();
      final String party = syncParty();
      final Document purchase = pending(
        type: DocType.purchase,
        partyId: party,
        totalAmount: 1000,
      );
      expect(
        server
            .handle(
              opCreateDocument(
                purchase,
                lines: oneLine(purchase.id, p, 10, 100),
              ),
              now: now(),
            )
            .status,
        SyncStatus.applied,
      );

      final SyncResponse response = server.handle(
        SyncOperation(
          entity: Schema.documents,
          entityId: purchase.id,
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{'action': 'mark_delivered'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.actionNotApplicable);
    });

    test('单据不存在 → rejected', () {
      final SyncResponse response = server.handle(
        const SyncOperation(
          entity: Schema.documents,
          entityId: 'd-missing',
          operation: SyncOpType.documentAction,
          payload: <String, Object?>{'action': 'mark_delivered'},
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      expect(response.reasonCode, RejectCode.targetMissing);
    });
  });

  // ============================================================ 白名单

  group('白名单（纪律 10）', () {
    test('业务表（stock_ledger）不在可写白名单 → rejected', () {
      final SyncResponse response = server.handle(
        const SyncOperation(
          entity: 'stock_ledger',
          entityId: 's-1',
          operation: SyncOpType.createMasterData,
        ),
        now: now(),
      );

      expect(response.status, SyncStatus.rejected);
      // §CV·十五（2026-10-09）：白名单守卫生成的文案改走**通用回执**
      // （协议违反 = 客户端 bug，用户修不了 ⇒ 细节只进主机日志）。
      // ⚠️ 这条断言因此**失去了「分支区分」能力** —— 正是 §AR·二 #21
      // 要加 `reason_code` 的理由；届时这里改成 `expect(response.reasonCode, …)`。
      expect(response.reason, malformedSyncRequestReason);
      expect(response.reasonCode, RejectCode.notWritableTable);
    });

    test('任意表名都进不来（schemas / sqlite_master）', () {
      for (final String entity in <String>[
        'sqlite_master',
        'document_lines',
        'x',
      ]) {
        final SyncResponse response = server.handle(
          SyncOperation(
            entity: entity,
            entityId: 'i-1',
            operation: SyncOpType.createMasterData,
          ),
          now: now(),
        );
        expect(response.status, SyncStatus.rejected, reason: entity);
      }
    });
  });

  // ============================================================ 批量

  group('push 批量', () {
    test('逐条独立：一条被拒不拖累其它条目', () {
      final String p = newId();
      final String party = syncParty();
      final Document good = pending(
        type: DocType.purchase,
        partyId: party,
        totalAmount: 100,
      );

      final List<SyncResponse> results = server.push(<SyncOperation>[
        opMaster(
          'products',
          p,
          SyncOpType.createMasterData,
          payload: {'code': 'P930', 'name': '商品'},
        ),
        // 中间夹一条必然失败的
        const SyncOperation(
          entity: 'nope',
          entityId: 'bad',
          operation: SyncOpType.createMasterData,
        ),
        opCreateDocument(good, lines: oneLine(good.id, p, 1, 100)),
      ], now: now());

      expect(results, hasLength(3));
      expect(results[0].status, SyncStatus.applied);
      expect(results[1].status, SyncStatus.rejected);
      expect(results[2].status, SyncStatus.applied, reason: results[2].reason);
      expect(countOf('documents'), 1);
    });

    test('回执按 entity_id 配对（顺序无关）', () {
      final String a = newId();
      final String b = newId();
      final List<SyncResponse> results = server.push(<SyncOperation>[
        opMaster(
          'products',
          a,
          SyncOpType.createMasterData,
          payload: {'code': 'PA', 'name': 'A'},
        ),
        opMaster(
          'products',
          b,
          SyncOpType.createMasterData,
          payload: {'code': 'PB', 'name': 'B'},
        ),
      ], now: now());

      expect(
        <String>{for (final SyncResponse r in results) r.entityId},
        <String>{a, b},
      );
    });
  });

  // ============================================================ 拉取

  group('pull', () {
    test('空库 → 9 个实体都空，8 个游标原样返回', () {
      final SyncPullResult result = server.pull();

      // 实体清单只从 SyncPullResult.entityNames 取 —— 加实体时改那儿一处，
      // 「拉了几个」与「拉的是哪几个」不会各说各话
      expect(result.entities.keys.toSet(), SyncPullResult.entityNames.toSet());
      expect(SyncPullResult.entityNames, hasLength(9));
      for (final String entity in SyncPullResult.entityNames) {
        expect(result.entities[entity], isEmpty, reason: entity);
      }

      expect(result.nextCursors.keys.toSet(), SyncCursorKeys.all.toSet());
      // 流水表：整数字符串游标
      for (final String key in <String>[
        SyncCursorKeys.stock,
        SyncCursorKeys.money,
        SyncCursorKeys.party,
        SyncCursorKeys.settle,
      ]) {
        expect(result.nextCursors[key], '0', reason: key);
      }
      // documents 与主数据：复合游标
      for (final String key in <String>[
        SyncCursorKeys.doc,
        SyncCursorKeys.products,
        SyncCursorKeys.parties,
        SyncCursorKeys.accounts,
      ]) {
        expect(result.nextCursors[key], '0|', reason: key);
      }
    });

    test('拉到的行就是 wire 形态（列名 = 数据库列名）', () {
      final String p = syncProduct(code: 'P940');
      final String party = syncParty();
      syncPurchase(p, party, 4, 100);

      final SyncPullResult result = server.pull();
      final Map<String, Object?> row = result.entities['stock_ledger']!.single;

      expect(row['product_id'], p);
      expect(row['quantity'], 4);
      expect(row['total_cost'], 400);
      expect(row['seq_no'], 1);
      expect(row.containsKey('unit_cost'), isTrue);
    });

    test('流水游标是 seq_no，取回 next 后再拉为空（增量）', () {
      final String p = syncProduct(code: 'P941');
      final String party = syncParty();
      syncPurchase(p, party, 3, 100);

      final SyncPullResult first = server.pull();
      expect(first.countOf('stock_ledger'), 1);
      expect(first.nextCursors[SyncCursorKeys.stock], '1');

      final SyncPullResult second = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
      );
      expect(second.countOf('stock_ledger'), 0, reason: '没有新流水');
      expect(second.nextCursors[SyncCursorKeys.stock], '1');
    });

    test('documents 游标是 "<created_at>|<id>"，与 §七 的排序一致', () {
      final String p = syncProduct(code: 'P942');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);

      final SyncPullResult result = server.pull();
      final String cursor = result.nextCursors[SyncCursorKeys.doc]!;

      expect(cursor, contains('|'));
      final SyncCursor parsed = SyncCursor.parse(cursor);
      final Map<String, Object?> last = result.entities['documents']!.last;
      expect(parsed.stamp, last['created_at']);
      expect(parsed.id, last['id']);
    });

    test('documents 增量：next 之后不再返回同一行', () {
      final String p = syncProduct(code: 'P943');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);

      final SyncPullResult first = server.pull();
      expect(first.countOf('documents'), 1);

      final SyncPullResult second = server.pull(
        docSince: first.nextCursors[SyncCursorKeys.doc]!,
      );
      expect(second.countOf('documents'), 0);
    });

    test('limit 生效，且游标保证推进（同一 created_at 的多行不丢也不重复）', () {
      final String p = syncProduct(code: 'P944');
      final String party = syncParty();

      // 连开 3 张单 —— 主单 created_at 都是「主机收到的 now」，
      // 这里刻意用一个固定 now，制造同一毫秒多行
      final int stamp = now();
      for (int i = 0; i < 3; i++) {
        final Document d = pending(
          type: DocType.purchase,
          partyId: party,
          totalAmount: 100,
        );
        final SyncResponse response = server.handle(
          opCreateDocument(d, lines: oneLine(d.id, p, 1, 100)),
          now: stamp,
        );
        expect(response.status, SyncStatus.applied, reason: response.reason);
      }

      final Set<String> seen = <String>{};
      String cursor = '';
      for (int page = 0; page < 10; page++) {
        final SyncPullResult result = server.pull(docSince: cursor, limit: 1);
        final List<Map<String, Object?>> rows = result.entities['documents']!;
        if (rows.isEmpty) break;
        seen.add(rows.single['id']! as String);
        final String next = result.nextCursors[SyncCursorKeys.doc]!;
        expect(next, isNot(cursor), reason: '游标必须推进，否则会死循环');
        cursor = next;
      }
      expect(seen, hasLength(3), reason: '同一 created_at 的 3 行都被取到且不重复');
    });

    test('游标格式错误 → 抛 FormatException（HTTP 层应映射成 400）', () {
      expect(
        () => server.pull(docSince: 'not-a-cursor'),
        throwsFormatException,
      );
      expect(() => server.pull(stockSince: 'x'), throwsFormatException);
    });

    test('document_lines 随主单同页返回，且没有 line_since 游标', () {
      final String p = syncProduct(code: 'P945');
      final String party = syncParty();
      syncPurchase(p, party, 2, 100);

      final SyncPullResult result = server.pull();

      expect(result.countOf('documents'), 1);
      expect(result.countOf('document_lines'), 1, reason: '明细随主单走');
      expect(
        result.entities['document_lines']!.single['document_id'],
        result.entities['documents']!.single['id'],
      );
      expect(
        result.nextCursors.keys.toSet(),
        <String>{
          SyncCursorKeys.stock,
          SyncCursorKeys.money,
          SyncCursorKeys.party,
          SyncCursorKeys.settle,
          SyncCursorKeys.doc,
          SyncCursorKeys.products,
          SyncCursorKeys.parties,
          SyncCursorKeys.accounts,
        },
        reason: '明细没有独立游标 —— §8.2 的 doc_since 已经覆盖它',
      );

      final SyncPullResult next = server.pull(
        docSince: result.nextCursors[SyncCursorKeys.doc]!,
      );
      expect(next.countOf('document_lines'), 0, reason: '明细不会重复出现');
    });

    test('明细不按 limit 截断：limit=1 时该主单的 3 条明细都在', () {
      final String p = syncProduct(code: 'P946');
      final String party = syncParty();
      final Document purchase = pending(
        type: DocType.purchase,
        partyId: party,
        totalAmount: 300,
      );

      final SyncResponse response = server.handle(
        opCreateDocument(
          purchase,
          lines: <DocumentLine>[
            DocumentLine.create(
              documentId: purchase.id,
              productId: p,
              quantity: 1,
              unitPrice: 100,
            ),
            DocumentLine.create(
              documentId: purchase.id,
              productId: p,
              quantity: 1,
              unitPrice: 100,
            ),
            DocumentLine.create(
              documentId: purchase.id,
              productId: p,
              quantity: 1,
              unitPrice: 100,
            ),
          ],
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.applied, reason: response.reason);

      final SyncPullResult result = server.pull(limit: 1);
      expect(result.countOf('documents'), 1);
      expect(
        result.countOf('document_lines'),
        3,
        reason: '截断明细会造出「有主单但明细不全」的镜像',
      );
    });

    // 「不按 limit 截断」**不等于**「可以越过本页主单的边界」：
    // 明细必须恰好是本页那批主单的明细。修复前明细查询没有 `LIMIT`，
    // 于是每页都带上后面所有主单的明细（第 1 页就返回全量明细）。
    test('明细不越过本页主单的边界：limit=1 时不含后面主单的明细', () {
      final String p = syncProduct(code: 'P947');
      final String party = syncParty();
      for (int i = 0; i < 3; i++) {
        syncPurchase(p, party, 1, 100);
      }

      final SyncPullResult result = server.pull(limit: 1);

      expect(result.countOf('documents'), 1);
      expect(
        result.countOf('document_lines'),
        1,
        reason: 'limit=1 只该返回那 1 张主单的明细，不是全部 3 条',
      );
      expect(
        result.entities['document_lines']!.single['document_id'],
        result.entities['documents']!.single['id'],
        reason: '明细的 document_id 必须指向本页返回的主单',
      );
    });

    // ---------------------------------------------- 主数据（R-13 方案 A）

    test('主数据随 pull 返回，游标是 "<updated_at>|<id>"，且返回全部列', () {
      final String p = syncProduct(code: 'P950', costPrice: 100);

      final SyncPullResult result = server.pull();
      final Map<String, Object?> row = result.entities['products']!.single;

      expect(row['id'], p);
      expect(
        row['sync_version'],
        0,
        reason: '必须给 sync_version —— 客户端下次 update 要拿它当 base_version',
      );
      expect(row.containsKey('updated_at'), isTrue, reason: '游标列必须在响应里');

      final SyncCursor parsed = SyncCursor.parse(
        result.nextCursors[SyncCursorKeys.products]!,
      );
      expect(parsed.stamp, row['updated_at']);
      expect(parsed.id, row['id']);
    });

    test('A 改了价格 → B 带游标 pull 就能拿到新价（R-13 的核心场景）', () {
      final String p = syncProduct(code: 'P951', costPrice: 100);

      // B 首次全量拉取，记下游标
      final SyncPullResult bFirst = server.pull();
      expect(bFirst.entities['products']!.single['cost_price'], 100);

      // A 改价
      final SyncResponse update = server.handle(
        opMaster(
          'products',
          p,
          SyncOpType.updateMasterData,
          payload: <String, Object?>{'cost_price': 120},
          baseVersion: 0,
        ),
        now: now(),
      );
      expect(update.status, SyncStatus.applied, reason: update.reason);

      // B 增量拉取
      final SyncPullResult bSecond = server.pull(
        productsSince: bFirst.nextCursors[SyncCursorKeys.products]!,
      );
      expect(bSecond.entities['products']!, hasLength(1), reason: '改动必须可见');
      final Map<String, Object?> changed = bSecond.entities['products']!.single;
      expect(changed['cost_price'], 120);
      expect(changed['sync_version'], 1, reason: '乐观锁计数 +1');
      expect(
        changed['updated_at'],
        greaterThan(bFirst.entities['products']!.single['updated_at'] as int),
      );
    });

    test('未改动的主数据不会重复出现在增量页里', () {
      final String kept = syncProduct(code: 'P952');
      final SyncPullResult first = server.pull();
      final String cursor = first.nextCursors[SyncCursorKeys.products]!;

      final SyncPullResult second = server.pull(productsSince: cursor);
      expect(second.entities['products'], isEmpty, reason: '没有改动就没有行');
      expect(second.nextCursors[SyncCursorKeys.products], cursor);
      expect(kept, isNotEmpty);
    });

    test('软删的行照常返回（客户端据此在本地标记删除）', () {
      final String p = syncProduct(code: 'P953');
      final SyncPullResult before = server.pull();

      final SyncResponse deleted = server.handle(
        opMaster('products', p, SyncOpType.deleteMasterData),
        now: now(),
      );
      expect(deleted.status, SyncStatus.applied, reason: deleted.reason);

      final SyncPullResult after = server.pull(
        productsSince: before.nextCursors[SyncCursorKeys.products]!,
      );
      expect(
        after.entities['products']!,
        hasLength(1),
        reason: '软删必须可见，否则客户端永远不知道',
      );
      expect(after.entities['products']!.single['is_active'], 0);
    });

    test('从未见过该商品的新客户端：全量首拉就能拿到 is_active = 0 的行', () {
      final String p = syncProduct(code: 'P954');
      server.handle(
        opMaster('products', p, SyncOpType.deleteMasterData),
        now: now(),
      );

      final SyncPullResult fresh = server.pull(); // 无游标 = 全量
      expect(fresh.entities['products']!, hasLength(1));
      expect(fresh.entities['products']!.single['is_active'], 0);
    });

    test('同一毫秒内多次更新 → (updated_at, id) 游标不丢行、不重复、必推进', () {
      final int stamp = now();
      const int count = 3;

      for (int i = 0; i < count; i++) {
        final String id = newId();
        final SyncResponse response = server.handle(
          opMaster(
            'products',
            id,
            SyncOpType.createMasterData,
            payload: <String, Object?>{'code': 'P96$i', 'name': '商品$i'},
          ),
          now: stamp, // ← 刻意同一毫秒
        );
        expect(response.status, SyncStatus.applied, reason: response.reason);
      }

      final Set<String> seen = <String>{};
      String cursor = '';
      for (int page = 0; page < 10; page++) {
        final SyncPullResult result = server.pull(
          productsSince: cursor,
          limit: 1,
        );
        final List<Map<String, Object?>> rows = result.entities['products']!;
        if (rows.isEmpty) break;
        seen.add(rows.single['id']! as String);
        final String next = result.nextCursors[SyncCursorKeys.products]!;
        expect(next, isNot(cursor), reason: '游标必须推进，否则会死循环');
        cursor = next;
      }
      expect(seen, hasLength(count), reason: '同一 updated_at 的行都被取到且不重复');
    });

    test('主数据游标格式错误 → 抛 FormatException', () {
      expect(() => server.pull(productsSince: 'oops'), throwsFormatException);
    });

    // ---- has_more（2026-10-07，docs/reply.md §1 / §2）----

    test('has_more：本页取满 limit ⇒ true；**一路拉到底** ⇒ false', () {
      final String p = syncProduct(code: 'P950');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);
      syncPurchase(p, party, 1, 100);

      final SyncPullResult full = server.pull(limit: 1);
      expect(full.hasMore, isTrue, reason: 'stock_ledger 有两行、limit=1 ⇒ 还有下一页');

      // ⚠️ **不要硬编码「推哪几路」**（我第一版就错在这里）：一次采购同时写
      // `stock_ledger` + `party_ledger`，还有主数据等多路，各自独立推进。
      // 真正要钉的是**契约**：按 `next_cursors` 循环拉，`has_more` 必须在
      // 有限步内收敛为 false（客户端的终止条件就是它）。
      Map<String, String> cursors = full.nextCursors;
      bool hasMore = full.hasMore;
      int steps = 0;
      while (hasMore && steps < 20) {
        final SyncPullResult page = server.pull(
          stockSince: cursors[SyncCursorKeys.stock]!,
          moneySince: cursors[SyncCursorKeys.money]!,
          partySince: cursors[SyncCursorKeys.party]!,
          settleSince: cursors[SyncCursorKeys.settle]!,
          docSince: cursors[SyncCursorKeys.doc]!,
          productsSince: cursors[SyncCursorKeys.products]!,
          partiesSince: cursors[SyncCursorKeys.parties]!,
          accountsSince: cursors[SyncCursorKeys.accounts]!,
          limit: 1,
        );
        cursors = page.nextCursors;
        hasMore = page.hasMore;
        steps++;
      }

      expect(
        hasMore,
        isFalse,
        reason: '按游标循环一定能在有限步内拉到底（共 $steps 步）—— 否则客户端会永远「同步中」',
      );
      expect(steps, greaterThan(0), reason: '确实翻过页，不是一步就完');
    });

    test('has_more 对每个分页实体独立判定（任一取满即为真）', () {
      final String p = syncProduct(code: 'P951');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);
      syncPurchase(p, party, 1, 100);

      // limit=2：两张主单刚好取满 ⇒ 说「还有」
      final SyncPullResult result = server.pull(limit: 2);
      expect(result.countOf('documents'), 2);
      expect(result.hasMore, isTrue);
    });

    // ---- 最近更新窗口（docs/reply.md §1 甲方案，2026-10-07）----

    test('窗口：签收 / 收款只改 updated_at，主分页看不见，窗口能看见', () {
      final String p = syncProduct(code: 'P952');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);

      final SyncPullResult first = server.pull();
      final Map<String, Object?> doc = first.entities['documents']!.single;
      final String docId = doc['id']! as String;
      final int createdAt = doc['created_at']! as int;
      // 客户端已拉到这张单 ⇒ 它的 created_at 就是游标
      final String docCursor = first.nextCursors[SyncCursorKeys.doc]!;

      // 主机事后收款（只改 status / paid_amount / updated_at）
      final int later = createdAt + 60000;
      db.raw.execute(
        'UPDATE documents SET status = ?, paid_amount = ?, updated_at = ? '
        'WHERE id = ?',
        <Object?>['settled', 100, later, docId],
      );

      // ① 不带窗口：主分页按 created_at，**看不到**这次变化（老行为）
      final SyncPullResult plain = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        docSince: docCursor,
      );
      expect(
        plain.countOf('documents'),
        0,
        reason: 'created_at 没变 ⇒ 老协议确实感知不到状态变化（审查 #7 的根因）',
      );

      // ② 带窗口：按 updated_at 取回这一行
      final SyncPullResult windowed = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        docSince: docCursor,
        docUpdatedSince: later - 1000,
      );
      final Map<String, Object?> refreshed =
          windowed.entities['documents']!.single;
      expect(refreshed['id'], docId);
      expect(refreshed['status'], 'settled');
      expect(refreshed['paid_amount'], 100);
    });

    // P2 #11（业务审查 §3.7）：窗口只并主单、**不并明细**，而 `document_lines`
    // 没有独立游标 ⇒ 只经窗口到达的主单在客户端**永久缺明细**（点开是空单）。
    test('P2 #11：只经窗口到达的主单也要带上明细', () {
      final String p = syncProduct(code: 'P954');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);

      // ① 基线：主分页带明细
      final SyncPullResult first = server.pull();
      expect(first.entities['document_lines'], isNotEmpty);

      // ② 主分页推到底（docSince = 游标 ⇒ documents 主分页 0 行），
      //    窗口（updated_at）仍覆盖这张单 ⇒ 它**只经窗口**到达
      final SyncPullResult windowOnly = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        moneySince: first.nextCursors[SyncCursorKeys.money]!,
        partySince: first.nextCursors[SyncCursorKeys.party]!,
        settleSince: first.nextCursors[SyncCursorKeys.settle]!,
        docSince: first.nextCursors[SyncCursorKeys.doc]!,
        productsSince: first.nextCursors[SyncCursorKeys.products]!,
        partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
        accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
        docUpdatedSince: 0,
      );

      expect(
        windowOnly.entities['documents'],
        hasLength(1),
        reason: '前置：这张单只经窗口到达',
      );
      expect(
        windowOnly.entities['document_lines'],
        isNotEmpty,
        reason:
            'P2 #11：窗口并进来的主单必须补明细 —— '
            '`document_lines` 没有独立游标，漏了就永远拉不到',
      );
    });

    test('窗口不产生重复行：主分页与窗口同时命中同一单只出现一次', () {
      final String p = syncProduct(code: 'P953');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);

      // 无 docSince（全量）+ 窗口覆盖这张单 ⇒ 两条路径都命中
      final SyncPullResult withWindow = server.pull(docUpdatedSince: 0);
      final List<Map<String, Object?>> docs = withWindow.entities['documents']!;
      expect(docs, hasLength(1), reason: '按 id 去重，不许同一单出现两次');

      // ⚠️ **反向验证**（2026-10-07）：窗口是「尽力而为的补齐」，**不许**它成为
      // 分页信号 —— 否则一周内动过 ≥limit 张单的店会每次同步都「拉不完」。
      // 主分页已全部取完（docSince 推到最新）+ 窗口也覆盖 ⇒ has_more 必须是 false。
      final SyncPullResult steady = server.pull(
        stockSince: withWindow.nextCursors[SyncCursorKeys.stock]!,
        moneySince: withWindow.nextCursors[SyncCursorKeys.money]!,
        partySince: withWindow.nextCursors[SyncCursorKeys.party]!,
        settleSince: withWindow.nextCursors[SyncCursorKeys.settle]!,
        docSince: withWindow.nextCursors[SyncCursorKeys.doc]!,
        productsSince: withWindow.nextCursors[SyncCursorKeys.products]!,
        partiesSince: withWindow.nextCursors[SyncCursorKeys.parties]!,
        accountsSince: withWindow.nextCursors[SyncCursorKeys.accounts]!,
        docUpdatedSince: 0, // 窗口仍然覆盖那张单
        limit: 1, // 窗口里那张单足以「取满」一页
      );
      expect(
        steady.entities['documents'],
        hasLength(1),
        reason: '窗口仍然把这条最近动过的单带回来（状态变化要能同步到手机）',
      );
      expect(
        steady.hasMore,
        isFalse,
        reason: '窗口取满**不置** has_more —— 它只是补齐，下一次同步会重新覆盖窗口',
      );
    });

    // P0-3（业务审查 §3.1）：窗口按 updated_at **升序** + LIMIT 取的是窗口里
    // **最旧**的 N 条 ⇒ 忙店（一周动过 ≥limit 张单）最新的收款 / 签收状态
    // **永远排在队尾**补不进来 —— 手机显示旧欠款态，用户重复催款 / 重复收款。
    test('P0-3：窗口取满 ⇒ 返回**最新**的 N 条 + doc_window_truncated', () {
      final String p = syncProduct(code: 'P954');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);
      syncPurchase(p, party, 1, 200);
      syncPurchase(p, party, 1, 300);

      final SyncPullResult first = server.pull();
      final List<Map<String, Object?>> docs = first.entities['documents']!;
      expect(docs, hasLength(3));
      // 三张单各自改一个**递增**的 updated_at（模拟先后发生的状态变化）
      final List<String> ids = <String>[
        for (final Map<String, Object?> d in docs) d['id']! as String,
      ];
      final int base = docs.first['updated_at']! as int;
      for (int i = 0; i < ids.length; i++) {
        db.raw.execute(
          'UPDATE documents SET updated_at = ? WHERE id = ?',
          <Object?>[base + 1000 * (i + 1), ids[i]],
        );
      }

      // 主分页已到底（docSince 推进）⇒ 这一页只有窗口行；limit = 2
      final SyncPullResult page = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        moneySince: first.nextCursors[SyncCursorKeys.money]!,
        partySince: first.nextCursors[SyncCursorKeys.party]!,
        settleSince: first.nextCursors[SyncCursorKeys.settle]!,
        docSince: first.nextCursors[SyncCursorKeys.doc]!,
        productsSince: first.nextCursors[SyncCursorKeys.products]!,
        partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
        accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
        docUpdatedSince: 0,
        limit: 2,
      );

      final List<Map<String, Object?>> windowed = page.entities['documents']!;
      expect(windowed, hasLength(2), reason: '窗口 + limit = 2 ⇒ 只带回 2 条');
      final Set<String> got = <String>{
        for (final Map<String, Object?> d in windowed) d['id']! as String,
      };
      expect(got, contains(ids[2]), reason: 'P0-3：最新动过的那张单必须在 —— 升序取法会把它挤掉');
      expect(got, contains(ids[1]), reason: '次新的补上（最新的两条进窗口）');
      expect(
        got,
        isNot(contains(ids[0])),
        reason: '第一页只给最新两条；更旧的由**续页游标**接着取（不再靠下一轮重扫）',
      );
      expect(
        page.docWindowTruncated,
        isTrue,
        reason: '窗口取满一页 ⇒ 还有更新没带上 ⇒ 客户端不许清队列',
      );
    });

    // #55（2026-12-06 修）：旧式窗口**续页**。原实现只给「最新 limit 条」，
    // 队尾永远排在第 limit+1 位；现在主机给复合游标 `upper/floor/stamp|id`，
    // 并由 `has_more` 驱动客户端继续拉（旧客户端无需认识该字段，它整份回传游标表）。
    test('#55：limit=2、3 条递增更新 ⇒ 按续页游标多页拉完，三条全回', () {
      final String p = syncProduct(code: 'P9551');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);
      syncPurchase(p, party, 1, 200);
      syncPurchase(p, party, 1, 300);

      final SyncPullResult first = server.pull();
      final List<Map<String, Object?>> docs = first.entities[Schema.documents]!;
      final List<String> ids = <String>[
        for (final Map<String, Object?> d in docs) d['id']! as String,
      ];
      final int base = docs.first['updated_at']! as int;
      for (int i = 0; i < ids.length; i++) {
        db.raw.execute(
          'UPDATE documents SET updated_at = ? WHERE id = ?',
          <Object?>[base + 1000 * (i + 1), ids[i]],
        );
      }

      final Set<String> got = <String>{};
      SyncPullResult page = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        moneySince: first.nextCursors[SyncCursorKeys.money]!,
        partySince: first.nextCursors[SyncCursorKeys.party]!,
        settleSince: first.nextCursors[SyncCursorKeys.settle]!,
        docSince: first.nextCursors[SyncCursorKeys.doc]!,
        productsSince: first.nextCursors[SyncCursorKeys.products]!,
        partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
        accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
        docUpdatedSince: 0,
        limit: 2,
      );
      int pages = 1;
      for (;;) {
        for (final Map<String, Object?> d in page.entities[Schema.documents]!) {
          got.add(d['id']! as String);
        }
        final String? cursor = page.nextCursors[SyncCursorKeys.docWindow];
        expect(cursor, isNotNull, reason: '旧式窗口必须回一个续页游标');
        if (cursor!.startsWith('complete/')) break;
        expect(page.hasMore, isTrue, reason: '窗口没读完 ⇒ has_more 驱动客户端继续');
        expect(page.docWindowTruncated, isTrue);
        page = server.pull(
          stockSince: first.nextCursors[SyncCursorKeys.stock]!,
          moneySince: first.nextCursors[SyncCursorKeys.money]!,
          partySince: first.nextCursors[SyncCursorKeys.party]!,
          settleSince: first.nextCursors[SyncCursorKeys.settle]!,
          docSince: first.nextCursors[SyncCursorKeys.doc]!,
          productsSince: first.nextCursors[SyncCursorKeys.products]!,
          partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
          accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
          // 第 2 页起**不再带** doc_updated_since（旧客户端就是这样）
          docWindow: cursor,
          limit: 2,
        );
        pages++;
        expect(pages, lessThan(10), reason: '不能死循环');
      }
      expect(got, containsAll(ids), reason: '三条必须全回');
      expect(got.length, ids.length, reason: '不许重复');
      expect(page.docWindowTruncated, isFalse, reason: '本轮读完 ⇒ 允许清队列');
    });

    // ---- 阶段 A 其余用例（用户 reply.md §七·主机 1-7 + 状态机两条）----

    /// 把窗口里的单据 create 好，统一挪到「递增的 updated_at」，并返回 id 列表。
    List<String> bumpThree() {
      final String p = syncProduct(code: 'P9560');
      final String party = syncParty();
      syncPurchase(p, party, 1, 100);
      syncPurchase(p, party, 1, 200);
      syncPurchase(p, party, 1, 300);
      final List<Map<String, Object?>> docs = server
          .pull()
          .entities[Schema.documents]!;
      final List<String> ids = <String>[
        for (final Map<String, Object?> d in docs) d['id']! as String,
      ];
      final int base = docs.first['updated_at']! as int;
      for (int i = 0; i < ids.length; i++) {
        db.raw.execute(
          'UPDATE documents SET updated_at = ? WHERE id = ?',
          <Object?>[base + 1000 * (i + 1), ids[i]],
        );
      }
      return ids;
    }

    SyncPullResult pageAt(
      SyncPullResult first,
      String? cursor, {
      int limit = 2,
      int? since = 0,
    }) => server.pull(
      stockSince: first.nextCursors[SyncCursorKeys.stock]!,
      moneySince: first.nextCursors[SyncCursorKeys.money]!,
      partySince: first.nextCursors[SyncCursorKeys.party]!,
      settleSince: first.nextCursors[SyncCursorKeys.settle]!,
      docSince: first.nextCursors[SyncCursorKeys.doc]!,
      productsSince: first.nextCursors[SyncCursorKeys.products]!,
      partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
      accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
      docUpdatedSince: cursor == null ? 0 : since,
      docWindow: cursor,
      limit: limit,
    );

    test('#55-B：同毫秒多条 ⇒ 复合游标不漏、不重、不死循环', () {
      final List<String> ids = bumpThree();
      final int stamp =
          (db.raw
                  .select('SELECT updated_at FROM documents LIMIT 1')
                  .first['updated_at']!
              as int);
      // 三条**完全同一毫秒** —— 游标只带时间戳就会漏或死循环
      db.raw.execute('UPDATE documents SET updated_at = ?', <Object?>[stamp]);

      final SyncPullResult first = server.pull();
      final Set<String> got = <String>{};
      SyncPullResult page = pageAt(first, null);
      int pages = 0;
      for (;;) {
        got.addAll(<String>[
          for (final Map<String, Object?> d in page.entities[Schema.documents]!)
            d['id']! as String,
        ]);
        final String cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
        if (cursor.startsWith('complete/')) break;
        page = pageAt(first, cursor);
        pages++;
        expect(pages, lessThan(10), reason: '同毫秒必须靠 id 推进，否则死循环');
      }
      expect(got, containsAll(ids));
      expect(got.length, ids.length, reason: '同毫秒不许重复');
    });

    test('#55-C：窗口带出的主单必须有完整明细', () {
      bumpThree();
      final SyncPullResult first = server.pull();
      // 主分页已到底 ⇒ 这一页只剩窗口行
      final SyncPullResult page = pageAt(first, null);
      expect(page.entities[Schema.documents], isNotEmpty);
      final Set<String> windowIds = <String>{
        for (final Map<String, Object?> d in page.entities[Schema.documents]!)
          d['id']! as String,
      };
      final List<Map<String, Object?>> lines =
          page.entities[Schema.documentLines]!;
      expect(
        lines.where(
          (Map<String, Object?> l) => windowIds.contains(l['document_id']),
        ),
        hasLength(windowIds.length),
        reason: '窗口并进来的主单必须带明细，否则点开是空单',
      );
    });

    test('#55-D：主分页占满 limit ⇒ 窗口仍独立推进（允许 documents 超过 limit）', () {
      bumpThree();
      // limit=2：主分页本来就要 2 条，窗口另有 2 条 ⇒ 合并后可 > limit
      final SyncPullResult page = server.pull(limit: 2, docUpdatedSince: 0);
      expect(
        page.entities[Schema.documents]!.length,
        greaterThan(2),
        reason: '窗口预算不再受主分页剩余空间限制',
      );
      expect(
        page.nextCursors[SyncCursorKeys.docWindow],
        isNotNull,
        reason: '窗口必须自己推进',
      );
    });

    test('#55-E：complete 且**本轮**（无 doc_updated_since）⇒ 不重开窗', () {
      bumpThree();
      final SyncPullResult first = server.pull();
      SyncPullResult page = pageAt(first, null);
      String cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
      int guard = 0;
      while (!cursor.startsWith('complete/')) {
        page = pageAt(first, cursor, since: null);
        cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
        expect(guard++, lessThan(10));
      }

      // 同一轮里的后续分页请求（主数据还没完）：不带 doc_updated_since
      final SyncPullResult later = pageAt(first, cursor, since: null);
      expect(
        later.entities[Schema.documents],
        isEmpty,
        reason: '不许把刚读完的窗口重扫一遍',
      );
      expect(later.nextCursors[SyncCursorKeys.docWindow], cursor);
      expect(later.hasMore, isFalse);
    });

    test('#55-F：complete + doc_updated_since ⇒ 开新窗，完成后的新修改能被找到', () {
      final List<String> ids = bumpThree();
      final SyncPullResult first = server.pull();
      SyncPullResult page = pageAt(first, null);
      String cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
      int guard = 0;
      while (!cursor.startsWith('complete/')) {
        page = pageAt(first, cursor, since: null);
        cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
        expect(guard++, lessThan(10));
      }

      // 完成后发生的新修改（用**现在**：新一轮的 upper 也是「现在」，取上界内）
      final int later = DateTime.now().millisecondsSinceEpoch;
      db.raw.execute(
        'UPDATE documents SET updated_at = ? WHERE id = ?',
        <Object?>[later, ids.first],
      );

      // 新一轮：**带** doc_updated_since
      final SyncPullResult nextRound = pageAt(
        first,
        cursor,
        since: later - 60000,
      );
      final Set<String> got = <String>{
        for (final Map<String, Object?> d
            in nextRound.entities[Schema.documents]!)
          d['id']! as String,
      };
      expect(got, contains(ids.first), reason: '新一轮要找到完成后发生的修改');
    });

    test('#55-H：limit=20、400+ 条更新 ⇒ 真正遍历所有页，id 集合完整', () {
      final String p = syncProduct(code: 'P9570');
      final String party = syncParty();
      for (int i = 0; i < 405; i++) {
        syncPurchase(p, party, 1, 100 + i);
      }
      final SyncPullResult first = server.pull(limit: 500);
      final List<Map<String, Object?>> docs = first.entities[Schema.documents]!;
      expect(docs.length, greaterThanOrEqualTo(405));
      final List<String> ids = <String>[
        for (final Map<String, Object?> d in docs) d['id']! as String,
      ];
      final int base = docs.first['updated_at']! as int;
      for (int i = 0; i < ids.length; i++) {
        db.raw.execute(
          'UPDATE documents SET updated_at = ? WHERE id = ?',
          <Object?>[base + i + 1, ids[i]],
        );
      }

      final Set<String> got = <String>{};
      SyncPullResult page = pageAt(first, null, limit: 20);
      int pages = 0;
      for (;;) {
        for (final Map<String, Object?> d in page.entities[Schema.documents]!) {
          got.add(d['id']! as String);
        }
        final String cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
        if (cursor.startsWith('complete/')) break;
        page = pageAt(first, cursor, limit: 20, since: null);
        pages++;
        expect(pages, lessThan(100), reason: '不死循环');
      }
      expect(got.length, ids.length, reason: '400+ 条必须一网打尽，不许只回最新 20 条');
      expect(got, containsAll(ids));
    });

    test('#55-G：本轮 upper 之后的新更新不改变当前续页边界（下一轮才带来）', () {
      final List<String> ids = bumpThree();
      final SyncPullResult first = server.pull();
      final int upper = DateTime.now().millisecondsSinceEpoch;
      final SyncPullResult page = server.pull(
        stockSince: first.nextCursors[SyncCursorKeys.stock]!,
        moneySince: first.nextCursors[SyncCursorKeys.money]!,
        partySince: first.nextCursors[SyncCursorKeys.party]!,
        settleSince: first.nextCursors[SyncCursorKeys.settle]!,
        docSince: first.nextCursors[SyncCursorKeys.doc]!,
        productsSince: first.nextCursors[SyncCursorKeys.products]!,
        partiesSince: first.nextCursors[SyncCursorKeys.parties]!,
        accountsSince: first.nextCursors[SyncCursorKeys.accounts]!,
        docUpdatedSince: 0,
        updatedThrough: upper,
        limit: 2,
      );
      final String cursor = page.nextCursors[SyncCursorKeys.docWindow]!;
      // 增加一条「晚于 upper」的更新
      db.raw.execute(
        'UPDATE documents SET updated_at = ? WHERE id = ?',
        <Object?>[upper + 10000, ids.last],
      );
      final SyncPullResult rest = pageAt(first, cursor);
      final Set<String> got = <String>{
        for (final Map<String, Object?> d in rest.entities[Schema.documents]!)
          d['id']! as String,
      };
      expect(got, isNot(contains(ids.last)), reason: '本轮边界之后的不属于本轮');
    });

    // #55（2026-11-19 登记，**未修，等裁定**）：上面那条用例的收尾写的是
    // 「最旧的那条本轮让位（**下一次同步窗口会覆盖它**）」—— 这句话不成立。
    //
    // 窗口每一轮都是「按 updated_at 取**最新** limit 条」：
    // 只要店里持续有 ≥ limit 张单在动，最旧的那条就**永远排在第 limit+1 位**，
    // 补不进来。`doc_window_truncated` 只让客户端「推迟清队列」，
    // 并不给任何「从哪儿继续」的信息 —— 漏掉的状态变化（收款 / 签收）就此永久丢失，
    // 手机一直显示旧欠款态 ⇒ 用户重复催款 / 重复收款（与 P0-3 同源但更深）。
    //
    // ⚠️ 本条现在是 **skip**：修法要动同步协议（给窗口回一个「本轮最旧那条」的下界，
    // 客户端据此回填），属于 `docs/sync_protocol.md` 层面的变更 ——
    // 按项目纪律先裁定再动手，因此只留证据，不让门禁变红。
    test('历史单据同毫秒更新，续页使用独立游标，最后一页完整', () {
      final product = syncProduct(code: 'P955'), party = syncParty();
      for (var i = 0; i < 5; i++) {
        syncPurchase(product, party, 1, 100);
      }
      final baseline = server.pull();
      final docs = baseline.entities[Schema.documents]!;
      final stamp = (docs.last['created_at'] as int) + 100;
      db.raw.execute('UPDATE documents SET updated_at=?', [stamp]);
      String cursor = 'start';
      final ids = <String>[];
      for (var i = 0; i < 3; i++) {
        final page = server.pull(
          stockSince: baseline.nextCursors[SyncCursorKeys.stock]!,
          partySince: baseline.nextCursors[SyncCursorKeys.party]!,
          docSince: baseline.nextCursors[SyncCursorKeys.doc]!,
          limit: 2,
          docUpdatedSince: stamp - 1,
          docUpdates: cursor,
          updatedThrough: stamp,
        );
        ids.addAll(
          page.entities[Schema.documents]!.map((d) => d['id'] as String),
        );
        expect(page.docWindowTruncated, isFalse);
        expect(page.hasMore, i < 2);
        cursor = page.nextCursors[SyncCursorKeys.docUpdates]!;
      }
      expect(ids, unorderedEquals(docs.map((d) => d['id'])));
      expect(cursor, 'complete/$stamp');
    });
  });

  // ============================================================ JSON 契约

  group('wire JSON 编解码', () {
    test('SyncOperation 往返一致', () {
      final SyncOperation original = SyncOperation(
        entity: 'documents',
        entityId: 'd-1',
        operation: SyncOpType.createDocument,
        payload: <String, Object?>{
          'document': <String, Object?>{'id': 'd-1', 'total_amount': 100},
          'lines': <Object?>[
            <String, Object?>{'quantity': 1},
          ],
        },
      );

      final SyncOperation decoded = SyncOperation.fromJson(
        Map<String, Object?>.from(
          jsonDecode(jsonEncode(original.toJson())) as Map<Object?, Object?>,
        ),
      );

      expect(decoded.entity, original.entity);
      expect(decoded.entityId, original.entityId);
      expect(decoded.operation, original.operation);
      expect(decoded.payload['document'], original.payload['document']);
    });

    test('SyncResponse 序列化含 status / reason / server_state', () {
      const SyncResponse rejected = SyncResponse(
        entityId: 'd-1',
        status: SyncStatus.rejected,
        reason: 'boom',
      );
      expect(rejected.toJson(), <String, Object?>{
        'entity_id': 'd-1',
        'status': 'rejected',
        'reason': 'boom',
      });

      const SyncResponse conflict = SyncResponse(
        entityId: 'p-1',
        status: SyncStatus.conflict,
        serverState: <String, Object?>{'sync_version': 2},
      );
      expect(conflict.toJson()['server_state'], <String, Object?>{
        'sync_version': 2,
      });
      expect(conflict.toJson().containsKey('reason'), isFalse);
    });

    test('SyncPullResult.toJson 把实体平铺并附 next_cursors', () {
      final SyncPullResult result = server.pull();
      final Map<String, Object?> json = result.toJson();

      expect(json.containsKey('documents'), isTrue);
      expect(json.containsKey('next_cursors'), isTrue);
    });
  });

  // ===== #31（2026-10-16 裁定甲·①）：建档带可选「当前库存」（opening_quantity）=====
  //
  // 语义：products 建档 + opening_quantity ⇒ **同一事务**内造 stocktake 文档
  // 落账（与桌面期初同一条 RULE-009 / surplusCost 通路）。原子：
  // 期初失败 ⇒ 建档也回滚（裁定①「要么都成、要么都不做」）。
  group('#31 建档期初（opening_quantity）', () {
    Map<String, Object?> payload(Map<String, Object?> extra) =>
        <String, Object?>{
          'code': 'P900',
          'name': '带期初的商品',
          'cost_price': 0,
          ...extra,
        };

    test('opening_quantity ⇒ applied + 商品存在 + stocktake 单落账', () {
      final String id = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.createMasterData,
          payload: payload(<String, Object?>{'opening_quantity': 36}),
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.applied, reason: response.reason);

      // 商品已建档
      expect(
        db.raw.select(
          'SELECT COUNT(*) AS c FROM products WHERE id = ?',
          <Object?>[id],
        ).first['c'],
        1,
      );
      // 期初 = 一张 stocktake 文档（桌面期初同一条 RULE-009 通路）
      final Map<String, Object?> doc = db.raw
          .select("SELECT * FROM documents WHERE doc_type = 'stocktake'")
          .single;
      expect(doc['ref_doc_id'] ?? doc['remark'], isNotNull);
      expect(doc['total_amount'], 0, reason: 'RULE-009：盘点/期初总额必须为 0');
      // 库存流水：实际数量 36（账面 0 ⇒ diff = +36）
      expect(
        db.raw.select(
          'SELECT COALESCE(SUM(quantity),0) AS s FROM stock_ledger '
          'WHERE product_id = ?',
          <Object?>[id],
        ).first['s'],
        36,
      );
    });

    test('不带 opening_quantity ⇒ 纯建档（无 stocktake 单）', () {
      final String id = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.createMasterData,
          payload: payload(const <String, Object?>{}),
        ),
        now: now(),
      );
      expect(response.status, SyncStatus.applied);
      expect(
        db.raw
            .select(
              "SELECT COUNT(*) AS c FROM documents WHERE doc_type = 'stocktake'",
            )
            .first['c'],
        0,
      );
    });

    test('opening_quantity 出现在其它表 ⇒ malformed（客户端 bug 不重试）', () {
      final String id = newId();
      final SyncResponse response = server.handle(
        opMaster(
          'parties',
          id,
          SyncOpType.createMasterData,
          payload: {'name': '某客户', 'opening_quantity': 5},
        ),
        now: now(),
      );
      // malformed = rejected + 专用码（协议违反 ⇒ 通用中文，客户端不重试）
      expect(response.status, SyncStatus.rejected, reason: response.reason);
      expect(response.reasonCode, RejectCode.malformedParameter);
      expect(
        db.raw.select('SELECT COUNT(*) AS c FROM parties').first['c'],
        0,
        reason: 'malformed = 协议违反 ⇒ 什么都没落',
      );
    });

    test('opening_quantity 类型/取值不符 ⇒ malformed', () {
      for (final Object? bad in <Object?>['36', 0, -3, 1.5]) {
        final SyncResponse response = server.handle(
          opMaster(
            'products',
            newId(),
            SyncOpType.createMasterData,
            payload: payload(<String, Object?>{'opening_quantity': bad}),
          ),
          now: now(),
        );
        expect(
          response.status,
          SyncStatus.rejected,
          reason: 'opening_quantity = $bad 应被拒',
        );
        expect(response.reasonCode, RejectCode.malformedParameter);
      }
      expect(db.raw.select('SELECT COUNT(*) AS c FROM products').first['c'], 0);
    });

    test('已存在 + opening_quantity ⇒ malformed（期初只在建档路径处理）', () {
      final String id = newId();
      expect(
        server
            .handle(
              opMaster(
                'products',
                id,
                SyncOpType.createMasterData,
                payload: payload(const <String, Object?>{}),
              ),
              now: now(),
            )
            .status,
        SyncStatus.applied,
      );
      final SyncResponse again = server.handle(
        opMaster(
          'products',
          id,
          SyncOpType.createMasterData,
          payload: payload(<String, Object?>{'opening_quantity': 10}),
        ),
        now: now(),
      );
      expect(again.status, SyncStatus.rejected, reason: again.reason);
      expect(again.reasonCode, RejectCode.malformedParameter);
      // 商品未被第二次操作改动（行数不变）
      expect(db.raw.select('SELECT COUNT(*) AS c FROM products').first['c'], 1);
    });
  });

  // #40⑤（2026-10-18 裁定甲）：只有**真的落库了**才通知界面刷新
  group('#40⑤ 落库回调', () {
    test('push 成功 ⇒ onApplied(1)；重复推（already_exists）⇒ 不再响', () {
      final List<int> calls = <int>[];
      final SyncServer s = SyncServer(db, onApplied: calls.add);
      final String id = newId();
      final SyncOperation create = opMaster(
        'products',
        id,
        SyncOpType.createMasterData,
        payload: <String, Object?>{
          'code': 'P900',
          'name': '回调商品',
          'cost_price': 0,
        },
      );

      s.push(<SyncOperation>[create], now: now());
      expect(calls, <int>[1], reason: '真的写进去了 ⇒ 界面该重读');

      s.push(<SyncOperation>[create], now: now());
      expect(calls, <int>[1], reason: 'already_exists 不是新数据 —— 拿它当信号会让界面反复重建');
    });
  });
}

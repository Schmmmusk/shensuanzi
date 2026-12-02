// 期初录入（§AD / RULE-009），规范见 `docs/testing.md`。
//
// ⚠️ 2026-11-28（纪律 17 清理）：原注释写「与 `tool/selfcheck_stocktake.dart`
// 两套并行镜像」—— 那个脚本**已经不存在了**，描述不存在的检查 = 撒谎，
// 会让后来者去找一个空文件。
//
// 覆盖：草稿校验（空行忽略 / 实际数量语义 / 同商品不重复 / 至少一行）/
// 服务提交（首次录入、重复录入无变化、混合变化、盘点单形状、
// 不碰钱账往来账）/ §AD 遗漏 1/2 的查询口径（待校准 / 入口文案判断）。
//
// ⚠️ 纯 Dart 测试：先 `dart pub get`；Windows 需要可用的 SQLite 原生库。
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  setUpAll(useLocalSqlite);
  setUp(resetClock);

  // ============================================================ 草稿校验（纯函数）
  group('StocktakeDraft 校验', () {
    test('全空 → topError「至少要填一行」', () {
      final StocktakeValidation v = const StocktakeDraft().validate();
      expect(v.isValid, isFalse);
      expect(v.topError, contains('至少要填一行'));
    });

    test('只有空行（空行忽略后一行都不剩）→ 同样拦下', () {
      final StocktakeValidation v = const StocktakeDraft(
        lines: <StocktakeLineDraft>[StocktakeLineDraft(), StocktakeLineDraft()],
      ).validate();
      expect(v.isValid, isFalse);
      expect(v.topError, contains('至少要填一行'));
      expect(v.lineErrors, isEmpty, reason: '空行不占错误位');
    });

    test('选了商品没填数量 → 行级「请填数量」', () {
      const StocktakeDraft draft = StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(productId: 'p1', productName: '可乐'),
        ],
      );
      final StocktakeValidation v = draft.validate();
      expect(v.topError, isNull);
      expect(v.lineErrors[0], contains('请填数量'));
    });

    test('填了数量没选商品 → 行级「请选一个商品」', () {
      const StocktakeDraft draft = StocktakeDraft(
        lines: <StocktakeLineDraft>[StocktakeLineDraft(quantity: '10')],
      );
      expect(draft.validate().lineErrors[0], contains('请选一个商品'));
    });

    // B-3（业务审查 §3.6，用户裁定 ④甲）：「卖光了就填 0」—— 0 是真实业务
    // （盘点后一件不剩），必须能录、能参与盘点。旧实现把 0 与负数一起拒，
    // 用户只能开一张金额 0 的销售单绕过，操作反人类。
    test('数量 0 合法（卖光了）；负数 / 非数字 → 「0 或正整数」', () {
      final StocktakeDraft zero = const StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(productId: 'p1', productName: '可乐', quantity: '0'),
        ],
      );
      expect(zero.validate().lineErrors, isEmpty, reason: 'B-3：0 = 卖光了，是合法输入');
      expect(
        zero.toActualQuantities(),
        <String, int>{'p1': 0},
        reason: 'B-3：0 必须进 stocktakeActual（引擎据此算差额 = 0 − 账面）',
      );

      for (final String bad in const <String>['-3', 'abc', '1.5']) {
        final StocktakeValidation v = StocktakeDraft(
          lines: <StocktakeLineDraft>[
            StocktakeLineDraft(productId: 'p1', quantity: bad),
          ],
        ).validate();
        expect(
          v.lineErrors[0],
          contains('0 或正整数'),
          reason: '原文 "$bad" —— 负数和乱填仍然拒',
        );
      }
    });

    test('同商品两行 → 第二行报「已经在上面」（AD-3）', () {
      final StocktakeValidation v = const StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '10',
          ),
          StocktakeLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '20',
          ),
        ],
      ).validate();
      expect(v.lineErrors.containsKey(0), isFalse, reason: '第一行无辜');
      expect(v.lineErrors[1], contains('已经在上面'));
    });

    test('空行 + 一实行 → 通过；filledCount 只数实行的', () {
      final StocktakeDraft draft = StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(),
          const StocktakeLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '10',
          ),
        ],
      );
      expect(draft.validate().isValid, isTrue);
      expect(draft.filledCount, 1);
    });

    test('toActualQuantities：只含填了的行，空行跳过', () {
      final StocktakeDraft draft = StocktakeDraft(
        lines: <StocktakeLineDraft>[
          StocktakeLineDraft(),
          const StocktakeLineDraft(productId: 'p1', quantity: '10'),
          const StocktakeLineDraft(productId: 'p2', quantity: '5'),
        ],
      );
      expect(draft.toActualQuantities(), <String, int>{'p1': 10, 'p2': 5});
    });
  });

  // ============================================================ 服务提交
  group('StocktakeService.create', () {
    late Db db;
    late QueryDao queries;
    late StocktakeService service;
    final int t = 1700000000000;

    setUp(() {
      db = newMemoryDb();
      queries = QueryDao(db);
      service = StocktakeService(engine: RuleEngine(db), queries: queries);
      // 两件商品：p1「可乐」p2「薯片」
      db.raw.execute(
        "INSERT INTO products (id, code, name, cost_price, created_at, updated_at) "
        "VALUES ('p1', 'P0001', '可乐', 0, $t, $t)",
      );
      db.raw.execute(
        "INSERT INTO products (id, code, name, cost_price, created_at, updated_at) "
        "VALUES ('p2', 'P0002', '薯片', 0, $t, $t)",
      );
    });

    tearDown(() => db.close());

    StocktakeDraft draftOf(Map<String, String> qtyByProduct) => StocktakeDraft(
      lines: <StocktakeLineDraft>[
        for (final MapEntry<String, String> e in qtyByProduct.entries)
          StocktakeLineDraft(
            productId: e.key,
            productName: e.key == 'p1' ? '可乐' : '薯片',
            quantity: e.value,
          ),
      ],
    );

    // ================================================ ④ 增减原因（2026-12-02）
    //
    // 用户裁定：原因挂在**行**上（`document_lines.remark`），不是单据备注 ——
    // 「这箱破了」属于某个商品，写到单据级就丢了审计意义。
    test('增减原因落到**这一行**的 remark；没填的落 NULL 不是空串', () {
      service.create(
        StocktakeDraft(
          lines: <StocktakeLineDraft>[
            const StocktakeLineDraft(
              productId: 'p1',
              productName: '可乐',
              quantity: '10',
              remark: '破损 3 瓶',
            ),
            const StocktakeLineDraft(
              productId: 'p2',
              productName: '薯片',
              quantity: '5',
              remark: '   ',
            ),
          ],
        ),
        now: t,
      );

      final Map<String, Object?> p1 = db.raw.select(
        'SELECT l.remark FROM ${Schema.documentLines} l '
        'JOIN ${Schema.documents} d ON d.id = l.document_id '
        "WHERE d.doc_type = 'stocktake' AND l.product_id = 'p1'",
      ).single;
      final Map<String, Object?> p2 = db.raw.select(
        'SELECT l.remark FROM ${Schema.documentLines} l '
        'JOIN ${Schema.documents} d ON d.id = l.document_id '
        "WHERE d.doc_type = 'stocktake' AND l.product_id = 'p2'",
      ).single;

      expect(p1['remark'], '破损 3 瓶');
      expect(p2['remark'], isNull, reason: '全空白 ⇒ NULL（别写空串，IS NULL 会失效）');
    });

    // ======================================================== P1-1（2026-11-27）
    //
    // 用户裁定先写**能红的**测试：按箱盘 2 箱 ⇒ 库里要有**录入原文**
    // （`entry_quantity=2` / `entry_unit='箱'`），而 `quantity` 仍是最小单位 48。
    //
    // 现状（修前）：`RuleEngine._stocktake` 用 `Map<productId, 实际数量>` 重建
    // `DocumentLine`，原文没有任何入口能传进去 ⇒ 两列为 NULL。
    test('P1-1：按箱盘点 2 箱 → 原文（2 / 箱）落库，quantity 仍是最小单位 48', () {
      final StocktakeResult r = service.create(
        const StocktakeDraft(
          lines: <StocktakeLineDraft>[
            StocktakeLineDraft(
              productId: 'p1',
              productName: '可乐',
              quantity: '48', // 最小单位（UI 换算后）
              entryQuantity: '2', // 用户敲的原文
              entryUnit: '箱',
            ),
          ],
        ),
        now: t,
      );

      final List<Map<String, Object?>> rows = db.raw.select(
        'SELECT quantity, entry_quantity, entry_unit FROM document_lines '
        'WHERE document_id = ?',
        <Object?>[r.documentId],
      );
      expect(rows, hasLength(1));
      expect(rows.single['quantity'], 48, reason: '落库口径不变：最小单位实际数量');
      expect(
        rows.single['entry_quantity'],
        2,
        reason: 'P1-1：录入原文必须能回看（原文 2 箱）',
      );
      expect(rows.single['entry_unit'], '箱', reason: 'P1-1：原文单位');
    });

    test('P1-1：没切单位（只有最小单位）⇒ 原文两列留空，不编造', () {
      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10'}),
        now: t,
      );
      final List<Map<String, Object?>> rows = db.raw.select(
        'SELECT entry_quantity, entry_unit FROM document_lines WHERE document_id = ?',
        <Object?>[r.documentId],
      );
      expect(rows.single['entry_quantity'], isNull);
      expect(rows.single['entry_unit'], isNull);
    });

    test('首次录入两件 → changedCount=2；库存 = 实际数量；单号 PD 前缀', () {
      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10', 'p2': '5'}),
        now: t,
      );
      expect(r.docNo, startsWith('PD'));
      expect(r.changedCount, 2);
      expect(r.unchangedCount, 0);
      expect(queries.stockByProduct(), <String, int>{'p1': 10, 'p2': 5});
    });

    test('期初成本按 0 记（AB-2）：cost 余值为 0，但商品「进过货」', () {
      service.create(draftOf(<String, String>{'p1': '10'}), now: t);
      expect(queries.costByProduct()['p1'], 0, reason: '无历史 → surplusCost = 0');
      expect(
        queries.inboundProductIds(),
        contains('p1'),
        reason: '§AD 遗漏 1：成本列据此显示「待校准」而不是「未进货」',
      );
    });

    test('原样再录一遍 → 全部「无变化」；库存不动；新单照记', () {
      service.create(draftOf(<String, String>{'p1': '10', 'p2': '5'}), now: t);
      final int docsBefore = _docCount(db);

      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10', 'p2': '5'}),
        now: t + 1,
      );
      expect(r.changedCount, 0, reason: '建议 2：诚实反馈「都无变化」');
      expect(r.unchangedCount, 2);
      expect(queries.stockByProduct(), <String, int>{
        'p1': 10,
        'p2': 5,
      }, reason: '实际数量语义：不是累加');
      expect(_docCount(db), docsBefore + 1, reason: '盘点单照常入账（可追溯）');
    });

    test('混合：一件改数量一件没动 → changed=1 unchanged=1', () {
      service.create(draftOf(<String, String>{'p1': '10', 'p2': '5'}), now: t);
      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10', 'p2': '8'}),
        now: t + 1,
      );
      expect(r.changedCount, 1);
      expect(r.unchangedCount, 1);
      expect(queries.stockByProduct(), <String, int>{'p1': 10, 'p2': 8});
    });

    test('盘点单形状：doc_type=stocktake、total_amount=0、不碰钱账往来账', () {
      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10'}),
        now: t,
      );

      final Map<String, Object?> doc = db.raw
          .select(
            "SELECT doc_type, total_amount, status, remark FROM documents "
            "WHERE id = '${r.documentId}'",
          )
          .first;
      expect(doc['doc_type'], 'stocktake');
      expect(doc['total_amount'], 0, reason: 'RULE-009 硬约束');
      expect(doc['status'], 'confirmed');

      expect(_count(db, 'money_ledger'), 0, reason: '期初录入没有真实交易');
      expect(_count(db, 'party_ledger'), 0);
    });

    test('OBS-09① 备注随来源变：期初录入 / 重新清点**不能都写「期初录入」**', () {
      String remarkOf(StocktakeResult r) =>
          db.raw
                  .select(
                    "SELECT remark FROM documents WHERE id = '${r.documentId}'",
                  )
                  .first['remark']!
              as String;

      // 首建账（页面以 isFirstTime: true 传入）
      final StocktakeResult first = service.create(
        StocktakeDraft(
          lines: <StocktakeLineDraft>[
            const StocktakeLineDraft(
              productId: 'p1',
              productName: '可乐',
              quantity: '10',
            ),
          ],
        ),
        now: t,
      );
      expect(remarkOf(first), contains('期初录入'));

      // 之后「重新清点」—— 再写「期初录入」就是假话
      final StocktakeResult again = service.create(
        StocktakeDraft(
          isOpening: false,
          lines: <StocktakeLineDraft>[
            const StocktakeLineDraft(
              productId: 'p1',
              productName: '可乐',
              quantity: '8',
            ),
          ],
        ),
        now: t,
      );
      expect(
        remarkOf(again),
        contains('重新清点'),
        reason: '§审查 OBS-09①：备注原来写死成「期初录入」，与事实不符',
      );
      expect(remarkOf(again), isNot(contains('期初录入')));
    });

    test('OBS-09② 盘点单能反推「账面」（该单的库存流水 = 差额）', () {
      // 账面 0 → 实盘 10 ⇒ 盘盈 +10；差额必须能从流水里读到
      final StocktakeResult r = service.create(
        draftOf(<String, String>{'p1': '10'}),
        now: t,
      );
      final Map<String, int> flow = DocumentDao(
        db,
      ).stockFlowByProductOf(r.documentId);
      expect(flow, <String, int>{'p1': 10});

      // 账面 = 实盘 − 差额；再盘一次到 8 ⇒ 差额 −2（盘亏）
      final StocktakeResult r2 = service.create(
        draftOf(<String, String>{'p1': '8'}),
        now: t,
      );
      expect(DocumentDao(db).stockFlowByProductOf(r2.documentId), <String, int>{
        'p1': -2,
      });
      // 非盘点单也有流水差额（出库是负数），这个方法不挑单据类型
      expect(DocumentDao(db).stockFlowByProductOf('不存在的单'), isEmpty);
    });

    test('校验不通过 → StocktakeDraftInvalid，库无新单', () {
      expect(
        () => service.create(const StocktakeDraft(), now: t),
        throwsA(isA<StocktakeDraftInvalid>()),
      );
      expect(_docCount(db), 0);
    });

    test('行数 > 0 但全是空行 → 同样拦下（空行不算「填了一行」）', () {
      expect(
        () => service.create(
          const StocktakeDraft(
            lines: <StocktakeLineDraft>[StocktakeLineDraft()],
          ),
          now: t,
        ),
        throwsA(isA<StocktakeDraftInvalid>()),
      );
    });

    test('§AD 遗漏 2：hasAnyStockLedger false → true（入口文案判断）', () {
      expect(queries.hasAnyStockLedger(), isFalse, reason: '首次：录入现有货物');
      service.create(draftOf(<String, String>{'p1': '10'}), now: t);
      expect(queries.hasAnyStockLedger(), isTrue, reason: '再次：重新清点');
    });
  });
}

int _docCount(Db db) => _count(db, 'documents');

int _count(Db db, String table) =>
    db.raw.select('SELECT COUNT(*) AS c FROM $table').first['c']! as int;

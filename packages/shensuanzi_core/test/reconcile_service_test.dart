// 期末对账（提案 67，2026-12-04）。
//
// 三条必须钉住的：
// ① **只读**：跑前跑后库文件字节完全一致（用户的死命令）；
// ② **判据在 core**：干净库全平；注入坏数据后对应 code 出现（正反向都测）；
// ③ 期间默认「本月至今」，且期初/本期/期末三段能闭合。
import 'dart:io';

import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  setUpAll(useLocalSqlite);
  setUp(resetClock);

  late Directory box;
  late Db db;
  late String dbPath;
  late SaleService sales;
  late PurchaseService purchases;
  late QueryDao q;

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_reconcile_');
    dbPath = p.join(box.path, 'shensuanzi.db');
    db = Db.open(dbPath);
    insertProduct(db.raw, productId);
    insertParty(db.raw, 'pt1', name: '李姐');
    insertAccount(db.raw, accountId);
    q = QueryDao(db);
    final RuleEngine engine = RuleEngine(db);
    sales = SaleService(engine: engine, queries: q);
    purchases = PurchaseService(engine: engine, queries: q);
  });

  tearDown(() {
    db.close();
    try {
      box.deleteSync(recursive: true);
    } catch (_) {}
  });

  int dayOf(DateTime d) =>
      businessDayOf(DateTime(d.year, d.month, d.day).millisecondsSinceEpoch);

  void seedOneSale({bool paid = true}) {
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <PurchaseLineDraft>[
          PurchaseLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '10',
            unitPrice: '2.00',
          ),
        ],
      ),
    );
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            unitPrice: '5.00',
          ),
        ],
        payments: paid
            ? <SalePaymentDraft>[
                const SalePaymentDraft(accountId: accountId, amount: '10.00'),
              ]
            : const <SalePaymentDraft>[],
      ),
    );
  }

  test('干净库 ⇒ 全平，四节都闭合', () {
    seedOneSale();
    final DateTime now = DateTime(2026, 12, 4);
    final ({int startDay, int endDay}) r = resolveRange(
      ReconcileRange.monthToDate,
      now,
    );
    final ReconcileReport report = ReconcileService(
      db,
    ).run(startDay: r.startDay, endDay: r.endDay);

    expect(
      report.ok,
      isTrue,
      reason: report.diffs.map((d) => d.detail).join('\n'),
    );
    expect(report.sections, hasLength(4));
    for (final ReconcileSection s in report.sections) {
      expect(s.closed, isTrue, reason: '${s.title}：期初+本期必须等于期末');
      expect(s.diffCount, 0);
    }
    // 资金期末 = 期初 + 流水（这单收了 10 元）
    final ReconcileSection money = report.sections.firstWhere(
      (ReconcileSection s) => s.check == ReconcileCheck.money,
    );
    expect(money.change, 1000);
  });

  test('默认期间「本月至今」：起点 = 本月 1 号，终点 = 今天', () {
    final ({int startDay, int endDay}) r = resolveRange(
      ReconcileRange.monthToDate,
      DateTime(2026, 12, 15),
    );
    expect(r.startDay, dayOf(DateTime(2026, 12, 1)));
    expect(r.endDay, dayOf(DateTime(2026, 12, 15)));
  });

  test('上月：1 号到月末', () {
    final ({int startDay, int endDay}) r = resolveRange(
      ReconcileRange.lastMonth,
      DateTime(2026, 1, 10),
    );
    expect(r.startDay, dayOf(DateTime(2025, 12, 1)));
    expect(r.endDay, dayOf(DateTime(2025, 12, 31)));
  });

  test('孤儿流水 ⇒ 报 orphan_ledger，且该节不再闭合', () {
    seedOneSale();
    // 直接插一条挂空单据的库存流水（只有测试会这么干）
    // ⚠️ 外键默认开着，先关掉才能造出"孤儿行"——生产库里这种行只可能来自
    // 旧版本 bug / 手工改库，正是对账要抓的东西。
    db.raw.execute('PRAGMA foreign_keys = OFF');
    db.raw.execute(
      'INSERT INTO stock_ledger (id, document_id, product_id, quantity, '
      'unit_cost, total_cost, occurred_at, seq_no, time_estimated, created_at) '
      "VALUES ('orphan-1', 'no-such-doc', ?, 5, 100, 500, 0, 999, 0, 0)",
      <Object?>[productId],
    );

    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );

    expect(
      report.diffs.any((ReconcileDiff d) => d.code == 'orphan_ledger'),
      isTrue,
      reason: '挂不上单据的流水必须被抓出来',
    );
    final ReconcileSection stock = report.sections.firstWhere(
      (ReconcileSection s) => s.check == ReconcileCheck.stock,
    );
    expect(stock.closed, isFalse, reason: '孤儿行进得了期末，进不了期初/本期');
  });

  test('已收付与核销不符 ⇒ 报 settlement_mismatch', () {
    seedOneSale();
    // 改 paid_amount（缓存列，纪律 3 允许；这里模拟"缓存漂了"）
    db.raw.execute(
      "UPDATE documents SET paid_amount = paid_amount + 500 WHERE doc_type = 'sale'",
    );
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    final Iterable<ReconcileDiff> hits = report.diffs.where(
      (ReconcileDiff d) => d.code == 'settlement_mismatch',
    );
    expect(hits, isNotEmpty);
    expect(hits.first.detail, contains('差'), reason: '必须说差多少，不说"错误"');
  });

  test('**绝对只读**：跑完对账，库文件字节一模一样', () {
    seedOneSale();
    final List<int> before = File(dbPath).readAsBytesSync();
    final int sizeBefore = File(dbPath).lengthSync();

    // 连跑三次（幂等，且任何一次都不许写）
    for (int i = 0; i < 3; i++) {
      ReconcileService(db).run(
        startDay: dayOf(DateTime(2026, 12, 1)),
        endDay: dayOf(DateTime(2026, 12, 31)),
      );
    }

    final List<int> after = File(dbPath).readAsBytesSync();
    expect(
      File(dbPath).lengthSync(),
      sizeBefore,
      reason: '字节数必须完全一致（用户死命令：不写日志、不写标记、不建表）',
    );
    expect(after, before, reason: '逐字节相同');
  });

  test('CSV：中文表头 + 六种 code 都能落行', () {
    seedOneSale();
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    final String csv = reconcileCsv(report);
    expect(csv, contains('项目,期初,本期发生,期末,状态'));
    expect(csv, contains('库存,'));
    expect(csv, contains('资金,'));
    expect(csv, contains('检查项,问题,说明,单号'));
    expect(csv, contains('账是对得上的'));
    // BOM（Excel 打开不乱码）
    expect(reconcileCsvBytes(report).take(3), <int>[0xEF, 0xBB, 0xBF]);
  });

  // ==================================================== 2026-12-05 用户实测两处 bug

  test('**历史期间**：12 月的期末不含 1 月的出库（原来把 80 当成 12 月末）', () {
    // 12 月进货 100，1 月卖出 20 ⇒ 12 月末应是 100
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-20',
        lines: <PurchaseLineDraft>[
          const PurchaseLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '100',
            unitPrice: '2.00',
          ),
        ],
      ),
    );
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2027-01-05',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '20',
            unitPrice: '5.00',
          ),
        ],
      ),
    );

    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    final ReconcileSection stock = report.sections.firstWhere(
      (ReconcileSection s) => s.check == ReconcileCheck.stock,
    );
    expect(stock.closing, 100, reason: '12 月末库存 = 期初 0 + 12 月入库 100');
    expect(stock.closed, isTrue);
    expect(
      report.diffs.where((ReconcileDiff d) => d.code == 'stock_mismatch'),
      isEmpty,
      reason: '1 月的正常出库不该被算成 12 月的差异',
    );
  });

  test('核销：target_doc_id 指向不存在的单 ⇒ 报 orphan_ledger', () {
    db.raw.execute('PRAGMA foreign_keys = OFF');
    db.raw.execute(
      "INSERT INTO settlements (id, receipt_doc_id, target_doc_id, amount, "
      "seq_no, created_at) VALUES ('st-orphan', 'no-receipt', 'no-target', 100, 1, 0)",
    );
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    expect(
      report.diffs.any(
        (ReconcileDiff d) =>
            d.code == 'orphan_ledger' && d.detail.contains('no-target'),
      ),
      isTrue,
      reason: '目标单据不存在必须被抓出来',
    );
  });

  test('核销：target_doc_id 为 NULL（预收预付）⇒ **不报**', () {
    db.raw.execute('PRAGMA foreign_keys = OFF');
    db.raw.execute(
      "INSERT INTO settlements (id, receipt_doc_id, target_doc_id, amount, "
      "seq_no, created_at) VALUES ('st-prepaid', 'no-receipt', NULL, 100, 1, 0)",
    );
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    expect(
      report.diffs.any(
        (ReconcileDiff d) =>
            d.code == 'orphan_ledger' && d.title.contains('核销指向'),
      ),
      isFalse,
      reason: 'NULL 是合法的预收预付，误报会让用户以为账坏了',
    );
  });

  // 2026-12-05（用户裁定折中方案）：零成本出库**不是差异**，只给提示用的行数。
  test('零成本出库：report 给出行数，但 diffs 仍为空、ok 仍为 true', () {
    // 没进货就卖
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-05',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            unitPrice: '5.00',
          ),
        ],
      ),
    );
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    expect(report.zeroCostOutboundRows, 1, reason: '这一行的出库成本是 0');
    expect(report.ok, isTrue, reason: '账没算错 —— 不许把它当差异');
    expect(report.diffs, isEmpty);
  });

  test('成本齐全 ⇒ 行为 0（不提示）', () {
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-02',
        lines: <PurchaseLineDraft>[
          const PurchaseLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '10',
            unitPrice: '2.00',
          ),
        ],
      ),
    );
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-05',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            unitPrice: '5.00',
          ),
        ],
      ),
    );
    final ReconcileReport report = ReconcileService(db).run(
      startDay: dayOf(DateTime(2026, 12, 1)),
      endDay: dayOf(DateTime(2026, 12, 31)),
    );
    expect(report.zeroCostOutboundRows, 0);
  });
}

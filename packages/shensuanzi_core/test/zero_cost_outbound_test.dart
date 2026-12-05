// 「有没有零成本出库」（2026-12-05）。
//
// 它决定毛利卡下方那句提示显不显示 —— 所以判据必须准：
// ① 没卖过 ⇒ 不提示；② 正常成本出库 ⇒ 不提示；③ 账上没货硬卖（成本 0）⇒ 提示。
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  setUpAll(useLocalSqlite);
  setUp(resetClock);

  late Db db;
  late QueryDao q;
  late SaleService sales;

  setUp(() {
    db = newMemoryDb();
    insertProduct(db.raw, productId);
    insertAccount(db.raw, accountId);
    insertParty(db.raw, 'pt1', name: '李姐');
    q = QueryDao(db);
    sales = SaleService(engine: RuleEngine(db), queries: q);
  });

  tearDown(() => db.close());

  int day(String ymd) {
    final List<String> p = ymd.split('-');
    return businessDayOf(
      DateTime(
        int.parse(p[0]),
        int.parse(p[1]),
        int.parse(p[2]),
      ).millisecondsSinceEpoch,
    );
  }

  void sell(String qty) {
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-05',
        lines: <SaleLineDraft>[
          SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: qty,
            unitPrice: '5.00',
          ),
        ],
      ),
    );
  }

  test('没有出库 ⇒ 不提示', () {
    final ({bool any, int rows}) r = q.countZeroCostOutbound(
      fromDay: day('2026-12-01'),
      toDay: day('2026-12-31'),
    );
    expect(r.any, isFalse);
    expect(r.rows, 0);
  });

  test('有货的正常出库 ⇒ 成本不为 0，不提示', () {
    PurchaseService(engine: RuleEngine(db), queries: q).create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-05',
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
    sell('2');
    final ({bool any, int rows}) r = q.countZeroCostOutbound(
      fromDay: day('2026-12-01'),
      toDay: day('2026-12-31'),
    );
    expect(r.any, isFalse, reason: '账上有货，出库成本是真实值');
  });

  test('没进货就卖（超卖）⇒ 出库成本 0，必须提示', () {
    sell('3');
    final ({bool any, int rows}) r = q.countZeroCostOutbound(
      fromDay: day('2026-12-01'),
      toDay: day('2026-12-31'),
    );
    expect(r.any, isTrue, reason: '账上没货 ⇒ 成本按 0 记 ⇒ 毛利偏高');
    expect(r.rows, 1);
  });

  test('只看区间：窗口外的零成本出库不算', () {
    sell('3');
    final ({bool any, int rows}) r = q.countZeroCostOutbound(
      fromDay: day('2026-01-01'),
      toDay: day('2026-01-31'),
    );
    expect(r.any, isFalse, reason: '12 月的单不该让 1 月的毛利卡提示');
  });
}

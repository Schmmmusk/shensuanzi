// 进价参考值（提案 65，2026-12-04）。
//
// 口径三条：期间内只算采购单 / 加权平均后四舍五入 / 没进货就没有这个 key。
// 另外钉一条：**查询不写库**（不碰 products.cost_price）。
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  setUpAll(useLocalSqlite);
  setUp(resetClock);

  late Db db;
  late QueryDao q;
  late PurchaseService purchases;

  setUp(() {
    db = newMemoryDb();
    insertProduct(db.raw, productId);
    insertAccount(db.raw, accountId);
    insertParty(db.raw, 'pt1', name: '批发商');
    q = QueryDao(db);
    purchases = PurchaseService(engine: RuleEngine(db), queries: q);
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

  void buy(String date, String qty, String price) {
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: date,
        lines: <PurchaseLineDraft>[
          PurchaseLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: qty,
            unitPrice: price,
          ),
        ],
      ),
    );
  }

  test('同一商品两批不同价 ⇒ 加权平均（10×¥10 + 10×¥12 = ¥11）', () {
    buy('2026-12-01', '10', '10.00');
    buy('2026-12-03', '10', '12.00');
    final Map<String, int> est = q.costEstimatesBetween(
      startDay: day('2026-12-01'),
      endDay: day('2026-12-31'),
    );
    expect(est[productId], 1100);
  });

  test('窗口外的单不算（30 天窗口：旧单落在窗外）', () {
    buy('2026-06-01', '10', '5.00'); // 半年前
    buy('2026-12-02', '10', '12.00');
    final Map<String, int> est = q.costEstimatesBetween(
      startDay: day('2026-12-01'),
      endDay: day('2026-12-31'),
    );
    expect(est[productId], 1200, reason: '旧单不许把均价拉低');
  });

  test('从没进过货 ⇒ 没有这个 key（不是 0）', () {
    final Map<String, int> est = q.costEstimatesBetween(
      startDay: day('2026-12-01'),
      endDay: day('2026-12-31'),
    );
    expect(est.containsKey(productId), isFalse);
  });

  test('只算采购单：销售不算、也没有别的口径混进来', () {
    buy('2026-12-02', '10', '12.00');
    // 卖出一件不该影响参考价
    SaleService(engine: RuleEngine(db), queries: q).create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-02',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '1',
            unitPrice: '99.00',
          ),
        ],
      ),
    );
    final Map<String, int> est = q.costEstimatesBetween(
      startDay: day('2026-12-01'),
      endDay: day('2026-12-31'),
    );
    expect(est[productId], 1200);
  });

  test('**不入库**：查完商品档案的进价一个字节没变', () {
    buy('2026-12-02', '10', '12.00');
    final int before = ProductDao(db).findAllForExport().first.costPrice;
    q.costEstimatesBetween(
      startDay: day('2026-12-01'),
      endDay: day('2026-12-31'),
    );
    final int after = ProductDao(db).findAllForExport().first.costPrice;
    expect(after, before, reason: '参考值只是显示，绝不回写 cost_price');
  });
}

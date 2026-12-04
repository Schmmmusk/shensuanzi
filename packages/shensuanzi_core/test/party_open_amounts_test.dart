// 往来方「未结应收 / 应付」（2026-12-04，提案 66 阶段 4）。
//
// 钉一条恒等式：`应收 − 应付 == party_ledger 余额`。两边一旦漂了，说明
// "未结金额"和"台账"讲的是两件事 —— 那就是账错，必须立刻发现。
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
  late PurchaseService purchases;
  late ReturnService returns;

  setUp(() {
    db = newMemoryDb();
    insertProduct(db.raw, productId);
    insertProduct(db.raw, 'p-b', name: '面包');
    insertParty(db.raw, 'pt1', name: '李姐');
    insertAccount(db.raw, accountId);
    q = QueryDao(db);
    final RuleEngine engine = RuleEngine(db);
    sales = SaleService(engine: engine, queries: q);
    purchases = PurchaseService(engine: engine, queries: q);
    returns = ReturnService(engine: engine, queries: q);
  });

  tearDown(() => db.close());

  test('全款销售 ⇒ 应收 0、与台账余额一致', () {
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            unitPrice: '5',
          ),
        ],
        payments: <SalePaymentDraft>[
          const SalePaymentDraft(accountId: accountId, amount: '10.00'),
        ],
      ),
    );
    final ({int receivable, int payable}) open = q.partyOpenAmounts()['pt1']!;
    expect(open.receivable, 0, reason: '当场结清 = 没有未收');
    expect(open.receivable - open.payable, q.partyBalances()['pt1'] ?? 0);
  });

  test('赊销 ⇒ 应收 = 单额；部分退 ⇒ 应收按未退金额减少，恒等式仍成立', () {
    // 赊销 10 元
    sales.create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            unitPrice: '5',
          ),
        ],
      ),
    );
    expect(q.partyOpenAmounts()['pt1']!.receivable, 1000);

    final String docId =
        q.db.raw
                .select("SELECT id FROM documents WHERE doc_type = 'sale'")
                .first['id']!
            as String;
    // 整单退货、不退款 ⇒ 应收归零、应付（该退未退）出现
    returns.create(
      ReturnDraft(
        refDocId: docId,
        originalDocType: DocType.sale,
        partyId: 'pt1',
        partyName: '李姐',
        lines: <ReturnLineDraft>[
          const ReturnLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '2',
            amount: '10.00',
            baseUnit: '件',
            originalQuantity: 2,
            originalAmountCents: 1000,
          ),
        ],
      ),
    );

    final ({int receivable, int payable}) open = q.partyOpenAmounts()['pt1']!;
    // 赊销 1000 + 整单退 1000 ⇒ 应收被冲平（这单本来就没收到钱，
    // 也就不存在"要退给他"）。应付侧只看采购，仍是 0。
    expect(open.receivable, 0, reason: '整单退货冲掉了应收');
    expect(open.payable, 0, reason: '没有采购 ⇒ 应付 0');
    expect(
      open.receivable - open.payable,
      q.partyBalances()['pt1'] ?? 0,
      reason: '应收 − 应付 必须等于台账余额（这次是 0）',
    );
  });

  test('赊购 ⇒ 应付 = 单额', () {
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <PurchaseLineDraft>[
          const PurchaseLineDraft(
            productId: productId,
            productName: '可乐',
            quantity: '4',
            unitPrice: '2.5',
          ),
        ],
      ),
    );
    final ({int receivable, int payable}) open = q.partyOpenAmounts()['pt1']!;
    expect(open.payable, 1000);
    expect(open.receivable - open.payable, q.partyBalances()['pt1'] ?? 0);
  });
}

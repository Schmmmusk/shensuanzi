import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

const stamp = 1800000000000;

class _Books {
  final Db db = Db.openInMemory();
  late final RuleEngine engine = RuleEngine(db);
  late final QueryDao q = QueryDao(db);
  late final ReturnService ret = ReturnService(engine: engine, queries: q);
  late final SettlementService settle = SettlementService(
    db: db,
    engine: engine,
  );
  _Books() {
    ProductDao(db).insert(
      Product(
        id: 'p',
        code: 'P1',
        name: '样品',
        unit: '件',
        sellPrice: 1000,
        createdAt: stamp,
        updatedAt: stamp,
      ),
    );
    PartyDao(db).insert(
      Party(
        id: 'c',
        name: '测试往来',
        roles: [PartyRole.customer, PartyRole.supplier],
        createdAt: stamp,
        updatedAt: stamp,
      ),
    );
    AccountDao(db).insert(
      Account(
        id: 'a',
        name: '示例账户',
        type: AccountType.cash,
        createdAt: stamp,
        updatedAt: stamp,
      ),
    );
  }
  Document issue(
    String id,
    DocType type,
    List<(int, int)> qa, {
    String? ref,
    int paid = 0,
  }) {
    final t = stamp;
    final doc = Document(
      id: id,
      docNo: '',
      docType: type,
      status: DocStatus.confirmed,
      partyId: 'c',
      refDocId: ref,
      totalAmount: qa.fold(0, (sum, row) => sum + row.$2),
      occurredAt: t,
      createdAt: t,
      updatedAt: t,
    );
    final lines = [
      for (final row in qa)
        DocumentLine.create(
          documentId: id,
          productId: 'p',
          quantity: row.$1,
          amount: row.$2,
        ),
    ];
    final r = engine.dispatch(
      document: doc,
      lines: lines,
      now: t,
      immediatePayments: paid == 0
          ? []
          : [PaymentEntry(accountId: 'a', amount: paid)],
    );
    if (!r.applied) throw StateError('单据 $id 保存失败：$r');
    return DocumentDao(db).findById(id)!;
  }

  ReturnDraft form(
    String ref,
    DocType orig,
    int qty,
    int cents, {
    int cash = 0,
  }) {
    final quota = ret.quotasFor(
      refDocId: ref,
      returnType: ReturnService.returnTypeFor(orig),
    )['p']!;
    return ReturnDraft(
      refDocId: ref,
      originalDocType: orig,
      partyId: 'c',
      partyName: '样本',
      lines: [
        ReturnLineDraft(
          productId: 'p',
          productName: '样品',
          quantity: '$qty',
          amount: Money.format(cents),
          originalQuantity: quota.originalQuantity,
          originalAmountCents: quota.originalAmountCents,
          priorReturnedQuantity: quota.returnedQuantity,
          priorReturnedAmountCents: quota.returnedAmountCents,
        ),
      ],
      refunds: cash == 0
          ? []
          : [ReturnRefundDraft(accountId: 'a', amount: Money.format(cash))],
    );
  }
}

void main() {
  useLocalSqlite();
  late _Books books;
  setUp(() => books = _Books());
  tearDown(() => books.db.close());

  for (final type in [DocType.sale, DocType.purchase]) {
    test('$type 实退现金重新计入原单余额，列表、详情和核销一致', () {
      books.issue('original', type, [(10, 10000)], paid: 6000);
      books.ret.create(
        books.form('original', type, 4, 4000, cash: 4000),
        now: stamp + 1,
      );
      final dao = DocumentDao(books.db);
      expect(books.settle.unsettledCentsOf('original'), 4000);
      expect(dao.summaryById('original')!.outstandingCents, 4000);
      expect(
        dao
            .listDocuments(statusViews: {DocumentStatusView.unsettled})
            .map((r) => r.document.id),
        contains('original'),
      );
      expect(books.q.partyBalanceOf('c'), type == DocType.sale ? 4000 : -4000);
      books.settle.settle(
        targetDocId: 'original',
        accountId: 'a',
        amountCents: 4000,
        now: stamp + 2,
      );
      expect(books.q.partyBalanceOf('c'), 0);
      expect(books.settle.unsettledCentsOf('original'), 0);
    });
  }
  test('两份旧草稿同时占用同一金额额度，后提交的一份整笔回滚', () {
    books.issue('original', DocType.sale, [(2, 10000)]);
    final draft = books.form('original', DocType.sale, 1, 8000);
    books.ret.create(draft, now: stamp + 1);
    expect(
      () => books.ret.create(draft, now: stamp + 2),
      throwsA(isA<RuleRejected>()),
    );
    expect(DocumentDao(books.db).returnedAgainst('original'), 8000);
    expect(books.q.partyBalanceOf('c'), 2000);
    expect(books.q.stockByProduct()['p'], -1);
  });
  test('拆行送货分两次拒收，只有实物全部退回才作废', () {
    books.issue('original', DocType.delivery, [(3, 3000), (2, 2000)]);
    final quota = books.ret.quotasFor(
      refDocId: 'original',
      returnType: DocType.saleReturn,
    )['p']!;
    expect(quota.originalQuantity, 5);
    expect(quota.originalAmountCents, 5000);
    books.ret.create(
      books.form('original', DocType.delivery, 2, 2000),
      now: stamp + 1,
    );
    final dao = DocumentDao(books.db);
    expect(dao.findById('original')!.status, DocStatus.inTransit);
    expect(books.q.inTransitByProduct()['p'], 3);
    books.ret.create(
      books.form('original', DocType.delivery, 3, 3000),
      now: stamp + 2,
    );
    expect(dao.findById('original')!.status, DocStatus.cancelled);
    expect(books.q.inTransitByProduct()['p'] ?? 0, 0);
    expect(books.q.stockByProduct()['p'], 0);
  });
  test('大额整批出库再分批退回，库存价值逐分守恒', () {
    const qty = 100000000, cost = 50000000000;
    books.issue('buy', DocType.purchase, [(qty, cost)]);
    books.issue('sell', DocType.sale, [(qty, cost)]);
    final ledger = StockLedgerDao(books.db);
    expect(
      ledger.documentProductFlow(documentId: 'sell', productId: 'p')!.totalCost,
      -cost,
    );
    expect(ledger.costSnapshotOf('p').totalCost, 0);
    for (final n in [1, qty - 1]) {
      books.ret.create(books.form('sell', DocType.sale, n, 500 * n));
    }
    expect(ledger.costSnapshotOf('p').totalCost, cost);
    expect(Money.multiplyDivideRoundHalfUp(-1, 3, 2), -2);
    expect(
      () => Money.multiplyDivideRoundHalfUp(0x7fffffffffffffff, 2, 1),
      throwsRangeError,
    );
  });
}

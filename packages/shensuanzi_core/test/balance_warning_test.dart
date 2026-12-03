// 余额不足提示（2026-12-03 用户裁定 A+B 的 B 半：只提示、不拦）。
//
// 两件事必须钉住：
// ① **判定口径**：付完 ≥ 0 不提示、< 0 提示，金额为 0/负数不提示；
// ② **不拦保存**：余额不足时出单照样成功落库，账户余额如实变负
//    （个体工商户会用微信零钱/私人卡垫付，硬拦会挡正常记账）。
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

const String supplierId = 'p-sup-00000000-0000-7000-8000-000000000001';

void main() {
  setUpAll(useLocalSqlite);
  setUp(resetClock);

  group('accountBalanceWarning（纯函数）', () {
    test('付完仍为正 ⇒ 不提示', () {
      expect(
        accountBalanceWarning(
          accountName: '现金',
          balanceCents: 100000,
          payCents: 30000,
        ),
        isNull,
      );
    });

    test('正好付光 ⇒ 不提示（0 不是负数）', () {
      expect(
        accountBalanceWarning(
          accountName: '现金',
          balanceCents: 30000,
          payCents: 30000,
        ),
        isNull,
      );
    });

    test('付完为负 ⇒ 提示里带账户名、现有余额、本次金额、预期负数', () {
      final String? msg = accountBalanceWarning(
        accountName: '支付宝',
        balanceCents: 150036,
        payCents: 178200,
      );
      expect(msg, isNotNull);
      expect(msg, contains('支付宝'));
      expect(msg, contains('1500.36'));
      expect(msg, contains('1782.00'));
      expect(msg, contains('281.64'), reason: '要说清会变成多少负');
      expect(msg, contains('不影响保存'), reason: '不能让人以为被拦了');
    });

    test('金额 ≤ 0 ⇒ 不提示（没付钱就没什么可提醒）', () {
      expect(
        accountBalanceWarning(
          accountName: '现金',
          balanceCents: 0,
          payCents: 0,
        ),
        isNull,
      );
      expect(
        accountBalanceWarning(
          accountName: '现金',
          balanceCents: -100,
          payCents: -50,
        ),
        isNull,
      );
    });
  });

  group('余额不足时仍然出单并落库（用户裁定：只提示）', () {
    late Db db;
    late QueryDao queries;
    late PurchaseService purchases;

    setUp(() {
      db = newMemoryDb();
      insertProduct(db.raw, productId);
      insertParty(db.raw, supplierId, name: '供货商');
      insertAccount(db.raw, accountId);
      db.raw.execute(
        'UPDATE accounts SET initial_balance = 1000 WHERE id = ?',
        <Object?>[accountId],
      );
      queries = QueryDao(db);
      purchases = PurchaseService(engine: RuleEngine(db), queries: queries);
    });

    tearDown(() => db.close());

    test('付款 ¥188.00 而账户仅 ¥10.00 ⇒ 出单成功，余额变 −¥178.00', () {
      final int before = AccountDao(db).balanceOf(accountId);
      expect(before, 1000, reason: '前置：期初只有 ¥10.00');

      final PurchaseSaved saved = purchases.create(
        PurchaseDraft(
          partyId: supplierId,
          partyName: '供货商',
          date: '2026-12-03',
          lines: <PurchaseLineDraft>[
            const PurchaseLineDraft(
              productId: productId,
              productName: '可乐',
              quantity: '10',
              unitPrice: '18.8',
            ),
          ],
          payments: <PurchasePaymentDraft>[
            const PurchasePaymentDraft(accountId: accountId, amount: '188.00'),
          ],
        ),
      );

      expect(saved.totalCents, 18800, reason: '出单成功（没有被"余额不足"拦住）');
      final int after = AccountDao(db).balanceOf(accountId);
      expect(after, before - 18800, reason: '钱照扣，余额如实变负');
      expect(after, isNegative);
      expect(
        db.raw.select(
          'SELECT COUNT(*) c FROM money_ledger WHERE account_id = ?',
          <Object?>[accountId],
        ).first['c'],
        1,
        reason: '流水确实写了（不是拦住后静默什么都没发生）',
      );
    });
  });
}

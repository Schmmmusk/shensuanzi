// 「每收 ¥100 大约赚 ¥X」（2026-12-05 修的 bug）。
//
// 旧公式少乘 100：毛利率 100% 被印成 ¥1.00。这组用例是那条 bug 的护栏。
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:test/test.dart';

void main() {
  test('毛利率 100%：收入 ¥30、毛利 ¥30 ⇒ 每收 ¥100 赚 ¥100.00（10000 分）', () {
    expect(
      per100ProfitCents(marginCents: 3000, revenueCents: 3000),
      10000,
      reason: '旧公式给 100 分（¥1.00），正是用户看到的错数',
    );
  });

  test('毛利率 65%：收入 ¥100、毛利 ¥65 ⇒ 6500 分（¥65.00）', () {
    expect(per100ProfitCents(marginCents: 6500, revenueCents: 10000), 6500);
  });

  test('毛利率 12.5%：收入 ¥80、毛利 ¥10 ⇒ 1250 分（¥12.50）', () {
    expect(per100ProfitCents(marginCents: 1000, revenueCents: 8000), 1250);
  });

  test('负毛利：符号保留（¥-65 ⇒ -6500 分），文案层再说「亏」', () {
    expect(per100ProfitCents(marginCents: -6500, revenueCents: 10000), -6500);
    // 恰好 -0.5 分 ⇒ 远离零取 -1（而不是 0）—— 正负对称，不会「亏了却显示 0」
    expect(per100ProfitCents(marginCents: -1, revenueCents: 20000), -1);
  });

  test('收入 ≤ 0 ⇒ null（不许除），调用方负责换一句人话', () {
    expect(per100ProfitCents(marginCents: 0, revenueCents: 0), isNull);
    expect(per100ProfitCents(marginCents: -500, revenueCents: 0), isNull);
    expect(per100ProfitCents(marginCents: 6000, revenueCents: -100), isNull);
  });

  test('小数按四舍五入：¥1 收入、¥0.005 毛利 ⇒ 500 分（¥5.00）', () {
    // 0.005/1 = 0.5% ⇒ 每 ¥100 赚 ¥0.50 = 50 分
    expect(per100ProfitCents(marginCents: 5, revenueCents: 100), 500);
  });
}

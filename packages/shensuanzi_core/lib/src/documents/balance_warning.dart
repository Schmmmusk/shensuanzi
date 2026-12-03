/// **余额不足提示**（2026-12-03 用户裁定 A+B 的 B 半）。
///
/// ## 为什么是"只提示、不拦"
///
/// 个体工商户真实会用**微信零钱 / 私人卡**垫付货款，事后补记；
/// 硬拦会把正常记账挡在门外。所以判据只有一条：**算得出来就告诉他**，
/// 保存按钮永远可点（`Agents.md` 纪律 12 的另一面：不替用户做决定，但必须让他知情）。
///
/// ## 为什么放在 core 而不是各页各写一份
///
/// 三处 UI（采购立即付款 / 核销对话框 / 手机端同类入口）需要**同一句话、同一个口径**。
/// 文案与判定写在这里，纯函数、无 IO，可直接单测 —— 与 `quantityConversion` 同款思路。
library;

import '../util/money.dart';

/// 一次付款的余额提示。
///
/// - [balanceCents]：账户**当前**余额（分，可为负）
/// - [payCents]：本次要付出的金额（分，正数）
///
/// 返回 `null` = 不需要提示（付完仍 ≥ 0，或金额不合法）。
String? accountBalanceWarning({
  required String accountName,
  required int balanceCents,
  required int payCents,
}) {
  if (payCents <= 0) return null;
  final int after = balanceCents - payCents;
  if (after >= 0) return null;
  final String now = Money.format(balanceCents);
  final String pay = Money.format(payCents);
  final String negative = Money.format(-after);
  return '注意：「$accountName」当前余额 ¥$now，本次付出 ¥$pay，'
      '保存后余额将为 −¥$negative。（只是提醒，不影响保存）';
}

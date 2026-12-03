/// 收款 / 付款对话框（批次 1a，`docs/rules.md` RULE-004 / RULE-005）。
///
/// **本文件只摆放**：金额边界、提示文案、方向判定全在 core 的
/// `SettlementService`（可 `dart test` 钉住）；这里负责把结论摆出来
/// （`Agents.md` 铁律：判断放纯 Dart）。
///
/// ## 交互要点（reply.md 六个待审查项 · 1 / 2）
///
/// - 金额**预填未收额**，可改小（部分收款）
/// - 超出未收额 → **内联橙色提示**（`errorText`），**不弹窗**
/// - 提交后：SnackBar 说「已收 ¥X，还欠 ¥Y」/「就结清了」
/// - 「顾客给了多少」不在本对话框 —— 那是开单页的现金找零辅助（§AJ·AI-4）
library;

import 'package:flutter/material.dart';
import 'app_dialog.dart';
import 'app_colors.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

/// 打开核销对话框。用户取消 / 直接关闭 → 返回 `null`。
///
/// [verbOverride]（2026-10-07，`docs/reply.md` §2）：退货单的退款入口也用本对话框
/// —— 方向没有区别（照样是一张独立收付款单），但「付款 / 未付」对着退货单读
/// 会让人懵，所以允许调用方给一组更贴切的词（如「退款给客户 / 未退款」）。
/// **只改文案，不改分录**：钱怎么记完全由 `SettlementService` 决定。
Future<SettlementSaved?> showSettlementDialog(
  BuildContext context, {
  required SettlementService service,
  required String targetDocId,
  required int unsettledCents,
  required bool inbound,
  required String partyLabel,
  SettlementVerb? verbOverride,
  void Function(Object error, StackTrace stack)? onStorageFailure,
}) => showDialog<SettlementSaved>(
  context: context,
  builder: (BuildContext dialogContext) => _SettlementDialog(
    service: service,
    targetDocId: targetDocId,
    unsettledCents: unsettledCents,
    inbound: inbound,
    partyLabel: partyLabel,
    verbOverride: verbOverride,
    onStorageFailure: onStorageFailure,
  ),
);

/// 一组动作词（标题 / 按钮 / 输入框 / 「未…」行共用，避免四处各写一遍）。
class SettlementVerb {
  const SettlementVerb({
    required this.action,
    required this.unsettledLabel,
    required this.partyLabel,
  });

  /// 「收款」/「付款」/「退款给客户」——标题与按钮
  final String action;

  /// 「未收」/「未付」/「未退款」
  final String unsettledLabel;

  /// 「客户」/「供应商」/「客户」（退款也是给客户）
  final String partyLabel;
}

class _SettlementDialog extends StatefulWidget {
  const _SettlementDialog({
    required this.service,
    required this.targetDocId,
    required this.unsettledCents,
    required this.inbound,
    required this.partyLabel,
    this.verbOverride,
    this.onStorageFailure,
  });

  final SettlementService service;
  final String targetDocId;

  /// 未收 / 未付额（分）
  final int unsettledCents;

  /// `true` = 收款（对 sale 系）；`false` = 付款（对 purchase 系）
  final bool inbound;

  /// 对方名（散客 / 散采已由 `documentPartyLabel` 转成文字）
  final String partyLabel;

  /// 动作词覆盖（退货单的退款入口用；`null` = 按 [inbound] 取默认词）
  final SettlementVerb? verbOverride;

  /// **#43（2026-10-16）**：记账失败的**原始异常**出口（M15 同款两通道）。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  @override
  State<_SettlementDialog> createState() => _SettlementDialogState();
}

class _SettlementDialogState extends State<_SettlementDialog> {
  late final TextEditingController _amount = TextEditingController(
    text: Money.format(widget.unsettledCents),
  );

  late final List<Account> _accounts = widget.service.activeAccounts();

  /// 账户余额（2026-12-03）：只用于「余额不足提示」，不参与校验。
  late final Map<String, int> _balances = (() {
    try {
      return widget.service.accountBalances();
    } catch (_) {
      return <String, int>{};
    }
  })();

  Account? _account;

  bool _saving = false;

  /// 意外失败（规则拒绝 / 数据库错误）——与内联提示分开：它是「提交后」才知道的
  String? _failure;

  @override
  void initState() {
    super.initState();
    _account = _accounts.isEmpty ? null : _accounts.first;
  }

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  /// 标题 / 按钮 / 输入框用的动作词（退货单可覆盖，见 [SettlementVerb]）
  String get _verb =>
      widget.verbOverride?.action ?? (widget.inbound ? '收款' : '付款');

  /// 「未收 / 未付 / 未退款」那一行
  String get _unsettledLabel =>
      widget.verbOverride?.unsettledLabel ?? '未${widget.inbound ? '收' : '付'}';

  /// 「客户 / 供应商」那一行
  String get _partyWord =>
      widget.verbOverride?.partyLabel ?? (widget.inbound ? '客户' : '供应商');

  /// **硬错误**（拦住提交）：填了但不是数字 / ≤ 0。逻辑在 core。
  String? get _error => SettlementService.amountError(
    rawAmount: _amount.text,
    unsettledCents: widget.unsettledCents,
  );

  /// **超收告知**（橙色，**不拦住提交**）—— §AX·一：
  /// 「实收 ¥100，其中 ¥93 入账、找零 ¥7」。文案在 core，与开单页同源。
  String? get _change => SettlementService.changeNotice(
    rawAmount: _amount.text,
    unsettledCents: widget.unsettledCents,
    inbound: widget.inbound,
  );

  /// 提交按钮文字：超收时改成「记 ¥93 并找零 ¥7」——**用户动作的最终确认**
  /// （§AX·一 裁定原文）。未超收 ⇒ `null`，用默认的「确认收款 / 确认付款」。
  String? get _actionLabel => SettlementService.actionLabel(
    rawAmount: _amount.text,
    unsettledCents: widget.unsettledCents,
  );

  /// 金额合法时的结论句（「就结清了」/「还欠 ¥Y」）
  String? get _resultLine {
    if (_error != null) return null;
    final int? cents = Money.tryParseYuan(_amount.text.trim());
    if (cents == null) return null;
    return SettlementService.resultLine(
      amountCents: cents,
      unsettledCents: widget.unsettledCents,
      inbound: widget.inbound,
    );
  }

  Future<void> _confirm() async {
    if (_error != null) return; // 内联提示已经在屏幕上，用户看得见
    final Account? account = _account;
    if (account == null) {
      setState(() => _failure = '还没有资金账户。先到「账户」页新建一个，再回来$_verb。');
      return;
    }
    final int cents = Money.tryParseYuan(_amount.text.trim())!;

    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      final SettlementSaved saved = widget.service.settle(
        targetDocId: widget.targetDocId,
        accountId: account.id,
        amountCents: cents,
      );
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } on SettlementInvalid catch (error) {
      setState(() {
        _failure = error.message;
        _saving = false;
      });
    } catch (error, stack) {
      // #43：原始异常进日志，界面只给分类文案（M15 两通道）
      widget.onStorageFailure?.call(error, stack);
      setState(() {
        _failure = storageFailureNote(error);
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String? notice = _error;
    final String? change = _change;

    return AppDialog(
      title: Text(_verb),
      content: SizedBox(
        width: 420,
        // ⚠️ 项目铁律：内容一律可滚动（缩放最高档 200%，固定高度会把主按钮顶出屏幕）
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '$_partyWord：${widget.partyLabel}',
                style: const TextStyle(height: 1.6),
              ),
              const SizedBox(height: 4),
              Text(
                '$_unsettledLabel：'
                '¥${Money.formatGrouped(widget.unsettledCents)}',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 12),

              if (_failure != null) ...<Widget>[
                _failureBox(theme),
                const SizedBox(height: 12),
              ],

              TextField(
                key: const Key('settle-amount'),
                controller: _amount,
                enabled: !_saving,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: '本次$_verb金额',
                  suffixText: '元',
                  // 内联提示走 errorText（挂在输入框下面，不弹窗）
                  errorText: notice,
                  helperText: _resultLine ?? '可以只$_verb一部分，剩下的下次再$_verb。',
                  helperMaxLines: 2,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),

              // 超收告知（§AX·一）：**橙色内联**，不拦住提交 ——
              // 「可以不拦人的提醒一律内联」（`ui_principles.md` §1.3）。
              // 必须与开单页**同一句话**（文案在 core 的 `Overpay`）。
              if (change != null) ...<Widget>[
                _changeNotice(theme, change),
                const SizedBox(height: 8),
              ],

              Text('进哪个账户', style: theme.textTheme.bodySmall),
              const SizedBox(height: 4),
              if (_accounts.isEmpty)
                Text(
                  '还没有资金账户，先到「账户」页新建一个。',
                  style: TextStyle(
                    height: 1.6,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                )
              else
                DropdownButton<Account>(
                  key: const Key('settle-account'),
                  value: _account,
                  isExpanded: true,
                  onChanged: _saving
                      ? null
                      : (Account? account) =>
                            setState(() => _account = account),
                  items: <DropdownMenuItem<Account>>[
                    for (final Account account in _accounts)
                      DropdownMenuItem<Account>(
                        value: account,
                        child: Text(
                          account.name,
                          style: const TextStyle(height: 1.6),
                        ),
                      ),
                  ],
                ),

              // 2026-12-03（用户裁定 A+B）：付款方向若余额不够，**只提示不拦**。
              // 收款方向不会把账户变成负数，不提示（少一行噪音）。
              if (!widget.inbound && _account != null)
                Builder(
                  builder: (BuildContext context) {
                    final int? balance = _balances[_account!.id];
                    final int? cents = Money.tryParseYuan(_amount.text.trim());
                    if (balance == null || cents == null) {
                      return const SizedBox.shrink();
                    }
                    final String? warn = accountBalanceWarning(
                      accountName: _account!.name,
                      balanceCents: balance,
                      payCents: cents,
                    );
                    if (warn == null) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        warn,
                        key: const Key('settle-balance-warning'),
                        style: TextStyle(
                          height: 1.6,
                          color: AppColors.warningOrange,
                        ),
                      ),
                    );
                  },
                ),

              const SizedBox(height: 8),
              Text(
                widget.inbound
                    ? '记 1 张收款单：这笔钱进账户，客户的欠款相应减少。'
                    : (widget.verbOverride == null
                          ? '记 1 张付款单：这笔钱出账户，欠供应商的款相应减少。'
                          : '记 1 张付款单：这笔钱从账户里退出去，这张退货单就结清了。'),
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(null),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _confirm,
          // 按钮文字是**用户动作的最终确认**（§AX·一）—— 超收时直接说清会记多少
          child: Text(_saving ? '记账中…' : (_actionLabel ?? '确认$_verb')),
        ),
      ],
    );
  }

  /// 超收告知（橙色）—— 与「错误红」明确区分：它**不拦人**，
  /// 只是把「记多少、找多少」在**提交前**说清（§AX·一 裁定原文的前提）。
  Widget _changeNotice(ThemeData theme, String text) {
    const Color color = AppColors.warningOrange;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: color),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(Icons.info_outline, color: color, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(height: 1.6, color: color),
            ),
          ),
        ],
      ),
    );
  }

  /// 意外失败：说「怎么办」，不把异常原文丢给用户（与建档对话框同款）
  Widget _failureBox(ThemeData theme) {
    final Color color = theme.colorScheme.error;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: color),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(Icons.error_outline, color: color, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(_failure!, style: TextStyle(height: 1.6, color: color)),
          ),
        ],
      ),
    );
  }
}

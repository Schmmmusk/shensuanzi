/// 退货页 —— 从单据详情发起（`sale` / `delivery` / `purchase` 详情 →「退货」，
/// 送货单另有「客户拒收（整单退回）」）。§BI / reply.md 2026-10-04 裁定。
///
/// ## 分工
///
/// - **规则全在 core**：超额 / 类型不符由 `ReturnDraft.validate` +
///   `RuleEngine`（RULE-007/008，含 R-11 成本比例回退）负责；本页只摆放。
/// - **金额默认 = 累计比例法**（裁定 1）：数量一填，金额自动预填；用户改过
///   （`amountTouched`，与 B1a 价格框同一显式布尔套路）就不再覆盖。
/// - **确认对话框**（裁定 4）：退货是**重大且难逆转**的操作 —— 保存前弹窗
///   写清「退哪些、退多少、退到哪」，确认才提交（弹窗只留给危险操作，§1.3）。
/// - **拒收**（`fullReturn`）：预填全部可退量，用户确认即可。
library;

import 'package:flutter/material.dart';
import 'app_dialog.dart';
import 'app_colors.dart';
import 'scaled.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'submit_error_summary.dart';
import 'notice.dart';

class ReturnPage extends StatefulWidget {
  const ReturnPage({
    super.key,
    required this.original,
    required this.service,
    this.fullReturn = false,
    this.onStorageFailure,
  });

  /// 原单（详情页带来的 Document，含类型 / 单号 / 往来方）
  final Document original;

  final ReturnService service;

  /// 拒收模式：预填全部可退量（整单退回）
  final bool fullReturn;

  /// **#43（2026-10-16）**：保存失败的**原始异常**出口（M15 同款两通道：
  /// 界面只给 `storageFailureNote` 的分类文案，异常全文进宿主日志）。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  @override
  State<ReturnPage> createState() => _ReturnPageState();
}

class _ReturnPageState extends State<ReturnPage> {
  final TextEditingController _remark = TextEditingController();
  final TextEditingController _refundAmount = TextEditingController();

  /// 这张原单**现在最多还能退多少钱**（0 = 一分都不能退）。
  ///
  /// 与规则层的拦截**同源**（真实收款 − 已退，都走 `settlements`）——
  /// 所以不会出现「界面让填、提交被拒」的割裂。
  int _refundableCents = 0;

  /// 原单**真实收到过多少钱**（走 `settlements`）。
  ///
  /// 只用来区分「可退 = 0」的两种原因：一分没收过 / 收过的全退完了。
  /// 用户审查 2026-10-30（P2）：说成同一句会让后者以为收款记录丢了。
  int _receivedCents = 0;

  /// 立即退款的账户（`null` = 挂账冲减，不立即退钱）
  Account? _refundAccount;

  /// 退款金额被手改过（§BG 同款显式布尔：编辑非空 = true / 清空 = false；
  /// 没手改时**自动按退货金额合计填入**——真机反馈 §BI·二·补 4）
  bool _refundAmountTouched = false;

  /// 资金账户列表 —— **`initState` 查一次、之后只读缓存**。
  /// ⚠️ 不能在 build 里调 `activeAccounts()`：每次重建都会查库产出**新实例**，
  /// 而用户选中的 `_refundAccount` 是上一次列表里的旧实例 ——
  /// `DropdownButton` 按 `==`（对象同一性）匹配 value 与 items ⇒ 永远匹配不上，
  /// 断言炸、整页卡死（真机踩过：2026-10-04 §BI·二·补 2）。
  List<Account> _accounts = const <Account>[];

  /// 每行的控制器与「金额被手改过」标记（§BG 方案 A 同款套路）
  final Map<String, TextEditingController> _qty =
      <String, TextEditingController>{};
  final Map<String, TextEditingController> _amount =
      <String, TextEditingController>{};
  final Set<String> _amountTouched = <String>{};

  Map<String, ReturnQuota> _quotas = const <String, ReturnQuota>{};
  List<String> _productIds = const <String>[];
  ReturnDraftInvalid? _invalid;
  Map<String, Map<ReturnLineField, String>> _errorsByProduct = {};

  /// 保存失败要**滚回页顶**（§CV·八十 批 1 ③）
  final ScrollController _scroll = ScrollController();

  // 提案 60（乙）：只挂**静态区块** key。退货页只有两块
  // （`ReturnField` 就是 lines + refunds）—— 没有往来方 / 日期 / 备注可跳。
  final GlobalKey _linesKey = GlobalKey();
  final GlobalKey _refundKey = GlobalKey();
  bool _saving = false;

  late final DocType _returnType;

  @override
  void initState() {
    super.initState();
    _returnType = ReturnService.returnTypeFor(widget.original.docType);
    _accounts = widget.service.activeAccounts();
    _refundableCents = widget.service.refundableCentsOf(widget.original.id);
    _receivedCents = widget.service.receivedCentsOf(widget.original.id);
    _quotas = widget.service.quotasFor(
      refDocId: widget.original.id,
      returnType: _returnType,
    );
    _productIds = _quotas.keys.toList(growable: false);
    for (final String pid in _productIds) {
      final ReturnQuota quota = _quotas[pid]!;
      _qty[pid] = TextEditingController(
        text: widget.fullReturn && quota.remainingQuantity > 0
            ? '${quota.remainingEntryQuantity}'
            : '',
      );
      final int? defaultAmount =
          widget.fullReturn && quota.remainingQuantity > 0
          ? quota.remainingAmountCents
          : null;
      _amount[pid] = TextEditingController(
        text: defaultAmount == null ? '' : Money.format(defaultAmount),
      );
      if (widget.fullReturn && defaultAmount != null) _amountTouched.add(pid);
    }
    _syncRefundAmount();
  }

  @override
  void dispose() {
    _scroll.dispose();
    _remark.dispose();
    _refundAmount.dispose();
    for (final TextEditingController c in _qty.values) {
      c.dispose();
    }
    for (final TextEditingController c in _amount.values) {
      c.dispose();
    }
    super.dispose();
  }

  /// 每行**用户选中的单位**（2026-12-02 新裁定；`null` = 沿用原单单位）。
  final Map<String, String?> _unit = <String, String?>{};

  // ---------------------------------------------------------- 草稿合成

  /// 已填了数量的行才进草稿（空行 = 不退这件）。
  ReturnDraft? _draftOrNull() {
    final List<ReturnLineDraft> lines = <ReturnLineDraft>[
      for (final String pid in _productIds)
        if (_qty[pid]!.text.trim().isNotEmpty)
          ReturnLineDraft(
            productId: pid,
            productName: _quotas[pid]!.productName,
            quantity: _qty[pid]!.text,
            amount: _amount[pid]!.text,
            entryUnit: _quotas[pid]!.entryUnit,
            // 2026-12-02：用户在本页选的单位（null = 沿用原单单位）
            // ⚠️ 用 `_unitFor`（已做过"不足一箱回落基础单位"），否则会把
            // 用户点过但用不了的「箱」传下去、按 12 倍算。
            selectedUnit: _unitFor(pid),
            // B-4：原单行录入量 —— 退货换算按原单比例（档案改包装不影响）
            originalEntryQuantity: _quotas[pid]!.originalEntryQuantity,
            baseUnit: _quotas[pid]!.baseUnit,
            packageUnit: _quotas[pid]!.packageUnit,
            packageSize: _quotas[pid]!.packageSize,
            originalQuantity: _quotas[pid]!.originalQuantity,
            originalAmountCents: _quotas[pid]!.originalAmountCents,
            priorReturnedQuantity: _quotas[pid]!.returnedQuantity,
            priorReturnedAmountCents: _quotas[pid]!.returnedAmountCents,
          ),
    ];
    if (lines.isEmpty) return null;
    return ReturnDraft(
      refDocId: widget.original.id,
      originalDocType: widget.original.docType,
      partyId: widget.original.partyId,
      partyName: '',
      lines: lines,
      refunds: _refundAccount == null || _refundAmount.text.trim().isEmpty
          ? const <ReturnRefundDraft>[]
          : <ReturnRefundDraft>[
              ReturnRefundDraft(
                accountId: _refundAccount!.id,
                accountName: _refundAccount!.name,
                amount: _refundAmount.text,
              ),
            ],
      remark: _remark.text,
    );
  }

  // ---------------------------------------------------------- 动作

  /// 切换这一行的退货单位：数量原文**保留**，重算最小单位与默认金额。
  void _pickUnit(String pid, String? unit) {
    setState(() => _unit[pid] = unit);
    // 2026-12-02（用户裁定 ②）：与开单页同一条铁律 ——
    // **没手改过金额** ⇒ 按新单位的换算重算；**手改过** ⇒ 保留用户的值，
    // 只让数量/换算提示跟着变（不把他的数悄悄换掉）。
    if (!_amountTouched.contains(pid)) {
      _onQtyChanged(pid, _qty[pid]!.text);
    } else {
      setState(() {});
    }
  }

  void _onQtyChanged(String pid, String text) {
    // 数量一填：金额自动预填累计比例法的默认值（裁定 1）；
    // 用户手改过（touched）就不再覆盖 —— 与 B1a 价格框同款
    final ReturnQuota? quota = _quotas[pid];
    if (quota == null) return;
    final ReturnLineDraft probe = ReturnLineDraft(
      productId: pid,
      productName: quota.productName,
      quantity: text,
      amount: _amount[pid]!.text,
      entryUnit: quota.entryUnit,
      selectedUnit: _unitFor(pid),
      originalEntryQuantity: quota.originalEntryQuantity,
      baseUnit: quota.baseUnit,
      packageUnit: quota.packageUnit,
      packageSize: quota.packageSize,
      originalQuantity: quota.originalQuantity,
      originalAmountCents: quota.originalAmountCents,
      priorReturnedQuantity: quota.returnedQuantity,
      priorReturnedAmountCents: quota.returnedAmountCents,
    );
    final int? defaultAmount = probe.defaultAmountCents;
    if (!_amountTouched.contains(pid) && defaultAmount != null) {
      _amount[pid]!.text = Money.format(defaultAmount);
    }
    _syncRefundAmount();
    setState(() => _invalid = null);
  }

  void _onAmountChanged(String pid, String text) {
    if (text.trim().isNotEmpty) _amountTouched.add(pid);
    _syncRefundAmount();
    setState(() => _invalid = null);
  }

  /// 退款金额 = 上面各行退货金额的合计（**只在没手改过时自动填**；
  /// 手改过就不覆盖，清空恢复自动 —— 与行金额的 `amountTouched` 同款）。
  /// 行金额非法 / 空的行跳过；合计为 0（还没填）⇒ 清空。
  void _syncRefundAmount() {
    if (_refundAmountTouched) return;
    int total = 0;
    for (final TextEditingController c in _amount.values) {
      final int? cents = Money.tryParseYuan(c.text.trim());
      if (cents != null) total += cents;
    }
    _refundAmount.text = total > 0 ? Money.format(total) : '';
  }

  /// 保存：确认对话框（裁定 4 —— 退货是重大且难逆转的操作）→ 引擎。
  Future<void> _save() async {
    if (_saving) return;
    final ReturnDraft? draft = _draftOrNull();
    if (draft == null) {
      showSnack(context, const SnackBar(content: Text('请先填至少一行的退货数量')));
      return;
    }
    if (draft.validate().containsKey(ReturnField.lines)) {
      showSnack(context, const SnackBar(content: Text('退货金额合计要大于 0')));
      return;
    }

    final bool confirmed = await _confirm(draft);
    if (!confirmed || !mounted) return;

    setState(() => _saving = true);
    try {
      final ReturnSaved saved = widget.service.create(draft);
      if (!mounted) return;
      // ⚠️ **把结果交回调用方，自己不弹提示**（用户裁定 2026-10-30 ⑤）。
      //
      // 从前这里弹一句「退货单已保存，冲减 ¥X」就关窗 —— 用户回到详情页
      // 要跨「金额 / 已收 / 已退货 / 未收」四行心算才知道现在欠多少。
      // 对熟练用户只是麻烦，对目标用户是算错账的来源。
      //
      // 现在由详情页拿到结果后，用服务层算好的方向给一句明确结论。
      Navigator.of(context).pop(saved);
    } on ReturnDraftInvalid catch (error) {
      setState(() {
        _invalid = error;
        _errorsByProduct = {
          for (var i = 0; i < draft.lines.length; i++)
            draft.lines[i].productId: error.lineErrors[i],
        };
        _saving = false;
      });
      _scrollToTop();
    } on RuleRejected catch (error) {
      // #23（裁定甲）：**业务拒绝**（退货超额 / 原单不在了…）—— 规则层文案
      // 已写「怎么办」，照实显示；不调 onStorageFailure（detail 已由引擎
      // 进宿主日志）。草稿保留。
      if (!mounted) return;
      setState(() => _saving = false);
      showSnack(
        context,
        SnackBar(
          content: Text(error.reason),
          duration: const Duration(seconds: 8),
        ),
      );
    } catch (error, stack) {
      // #43：原始异常进日志，界面只给分类文案（M15 两通道，与三张开单页同款）
      widget.onStorageFailure?.call(error, stack);
      if (!mounted) return;
      setState(() => _saving = false);
      showSnack(
        context,
        SnackBar(
          content: Text(storageFailureNote(error)),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  /// 确认对话框（裁定 4）：写清「退什么、退多少、退款到哪」。
  Future<bool> _confirm(ReturnDraft draft) async {
    final int lineCount = draft.lines.length;
    final String refundText = draft.refunds.isEmpty
        ? '不立即退钱，冲减欠款'
        : '立即退款 ¥${Money.formatGrouped(draft.refundedCents)}'
              '（${draft.refunds.first.accountName}）';
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AppDialog(
        title: const Text('确认退货？'),
        content: Text(
          '将退 $lineCount 行商品，金额合计 '
          '¥${Money.formatGrouped(draft.totalCents)}。\n'
          '$refundText。\n\n'
          '退货会冲减这笔交易，保存后不能撤销。',
          style: const TextStyle(height: 1.7),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('再想想'),
          ),
          FilledButton(
            key: const Key('return-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认退货'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  /// 失败时滚回页顶（用户视线在页底的保存按钮）
  void _scrollToTop() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(0);
  }

  /// 把 typed invalid 摊成「人话」列表给页顶摘要（去重保序）
  List<SubmitErrorItem> _submitErrorItems() {
    final ReturnDraftInvalid? invalid = _invalid;
    if (invalid == null) return const <SubmitErrorItem>[];

    (SubmitSection, String) targetOf(ReturnField field) {
      switch (field) {
        case ReturnField.lines:
          return (SubmitSection.lines, '退货明细');
        case ReturnField.refunds:
          return (SubmitSection.payments, '退款');
      }
    }

    final List<SubmitErrorItem> all = <SubmitErrorItem>[
      for (final MapEntry<ReturnField, String> e in invalid.fieldErrors.entries)
        if (e.value.trim().isNotEmpty)
          SubmitErrorItem(
            e.value,
            section: targetOf(e.key).$1,
            sectionLabel: targetOf(e.key).$2,
          ),
      for (final Map<ReturnLineField, String> line in invalid.lineErrors)
        for (final String message in line.values)
          if (message.trim().isNotEmpty)
            SubmitErrorItem(
              message,
              section: SubmitSection.lines,
              sectionLabel: '退货明细',
            ),
    ];

    final Set<String> seen = <String>{};
    return <SubmitErrorItem>[
      for (final SubmitErrorItem item in all)
        if (seen.add(item.message)) item,
    ];
  }

  /// 摘要卡上的「跳到 XX」：把那个区块滚进视口（提案 60 · 乙）。
  Future<void> _jumpTo(SubmitSection section) async {
    final BuildContext? target = switch (section) {
      SubmitSection.lines => _linesKey.currentContext,
      SubmitSection.payments => _refundKey.currentContext,
      // 退货页没有往来方 / 备注区（`ReturnField` 里也没有）；真传进来就不动
      SubmitSection.header => null,
      SubmitSection.remark => null,
    };
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      alignment: 0.12,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  // ---------------------------------------------------------- 摆放

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text('退货 · ${widget.original.docNo}')),
      body: SafeArea(
        child: SingleChildScrollView(
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                '对原单 ${widget.original.docNo}（${widget.original.docType.label}）退货。'
                '每行填「本次退货数量」，金额会按原单比例自动算好，可以改。',
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
              const SizedBox(height: 16),
              // §CV·八十 批 1 ③：由纯 Text 换成统一摘要（带条数）
              // 提案 60（乙）：可跳的区块只有两块（明细 / 退款）
              SubmitErrorSummary(items: _submitErrorItems(), onJump: _jumpTo),
              KeyedSubtree(
                key: _linesKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final String pid in _productIds) _lineCard(theme, pid),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              KeyedSubtree(key: _refundKey, child: _refundSection(theme)),
              const SizedBox(height: 16),
              _remarkField(),
              const SizedBox(height: 24),
              FilledButton.icon(
                key: const Key('return-save'),
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.undo_outlined),
                label: Text(_saving ? '保存中…' : '保存退货单'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 这一行**实际生效**的单位 = 用户选择（或原单单位），但**不足一整箱时强制回基础单位**。
  ///
  /// 判据：`剩余可退 < 包装换算率` ⇒ 用户根本退不了整箱，让他停在「箱」上只会
  /// "填完再被红字打回"（2026-12-02 真机）。
  String _unitFor(String pid) {
    final ReturnQuota? quota = _quotas[pid];
    if (quota == null) return '';
    final String base = quota.baseUnit ?? '';
    final String pkg = quota.packageUnit ?? '';
    final int? size = (quota.packageSize ?? 0) > 0 ? quota.packageSize : null;
    final String candidate = _unit[pid] ?? quota.entryUnit ?? base;
    if (size != null && candidate == pkg && quota.remainingQuantity < size) {
      return base;
    }
    return candidate;
  }

  Widget _lineCard(ThemeData theme, String pid) {
    final ReturnQuota quota = _quotas[pid]!;
    final String baseUnit = quota.baseUnit ?? '';
    // 2026-12-02（真机防呆）：原单按「箱」录、但剩余不足一箱时默认落到「盒」——
    // 否则一进页面就停在"箱"上，用户照着填再被打回（见 `_unitFor`）。
    final String unit = _unitFor(pid);
    final String baseSuffix = baseUnit.isEmpty ? '' : ' $baseUnit';
    // 录入单位是包装（≠ 基本单位）⇒ 输入按「箱」、配额数字按「瓶」——
    // 两者必须分开说清（§BI·二·补 3：曾把瓶数缀「箱」，用户被误导填 120）。
    final bool byPackage =
        unit.isNotEmpty && baseUnit.isNotEmpty && unit != baseUnit;
    final int? size =
        (byPackage && quota.packageSize != null && quota.packageSize! > 0)
        ? quota.packageSize
        : null;
    // ⚠️ 2026-12-02（真机复测）：防呆判据**不能**用上面那个 `size` —— 它依赖
    // "当前单位是不是包装"，而"剩余不足一箱"时当前单位已经被回落成「盒」，
    // 于是 `size == null` ⇒ `canPickPackage == true` ⇒ 橙色字永远不出现、
    // 「箱」也变成可点（点了又被回落，看着像点不动）。
    // 这里改用**商品自己的包装换算率**，与当前单位无关。
    final int? pkgSize = (quota.packageSize ?? 0) > 0
        ? quota.packageSize
        : null;
    String? boxGuide;
    if (byPackage) {
      final String pkg = unit;
      if (size == null) {
        boxGuide = '退货数量按「$pkg」填写。';
      } else {
        final int whole = quota.remainingQuantity ~/ size;
        final int rest = quota.remainingQuantity % size;
        boxGuide = rest == 0
            ? '退货数量按「$pkg」填写：1 $pkg = $size$baseSuffix，'
                  '最多可退 $whole $pkg。'
            : '退货数量按「$pkg」填写：1 $pkg = $size$baseSuffix，'
                  '最多可退 $whole $pkg（余 $rest$baseSuffix 不足一箱）。';
      }
    }
    // 剩余可退够不够一整箱（`size == null` ⇒ 没有包装换算，永远可点）
    final bool canPickPackage =
        pkgSize == null || quota.remainingQuantity >= pkgSize;

    final Map<ReturnLineField, String>? errors = _invalid == null
        ? null
        : _errorsByProduct[pid];
    // 超额提示：**实时**内联橙色（裁定 R2 细节 2：不拦人，保存时校验兜底）
    final int? liveQty = int.tryParse(_qty[pid]!.text.trim());
    final int? liveBase = liveQty == null
        ? null
        : toBaseQuantity(
            entryQuantity: liveQty,
            // ⚠️ 2026-12-02（真机 P0）：这里原来传的是 `quota.entryUnit`（**原单**单位），
            // 用户切到「箱」后提示仍按原单的「盒」算 ⇒ 「填 60 箱 = 60 盒」。
            // 必须传**当前选中的单位**（`unit`），60 箱 × 12 = 720 盒。
            entryUnit: unit,
            baseUnit: quota.baseUnit ?? '',
            packageUnit: quota.packageUnit,
            packageSize: quota.packageSize,
          ).baseQuantityOrNull;
    final bool overQty = liveBase != null && liveBase > quota.remainingQuantity;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              quota.productName,
              style: const TextStyle(height: 1.6, fontWeight: FontWeight.w600),
            ),
            Text(
              '原量 ${quota.originalQuantity}$baseSuffix / '
              '已退 ${quota.returnedQuantity}$baseSuffix / '
              '可退 ${quota.remainingQuantity}$baseSuffix',
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
            if (boxGuide != null) ...<Widget>[
              const SizedBox(height: 2),
              Text(
                boxGuide,
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
            ],
            const SizedBox(height: 8),
            // ---- 按哪个单位退（2026-12-02 新裁定）----
            //
            // 旧裁定 3 是「沿用原单单位，不许切」；用户要求「按箱或按瓶退，
            // 与开单页 1:1」。这里只给**商品的两种真单位**（最小 / 包装），
            // 不提供自由输入 —— 额度判断永远按最小单位，超额照样拦。
            if (pkgSize != null &&
                (quota.packageUnit ?? '').isNotEmpty) ...<Widget>[
              Wrap(
                spacing: 8,
                children: <Widget>[
                  ChoiceChip(
                    key: Key('return-unit-base-$pid'),
                    label: Text(quota.baseUnit ?? ''),
                    selected: unit == (quota.baseUnit ?? ''),
                    onSelected: (_) => _pickUnit(pid, quota.baseUnit),
                  ),
                  // 2026-12-02（真机防呆）：剩余可退 **不足一整箱** ⇒ 禁用「箱」。
                  // 不禁用的话用户能填 60 箱，再被红字打回来 —— 那是"先让他犯错"。
                  // 现在点不了，并且下面直接说清楚"按盒退"。
                  ChoiceChip(
                    key: Key('return-unit-package-$pid'),
                    label: Text(quota.packageUnit ?? ''),
                    selected: unit == (quota.packageUnit ?? ''),
                    onSelected: canPickPackage
                        ? (_) => _pickUnit(pid, quota.packageUnit)
                        : null,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              if (!canPickPackage)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '剩余可退数量不足 1 ${quota.packageUnit}，请按【${quota.baseUnit ?? ''}】退货',
                    key: Key('return-package-blocked-$pid'),
                    style: const TextStyle(
                      height: 1.6,
                      color: AppColors.warningOrange,
                    ),
                  ),
                ),
            ],
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    key: Key('return-qty-$pid'),
                    controller: _qty[pid],
                    // 保存期间锁输入（#N-i 裁定甲：退货页必补）—— 与另外三个
                    // 提交页同源。_save() 开头虽有 `if (_saving) return;`
                    // 挡重复提交，但**不挡「保存中改数字」**：那会让界面显示的
                    // 数量与已提交出去的单据不一致。
                    enabled: !_saving,
                    keyboardType: const TextInputType.numberWithOptions(),
                    onChanged: (String text) => _onQtyChanged(pid, text),
                    decoration: InputDecoration(
                      labelText: unit.isEmpty ? '退货数量' : '退货数量（$unit）',
                      isDense: true,
                      errorText: errors?[ReturnLineField.quantity],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: Key('return-amount-$pid'),
                    controller: _amount[pid],
                    enabled: !_saving,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (String text) => _onAmountChanged(pid, text),
                    decoration: InputDecoration(
                      labelText: '退货金额（元）',
                      isDense: true,
                      errorText: errors?[ReturnLineField.amount],
                    ),
                  ),
                ),
              ],
            ),
            // 实时换算：按箱填时把瓶数亮出来（金额与库存口径都以瓶为准，
            // 用户不再需要心算 —— §BI·二·补 3）
            if (byPackage && liveBase != null) ...<Widget>[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '填 $liveQty $unit = $liveBase$baseSuffix',
                  style: TextStyle(
                    height: 1.6,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                ),
              ),
            ],
            // 超额提示：内联橙色不拦人（裁定 R2 细节 2），保存时校验兜底
            if (overQty &&
                errors?[ReturnLineField.quantity] == null) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                '超过可退数量：最多可退 ${quota.remainingQuantity}$baseSuffix',
                style: const TextStyle(
                  height: 1.6,
                  color: AppColors.warningOrange,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 退款上限的说明：把「原单剩余额度」与「本次最多可退」分开说。
  String _refundHintText() {
    final int thisReturn = _draftOrNull()?.totalCents ?? 0;
    final String left = '这张单还剩 ¥${Money.formatGrouped(_refundableCents)} 可退';
    if (thisReturn <= 0) return '$left。';
    final int thisMax = thisReturn < _refundableCents
        ? thisReturn
        : _refundableCents;
    return '$left；本次退货 ¥${Money.formatGrouped(thisReturn)}，'
        '所以最多退 ¥${Money.formatGrouped(thisMax)}。';
  }

  Widget _refundSection(ThemeData theme) {
    final List<Account> accounts = _accounts;
    // ⚠️ ⑥（用户裁定 2026-10-30）：**原单没收到过钱就不显示退款卡片**。
    //
    // 从前这里只看「有没有选账户」，不看原单收过钱没有 —— 一张已签收、一分未收的
    // 送货单照样能填退款金额，提交后生成一张 payment 单，**账上凭空多一笔支出**。
    // 用户原话：「这种问题发生了后果更难收拾。」
    if (_refundableCents <= 0) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('立即退款（可选）', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            // 两种原因，两句话 —— 不能合并：
            //   · 一分钱没收过 ⇒ 现在退不了，但以后收到钱还能退
            //   · 收过的钱全退完了 ⇒ 已经退到头了
            _receivedCents <= 0
                ? '这张单还没收到过钱，所以没有可退的款 —— 退货后会直接冲减欠款。'
                      '等以后真的收到钱了，再退也不迟。'
                : '这张单收到过的钱已经全部退完了，没有可退的款 —— '
                      '退货后会直接冲减欠款。',
            key: const Key('return-no-refundable'),
            style: TextStyle(
              height: 1.6,
              color: theme.textTheme.bodySmall?.color,
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('立即退款（可选）', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        // 把上限摆出来：用户不用猜「能退多少」，也不用提交后才发现被拒。
        //
        // ⚠️ 要区分**两个数**（2026-10-30 用户审查）：
        //   · 原单还剩多少累计退款额度（`_refundableCents`）
        //   · 本次最多能退 = min(那个额度, **本次退货金额**)
        // 只显示前者会让「原单还能退 100、本次只退 30」的用户以为能填 100。
        Text(
          _refundHintText(),
          key: const Key('return-refundable-hint'),
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
        const SizedBox(height: 8),
        if (accounts.isEmpty)
          Text(
            '没有可用资金账户 —— 退款先挂账冲减，之后可以在收款 / 付款里处理。',
            style: TextStyle(
              height: 1.6,
              color: theme.textTheme.bodySmall?.color,
            ),
          )
        else
          LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              // 2026-11-18（极窄护栏）：`Row[Expanded(3), Expanded(2)]` 在 108 宽 +
              // 2 倍字号下，`DropdownButton` 自己的内部 Row 只剩 4 px ⇒ 溢出 20 px
              //（`return_page.dart:683`）。窄了就上下叠，宽了仍并排。
              // 断点 300 是「账户下拉 + 金额输入各占一行也放得下」的经验值；
              // `isNarrowOf` 会按字号放大 ⇒ 2 倍字号时阈值自动变 600。
              final Widget accountField = InputDecorator(
                decoration: const InputDecoration(
                  labelText: '退款账户',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                child: DropdownButton<Account>(
                  value: _refundAccount,
                  isDense: true,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  hint: const Text('不退钱（挂账冲减）'),
                  items: <DropdownMenuItem<Account>>[
                    for (final Account account in accounts)
                      DropdownMenuItem<Account>(
                        value: account,
                        child: Text(
                          account.name,
                          style: const TextStyle(height: 1.6),
                        ),
                      ),
                  ],
                  // 保存期间锁输入（#N-i 裁定甲）：DropdownButton 没有
                  // `enabled` 参数，同 purchase_page:1615 的写法用
                  // `onChanged: null` 禁用。
                  onChanged: _saving
                      ? null
                      : (Account? account) =>
                            setState(() => _refundAccount = account),
                ),
              );
              final Widget amountField = TextField(
                key: const Key('return-refund-amount'),
                controller: _refundAmount,
                enabled: !_saving,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                onChanged: (String text) => setState(
                  () => _refundAmountTouched = text.trim().isNotEmpty,
                ),
                decoration: const InputDecoration(
                  labelText: '退款金额（元）',
                  helperText: '不填 = 挂账；自动按退货金额合计填入',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              );
              if (isNarrowOf(context, constraints.maxWidth, base: 300)) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    accountField,
                    const SizedBox(height: 8),
                    amountField,
                  ],
                );
              }
              return Row(
                children: <Widget>[
                  Expanded(flex: 3, child: accountField),
                  const SizedBox(width: 8),
                  Expanded(flex: 2, child: amountField),
                ],
              );
            },
          ),
      ],
    );
  }

  Widget _remarkField() => TextField(
    key: const Key('return-remark'),
    controller: _remark,
    enabled: !_saving,
    maxLines: 2,
    decoration: const InputDecoration(
      labelText: '备注（可选）',
      border: OutlineInputBorder(),
    ),
  );
}

/// 单据详情页（批次 1a，`docs/reply_review.md` §AM·二 / §AO）。
///
/// **无导航入口** —— 从单据列表的行点击 `push` 进来（1a 把「行点击 = 复制单号」
/// 改成「行点击 = 打开详情」；复制单号挪到本页）。
///
/// ## 显示什么
///
/// 单号 / 类型 / 对方 / 时间 / 金额 / 已收付 / 未收 / 状态 / 明细行 / **核销去向**
///
/// ## 操作按钮（按类型与状态动态，见 §AL·二 的分支清单）
///
/// | 单据 | 条件 | 按钮 |
/// |---|---|---|
/// | `sale` 系（有客户） | 未收 > 0 | **[收款]**（RULE-004） |
/// | `purchase` 系（有供应商） | 未付 > 0 | **[付款]**（RULE-005） |
/// | `delivery` | `in_transit` | **[签收]**（1b）+ **[客户拒收（整单退回）]**（§BI） |
/// | `sale` / `purchase` / 已签收 `delivery` | 服务已接 | **[退货]**（RULE-007/008，§BI） |
/// | `sale_return` / `purchase_return` | **未退款 > 0** | **[退款给客户 / 收供应商退款]**（2026-10-07，`docs/reply.md` §2：走同一套核销流程，生成独立收付款单） |
/// | `receipt` / `payment` | — | 只读 + **核销去向** |
/// | 全部 | — | **[复制单号]** |
///
/// 逻辑全在 core（`SettlementService`），本页只摆放（`Agents.md` 铁律）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'app_colors.dart';
import 'wide_table.dart';
import 'package:flutter/services.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'scaled.dart';

import 'settlement_dialog.dart';
import 'return_page.dart';
import 'notice.dart';

/// 盘点单某一行的「账面 → 实盘（差额）」文案（2026-11-28）。
///
/// ## 为什么单独抽成顶层函数
///
/// 上一版这里用 `Money.formatGrouped`（**金额**格式化，入参是「分」）去印
/// **件数**：1440 件被印成 `14.40`、27 件印成 `0.27`，差额 1413 印成 `14.13`。
/// 用户看到「账面 0.27 → 实盘 14.40」以为自己有三万块钱的货对不上。
/// 件数是**整数**，不能走金额格式化 —— 抽成纯函数，`dart test` 直接钉住。
///
/// ## 单位口径
///
/// - 实盘：有录入单位（且与基础单位不同）⇒ `60 箱（1440 件）`，否则 `1440 件`；
/// - 账面 / 差额：**一律用基础单位**并显式写出单位名 ——
///   账面不一定是整箱（27 件 = 1 箱 3 件，写 1.125 箱只会更乱）。
String stocktakeDiffText({
  required int book,
  required int actual,
  required int diff,
  String? baseUnit,
  String? entryUnit,
  int? entryQuantity,
}) {
  String qty(int n) => baseUnit == null ? '$n' : '$n $baseUnit';
  final bool entryIsPackage =
      entryUnit != null &&
      entryQuantity != null &&
      (baseUnit == null || entryUnit != baseUnit);
  // 2026-11-28 二改（用户）：**基础单位打头、原文单位进括号**。
  //
  // 上一版是「实盘 60 箱（1440 件）」，与左边的「账面 27 件」**单位不同** ——
  // 27 和 60 摆在一起，读者会以为盘盈 33；后面却写 +1413。数字没错，读法错了。
  // 现在是「实盘 1440 件（60 箱）」：1440 − 27 = 1413，**同一单位、逻辑闭环**；
  // 用户熟悉的「箱」仍保留在括号里，不丢信息。
  final String actualText = entryIsPackage
      ? '${qty(actual)}（$entryQuantity $entryUnit）'
      : qty(actual);
  final String diffText = diff == 0
      ? '无变化'
      : diff > 0
      ? '盘盈 +${qty(diff)}'
      : '盘亏 ${qty(diff.abs())}';
  return '账面 ${qty(book)} → 实盘 $actualText · $diffText';
}

/// 单据详情·明细切表格的最小宽度（与列表页同值 720）
const double kDetailTableMinWidth = 720;

class DocumentDetailPage extends StatefulWidget {
  const DocumentDetailPage({
    super.key,
    required this.documentId,
    required this.settlements,
    this.deliveries,
    this.products,
    this.returnService,
    this.onChanged,
    this.onStorageFailure,
    this.originDocNo,
    this.stackDepth = 0,
  });

  final String documentId;

  /// 核销服务（读详情 + 执行核销）
  final SettlementService settlements;

  /// 送货服务（批次 1b：`in_transit` 的送货单要显示 **[签收]**）。
  /// `null` = 签收入口不可用（与其余可选服务同款判定）。
  final DeliveryService? deliveries;

  /// 明细行要显示商品名；`null` = 只显示数量与单价
  final ProductService? products;

  /// 退货服务（§BI R2：`sale` / `delivery` / `purchase` 详情的 **[退货]** 与
  /// **[客户拒收]** 入口）。`null` = 入口不可用（与其他可选服务同款判定）。
  final ReturnService? returnService;

  /// 核销成功后回调（列表页据此刷新）
  final VoidCallback? onChanged;

  /// **#43（2026-10-16）**：保存失败的**原始异常**出口（M15 同款两通道：
  /// 界面只给 `storageFailureNote` 的分类文案，异常全文进宿主日志）。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  /// **原单单号**（F4，2026-10-25 裁定 D3 乙）。
  ///
  /// 详情页之间可以互相跳（原单 → 退货单 → 退货单里的核销 → 收付款单…），
  /// 每跳一层都是 `push`，用户要退三四次才回得去 —— 复跑实测「被困在单据里」。
  /// 裁定是**保留跳转 + 面包屑**：从关联单进来时记住"我从哪张单来的"，
  /// 页面顶部给一个「回到原单 XS…」，一次弹回。
  final String? originDocNo;

  /// 距离原单**跳了几层**（原单本身 = 0）。「回到原单」按它 `pop` 这么多次。
  final int stackDepth;

  @override
  State<DocumentDetailPage> createState() => _DocumentDetailPageState();
}

class _DocumentDetailPageState extends State<DocumentDetailPage> {
  DocumentSummary? _summary;
  List<DocumentLine> _lines = const <DocumentLine>[];
  List<SettlementView> _links = const <SettlementView>[];

  /// 这张单被退过什么（§审查 2026-10-05）—— 「为什么 60 的单收 40 就结清了」
  List<DocumentSummary> _returns = const <DocumentSummary>[];

  /// 这张单产生的**库存流水差额**（商品 → 带符号数量）。
  /// 只有盘点单用：账面 = 实盘 − 差额（§审查 OBS-09②）。
  Map<String, int> _stockFlow = const <String, int>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  bool _allGoodsReturned = false;

  void _load() {
    final DocumentSummary? summary = widget.settlements.summaryOf(
      widget.documentId,
    );
    _summary = summary;
    _allGoodsReturned =
        summary != null &&
        summary.returnedCount > 0 &&
        widget.settlements.allGoodsReturned(summary.document);
    if (summary == null) {
      _lines = const <DocumentLine>[];
      _links = const <SettlementView>[];
      _returns = const <DocumentSummary>[];
      _stockFlow = const <String, int>{};
      return;
    }
    _lines = widget.settlements.linesOf(widget.documentId);
    _returns = widget.settlements.returnsAgainst(widget.documentId);
    // §审查 OBS-09②：盘点单的行是**实盘数**，光看行看不出「盘之前是多少」——
    // 差额只能从该单的库存流水反推
    _stockFlow = summary.document.docType == DocType.stocktake
        ? widget.settlements.stockFlowOf(widget.documentId)
        : const <String, int>{};
    // 收款 / 付款单 → 这笔钱核销了哪些单；被核销单 → 被哪些收款核销过
    final bool isMoneyDoc =
        summary.document.docType == DocType.receipt ||
        summary.document.docType == DocType.payment;
    _links = isMoneyDoc
        ? widget.settlements.allocationsOf(widget.documentId)
        : widget.settlements.settledBy(widget.documentId);
  }

  String get _partyLabel => documentPartyLabel(
    _summary?.partyName,
    _summary?.document.docType ?? DocType.sale,
  );

  Future<void> _settle() async {
    final DocumentSummary? summary = _summary;
    if (summary == null) return;
    final bool? inbound = SettlementService.isInbound(summary.document.docType);
    if (inbound == null) return;

    final int unsettled = widget.settlements.cashToSettleOf(summary.document);
    // 退货单走同一套流程，只把词换成「退款」——
    // 「付款 / 未付」对着退货单读会让人懵（2026-10-07，`docs/reply.md` §2）
    final bool isReturn = SettlementService.isReturnType(
      summary.document.docType,
    );
    final SettlementSaved? saved = await showSettlementDialog(
      context,
      service: widget.settlements,
      targetDocId: widget.documentId,
      unsettledCents: unsettled,
      inbound: inbound,
      partyLabel: _partyLabel,
      verbOverride: isReturn
          ? SettlementVerb(
              action: _refundVerb(summary.document),
              unsettledLabel: '未退款',
              partyLabel: '客户',
            )
          : null,
      onStorageFailure: widget.onStorageFailure,
    );
    if (!mounted || saved == null) return;

    setState(_load);
    widget.onChanged?.call();

    final String tail = saved.targetUnsettledAfterCents <= 0
        ? (isReturn ? '这张退货单退清了。' : '这张单已结清。')
        : (isReturn
              ? '还差 ¥${Money.formatGrouped(saved.targetUnsettledAfterCents)} 没退。'
              : '还欠 ¥${Money.formatGrouped(saved.targetUnsettledAfterCents)}。');
    showSnack(
      context,
      SnackBar(
        content: Text(
          '${isReturn ? '已退' : '已${saved.inbound ? '收' : '付'}'} '
          '¥${Money.formatGrouped(saved.amountCents)}（${saved.docNo}）。$tail',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// 打开另一张单（「退货记录」点进去看那张退货单）。
  ///
  /// 复用同一个页面与同一批服务 —— 退货单的详情页结构与本页完全一样。
  Future<void> _openDoc(String id) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => DocumentDetailPage(
          documentId: id,
          settlements: widget.settlements,
          deliveries: widget.deliveries,
          products: widget.products,
          returnService: widget.returnService,
          // F4（D3 乙）：把"我是从哪张单来的"一路带下去 —— 最外层的单号 +
          // 已跳层数，页面顶部据此给「回到原单」。
          originDocNo: widget.originDocNo ?? _summary?.document.docNo,
          stackDepth: widget.stackDepth + 1,
          // ⚠️ 必须透传：否则从「退货记录」点进去的那一页会**丢掉**保存失败的
          // 原始异常出口（#43 / M15 两通道），错误只剩一句「请再试一次」
          onStorageFailure: widget.onStorageFailure,
        ),
      ),
    );
    if (!mounted) return;
    setState(_load);
    widget.onChanged?.call();
  }

  /// 「回到原单 XS…」—— 一次 `pop` 回最外层那张单（F4 / D3 乙）。
  Widget _backToOrigin(ThemeData theme) => Align(
    alignment: Alignment.centerLeft,
    child: TextButton.icon(
      key: const Key('detail-back-to-origin'),
      onPressed: () {
        final NavigatorState nav = Navigator.of(context);
        for (int i = 0; i < widget.stackDepth && nav.canPop(); i++) {
          nav.pop();
        }
      },
      icon: const Icon(Icons.subdirectory_arrow_left, size: 18),
      label: Text('回到原单 ${widget.originDocNo}'),
    ),
  );

  void _copyDocNo() {
    final String? docNo = _summary?.document.docNo;
    if (docNo == null) return;
    // 剪贴板写入**不等待**（与单据列表同款：平台通道的 Future 在测试里永不完成）
    unawaited(Clipboard.setData(ClipboardData(text: docNo)));
    showSnack(
      context,
      SnackBar(
        content: Text('已复制单号 $docNo'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final DocumentSummary? summary = _summary;

    return Scaffold(
      appBar: AppBar(
        title: const Text('单据详情'),
        actions: <Widget>[
          if (summary != null)
            TextButton.icon(
              key: const Key('copy-doc-no'),
              onPressed: _copyDocNo,
              icon: const Icon(Icons.copy, size: 18),
              label: const Text('复制单号'),
            ),
        ],
      ),
      body: SafeArea(
        child: summary == null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    '找不到这张单。\n可能已经被删掉，或者数据目录换过了。',
                    textAlign: TextAlign.center,
                    style: TextStyle(height: 1.8, color: theme.hintColor),
                  ),
                ),
              )
            : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // F4（D3 乙）：从关联单进来时给一条面包屑 —— 详情页可以
                    // 原单 → 退货单 → 核销 → 收付款单 一路下钻，退三四次才回得去。
                    if (widget.originDocNo != null) ...<Widget>[
                      _backToOrigin(theme),
                      const SizedBox(height: 8),
                    ],
                    _header(theme, summary),
                    const SizedBox(height: 16),
                    _amountCard(theme, summary),
                    // F8（2026-10-26 复跑）：明细是这张单**本身**的内容，必须排在
                    // 「退货记录 / 核销去向」这些**后续动作**之前 —— 复跑原话：
                    // 「点进来是想看这张单卖了什么，不是先看它退过什么」。
                    // ⚠️ 退货记录**仍留在上半页**（#26 批 3 甲案的"救生圈"：
                    // 列表把退货单折进主单行，这一块是它的唯一入口），
                    // 只是让到明细之后 —— 不是把它压回页底。
                    if (_lines.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 16),
                      _sectionTitle(theme, '明细'),
                      const SizedBox(height: 6),
                      // F5：盘点单的 unit_price 恒为 0（`total_amount = 0` 的硬约束），
                      // 显示「¥0.00 × 5」只会添乱 —— 那一档的「盘前/差异」
                      // 由 `_stocktakeDiffLine` 负责说。
                      _linesTable(
                        theme,
                        showUnitPrice:
                            summary.document.docType != DocType.stocktake,
                      ),
                    ],
                    // 2026-11-22（用户二次裁定）：**动作按钮提到「退货记录」之前**
                    // —— 想退货/签收/收款时，视线先要落到"我能做什么"，
                    // 而不是先滚过一串"发生过什么"。位置在明细之后（F8 要的
                    // 「先看这张单卖了什么」不动）。
                    const SizedBox(height: 16),
                    _actionRow(theme, summary),
                    // §审查 2026-10-05：退过货才显示（没退过的单不该多一块空白）
                    //
                    // ⚠️ **位置在 2026-10-18 上移到这里**（#26 批 3 甲案的**强制补偿项**）：
                    // 列表把退货单折进了主单行，如果这一块还压在页面底部，用户会
                    // 真的以为「退货单没了」（`docs/reply.md`：「这是甲案的救生圈」）。
                    if (_returns.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 16),
                      _returnsSection(theme),
                    ],
                    // 核销去向：**有内容就上移**（#26 批 3 收尾）。
                    // 列表把「只核销了这一张单」的收付款单折进了主单行，
                    // 所以这一块是那些单的**唯一入口** —— 压到页面底部
                    // 就等于「还得自己翻」（用户复跑的意见）。
                    if (_links.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 16),
                      _linksSection(theme, summary),
                    ],
                    const SizedBox(height: 20),
                    // 空态留在底部：没有核销时不该在首屏占一块「还没有被核销过」
                    if (_links.isEmpty) _linksSection(theme, summary),
                  ],
                ),
              ),
      ),
    );
  }

  // ---------------------------------------------------------------- 区块

  Widget _header(ThemeData theme, DocumentSummary summary) {
    final Document doc = summary.document;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        // 2026-11-22（用户）：「单据号打头阵，最重要的客户名、开单时间却被排到后面」。
        // 单号是**机器认的**东西（对账 / 复制时才用），客户名才是人找单时先扫的。
        // 现在的顺序：**对方（大）→ 业务日期 → 单号（小）→ 录入时刻**。
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _partyLabel,
                style: const TextStyle(
                  height: 1.6,
                  fontWeight: FontWeight.w700,
                  fontSize: 18,
                ),
              ),
            ),
            Text(doc.docType.label, style: const TextStyle(height: 1.6)),
          ],
        ),
        // §BG 方案甲：`occurred_at` 是**业务日期**（天粒度，可补录改日期），
        // 套带时分的格式会印出误导性的「00:00」（真机踩过）⇒ 只显示到日；
        // 真实录入时刻在 `created_at`（各司其职），另起一行小字。
        Text(formatDate(doc.occurredAt), style: const TextStyle(height: 1.6)),
        // 单号与录入时刻**并在一行**：① 头部仍是三行（不把下面的内容往下挤，
        // 既有用例点「退货记录」那一行时不会滚出视口）；② 单号必须是**独立的
        // `Text(doc.docNo)`** —— 既有用例按精确文本找它，拼成「单号 XS…」会落空。
        //
        // ⚠️ 2026-11-22 用户：**同一行里别再出现"两个版本的时间"**
        //（上一版是 `2026-11-05` 与 `录入于 2026-11-05 18:21` 并排，同一日期写两遍、
        // 一遍带时分一遍不带）。现在：业务日期那行负责"哪一天"，这里只补**时分**；
        // 只有**补录**（录入天 ≠ 业务天）时才把录入日期带上 —— 那时它是必需信息。
        Row(
          children: <Widget>[
            Text(
              doc.docNo,
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
            Expanded(
              child: Text(
                '　·　${_recordedAtText(doc)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _amountCard(ThemeData theme, DocumentSummary summary) {
    final Document doc = summary.document;
    // §审查 BUG-04：真实未收 = 金额 − 已核销 − 该单累计退货冲减
    final int unsettled = widget.settlements.cashToSettleOf(summary.document);
    final bool fullyReturned = _allGoodsReturned;
    final int unsettledShown = unsettled < 0 ? 0 : unsettled;
    final int pendingRefund = unsettled < 0 ? -unsettled : 0;
    final bool isCancelled = doc.status == DocStatus.cancelled;
    final bool isMoneyDoc =
        doc.docType == DocType.receipt || doc.docType == DocType.payment;
    // 退货单：金额/未结清两行的口径是「该退的钱 / 还没退的钱」
    final bool isReturnDoc = SettlementService.isReturnType(doc.docType);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _kv(
              theme,
              isReturnDoc ? '应退金额' : '金额',
              '¥${Money.formatGrouped(doc.totalAmount)}',
              big: true,
            ),
            // 收付款单自身没有「已收/未收」（它**就是**那笔钱），只对被核销单显示。
            // 退货单上这一行读作「已退款」（`docs/reply.md` §2 的口径）
            if (!isMoneyDoc && doc.paidAmount != 0)
              _kv(
                theme,
                isReturnDoc ? '已退款' : '已${_moneyVerb(doc)}',
                '¥${Money.formatGrouped(doc.paidAmount)}',
              ),
            // §审查 2026-10-05：退过货就把冲减额摆出来 —— 否则用户会问
            // 「单子明明 60，为什么给 40 就说结清了」。作废单也显示（它是事实）。
            if (!isMoneyDoc && summary.returnedCents != 0)
              _kv(
                theme,
                '已退货',
                '−¥${Money.formatGrouped(summary.returnedCents)}',
              ),
            // 2026-11-22（用户）：退过货的单，金额卡里三行算不平 ——
            // 「金额 ¥10 / 已收 ¥10 / 已退货 −¥5 / 多收 ¥5 / 已结清」，
            // 用户得自己做减法才知道"实际应该只收 5"。这里把净额**写出来**。
            // ⚠️ 只**新增**一行，不改既有行的文案与顺序（既有断言仍成立）。
            if (!isMoneyDoc && summary.returnedCents != 0)
              _kv(
                theme,
                isReturnDoc ? '净退金额' : '实际应${_moneyVerb(doc)}',
                '¥${Money.formatGrouped((doc.totalAmount - summary.returnedCents).clamp(0, doc.totalAmount))}',
                big: true,
              ),
            // §审查 BUG-05：已作废的单不显示「未收」——避免对着废单收款的诱导
            if (!isMoneyDoc && (!isCancelled || pendingRefund > 0))
              if (fullyReturned && unsettled <= 0)
                // #38 甲 + F3（D1 甲）：全退之后没有「还要收 / 要欠」可言；
                // 但**钱没退完时必须说出来** —— 只写「已全部退清」会让用户以为完事了。
                pendingRefund > 0
                    ? _kv(
                        theme,
                        SettlementService.isInbound(doc.docType) == false
                            ? '还欠我们退款'
                            : '还欠客户退款',
                        '¥${Money.formatGrouped(pendingRefund)}',
                      )
                    : _kv(theme, '', '已全部退清')
              // 2026-11-22 用户：**退货后已经结清的单，不要再显示「多收」** ——
              // 用户看到「多收 ¥5.00」第一反应是"我是不是多收了钱"，
              // 而真相是"退过 5 元、这 5 元本来就该退给他/冲抵"。
              // 「实际应收 ¥5.00」那行已经把账说平了，多收是它的**算术后果**，
              // 不是一条独立事实 ⇒ 已结清时整行不显示。
              // （未结清且多收的那种仍要显示：那是「还欠客户钱」，是要去处理的事。）
              else if (unsettled != 0 &&
                  !(unsettled < 0 && doc.status == DocStatus.settled))
                // 3a（2026-10-24，业务审查 §3.4 / 用户裁定）：负未收是**真实信号**
                // —— 退得比收得多 ⇒ 我们欠客户钱。显示「多收 ¥X」（正数），
                // 而不是把数字夹成 0 或显示「未收 ¥-30」（后者会被读成错账）。
                _kv(
                  theme,
                  isReturnDoc
                      ? '未退款'
                      : unsettled < 0
                      ? '多${_moneyVerb(doc)}'
                      : '未${_moneyVerb(doc)}',
                  '¥${Money.formatGrouped(unsettled < 0 ? -unsettled : unsettledShown)}',
                ),
            // §审查 BUG-04：状态展示用真实未收判定（已确认且结清 ⇒ 显示已结清）
            _kv(
              theme,
              '状态',
              // F3：货全退了就别再说「已结清」（钱可能还没退完）
              fullyReturned && !isCancelled
                  ? '已全退'
                  // F9：还欠着就写「已确认 · 未结清」——
                  // 「已确认」单独出现读起来像"完事了"（复跑实测 XS…-002：
                  // 金额 ¥50 / 已收 ¥30 / 未收 ¥20，状态只写「已确认」）
                  : docStatusWithSettlement(
                      SettlementService.displayStatus(doc, unsettled),
                      unsettled,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// 头部第三行「录入于 …」的文案。
  ///
  /// **同一天 ⇒ 只给时分**（`18:21 录入`）：业务日期那行已经把"哪天"说过了，
  /// 再印一遍日期就是「同一组件两个版本」（用户 2026-11-22 截图指出）。
  /// **跨天（补录）⇒ 给完整日期时分** —— 那时两行说的不是同一天，信息不能省。
  String _recordedAtText(Document doc) {
    final bool sameDay =
        formatDate(doc.occurredAt) == formatDate(doc.createdAt);
    if (!sameDay) return '录入于 ${formatDateTime(doc.createdAt)}';
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(doc.createdAt);
    final String hhmm =
        '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}';
    return '$hhmm 录入';
  }

  /// 「已收 / 未收」用词按方向（销售类 = 收，采购类 = 付）
  String _moneyVerb(Document doc) =>
      SettlementService.isInbound(doc.docType) == false ? '付' : '收';

  /// 退货单的动词（2026-10-07，`docs/reply.md` §2）。
  ///
  /// 销售退货 = 我方**退钱给客户**；采购退货 = 我方**收供应商退回来的钱**。
  /// 方向与 [_moneyVerb] 同源（`isInbound`），只是动词不同 —— 用「收款 / 付款」
  /// 会让用户对着退货单发懵（真机反馈的同一类问题）。
  String _refundVerb(Document doc) =>
      doc.docType == DocType.saleReturn ? '退款给客户' : '收供应商退款';

  Widget _actionRow(ThemeData theme, DocumentSummary summary) {
    final Document doc = summary.document;
    final bool? inbound = SettlementService.isInbound(doc.docType);
    final int unsettled = widget.settlements.cashToSettleOf(summary.document);
    final bool isDelivery = doc.docType == DocType.delivery;

    // #39（2026-10-14）：**全退之后不该再有「退货」入口** —— 否则可以再点一次、
    // 误导用户继续退款。⚠️ 只有**已作废/拒收**那种情况天然没有入口（原单被 cancel），
    // 「退货」不会 cancel 原单 ⇒ 必须显式判。
    // ⚠️ 判据**只此一处定义**（`SettlementService.isFullyReturned`）—— 上面的
    // 「未收」行（#38 甲）用的是同一个函数，两处各写一份必然漂移。
    final bool fullyReturned = _allGoodsReturned;

    final List<Widget> children = <Widget>[];

    // ---- 送货单：**签收**（批次 1b / RULE-003）----
    // 放在收款之前：货送到了才谈得上收钱（状态机：in_transit → delivered → settled）
    if (isDelivery) {
      children.add(_deliverRow(theme, doc));
      children.add(const SizedBox(height: 12));
    }

    // §审查 BUG-05：已作废（如客户拒收）不得保留收款 / 付款入口
    final bool disabled = doc.status == DocStatus.cancelled;
    // §审查 OBS-07：**退货单是冲减方**，不该有「未收 / 未付」概念，
    // 也不给收款 / 付款入口（该退的钱在退货那一刻就记过了 —— 会生成退款单）
    final bool isReturnDoc =
        doc.docType == DocType.saleReturn ||
        doc.docType == DocType.purchaseReturn;
    if (inbound != null && unsettled > 0 && !disabled && !isReturnDoc) {
      children.add(
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            key: const Key('settle-button'),
            onPressed: _settle,
            icon: const Icon(Icons.payments_outlined),
            label: Text(
              '${inbound ? '收款' : '付款'} ¥${Money.formatGrouped(unsettled)}',
            ),
          ),
        ),
      );
    } else if (isReturnDoc && !disabled) {
      // 2026-10-07（`docs/reply.md` §2）：退货**该退的钱**必须能付出去 ——
      // 从前这里只有一句「不用收付款」，于是「开退货时没填立即退款」的单
      // 永远没有退款入口，客户的钱挂在账上无从结清。
      // 处置：同一套核销流程（选账户 + 填金额）生成独立的收付款单
      // —— 守住「任何资金流动都挂在一张收付款单下」（纪律 11）。
      if (unsettled > 0) {
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              key: const Key('refund-button'),
              onPressed: _settle,
              icon: const Icon(Icons.payments_outlined),
              label: Text(
                '${_refundVerb(doc)} ¥${Money.formatGrouped(unsettled)}',
              ),
            ),
          ),
        );
        children.add(const SizedBox(height: 8));
      }
      children.add(
        Text(
          unsettled > 0
              ? '这张退货单还有 ¥${Money.formatGrouped(unsettled)} 没退 —— '
                    '点上面的按钮，钱从哪个账户出去就在这里选。'
              : doc.paidAmount >= doc.totalAmount
              ? '这张退货单的钱已经退清了。'
              : '退货已冲减往来，本单当前没有可退的现金。',
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
      );
    } else if (!disabled) {
      children.add(
        Text(
          inbound == null ? '这类单据不需要收付款。' : '这张单已经结清了。',
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
      );
    }
    // ⚠️ 作废单**不再补一句「不用收付款」**（§审查 2026-10-05）：
    // 送货单的作废原因由 `_deliverRow` 说（「已作废（客户拒收，货已退回）」），
    // 非送货的作废单才需要在这里说一句。旧代码是「三行并列」——
    // 已作废 + 不用收付款 + 已签收，同一屏上自相矛盾（真机截图）。
    if (disabled && !isDelivery) {
      children.add(
        Text(
          '这张单已作废，不用收付款。',
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
      );
    }

    // ---- 送货单：**拒收的出口**（§BI R2 —— 手册承诺兑现，不再是开发中占位）----
    // 拒收 = 全量 `sale_return` ref delivery（预填全部可退量），原送货单
    // 同事务置 cancelled（裁定 2）。已签收的送货单走普通退货。
    if (isDelivery &&
        widget.returnService != null &&
        doc.status != DocStatus.cancelled) {
      children.add(const SizedBox(height: 8));
      if (doc.status == DocStatus.inTransit) {
        children.add(
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('reject-button'),
              onPressed: () => _startReturn(doc, fullReturn: true),
              icon: const Icon(Icons.assignment_return_outlined),
              label: const Text('客户拒收（整单退回）'),
            ),
          ),
        );
      } else {
        children.add(
          const Text(
            '这张送货单已签收 —— 要退货请走下面的「退货」。',
            style: TextStyle(height: 1.6, color: AppColors.warningOrange),
          ),
        );
      }
    }

    // ---- 退货入口（§BI R2）：原单类型可退 且 服务已接 ----
    // §审查 OBS-07：退货单**不能再退**（只列可退的原单类型）
    final bool returnable =
        widget.returnService != null &&
        !isReturnDoc &&
        (doc.docType == DocType.sale ||
            doc.docType == DocType.purchase ||
            (isDelivery && doc.status != DocStatus.inTransit)) &&
        doc.status != DocStatus.cancelled;
    if (returnable && !fullyReturned) {
      children.add(const SizedBox(height: 8));
      children.add(
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const Key('return-button'),
            onPressed: () => _startReturn(doc, fullReturn: false),
            icon: const Icon(Icons.undo_outlined),
            label: const Text('退货'),
          ),
        ),
      );
    } else if (returnable) {
      // #39：**说清「按钮为什么不见了」** —— 凭空消失比点不动更让人困惑
      children.add(const SizedBox(height: 8));
      children.add(
        Text(
          '这张单已经全部退过了，不能再退。',
          style: TextStyle(height: 1.6, color: theme.hintColor),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }

  /// 打开退货页；回来后刷新详情（状态可能变过 —— 拒收会 cancel 原送货单），
  /// 并给一句**明确的欠款结论**（用户裁定 2026-10-30 ⑤）。
  Future<void> _startReturn(Document doc, {required bool fullReturn}) async {
    final ReturnService? service = widget.returnService;
    if (service == null) return;
    final ReturnSaved? saved = await Navigator.of(context).push<ReturnSaved>(
      MaterialPageRoute<ReturnSaved>(
        builder: (BuildContext context) => ReturnPage(
          original: doc,
          service: service,
          fullReturn: fullReturn,
          onStorageFailure: widget.onStorageFailure,
        ),
      ),
    );
    if (!mounted) return;
    setState(_load);
    widget.onChanged?.call();
    if (saved == null) return;

    // ⚠️ 金额与**方向**都由服务层算（`outstandingAfterReturn`），这里只选词。
    // 负号在界面上读作「多收」还是「欠」，正是那种「看着合理、实际误导」的数字，
    // 所以方向不在 UI 判断。
    final OutstandingAfterReturn result = widget.settlements
        .outstandingAfterReturn(doc.id);
    showSnack(
      context,
      SnackBar(
        content: Text(
          '已退货 ¥${Money.formatGrouped(saved.totalCents)}'
          '（${saved.docNo}）。${_outstandingSentence(result)}',
        ),
        // 6 秒：这句话里有两个金额 + 一个方向，读一遍要几秒
        duration: const Duration(seconds: 6),
      ),
    );
  }

  /// 把债务结论翻成人话。**三种情形都要说清方向**，不能只给一个带符号的数字。
  ///
  /// | 情形 | 文案 |
  /// |---|---|
  /// | 对方还欠我 | 「这张单现在客户还欠你 ¥70。」 |
  /// | 两清 | 「这张单已经两清（谁都不欠谁）。」 |
  /// | 我欠对方 | 「退得比收得多 —— 现在你欠客户 ¥20。」 |
  String _outstandingSentence(OutstandingAfterReturn result) {
    final bool toCustomer =
        result.docType == DocType.sale || result.docType == DocType.delivery;
    final String who = toCustomer ? '客户' : '供应商';

    if (result.settled) return '这张单已经两清（谁都不欠谁）。';
    if (result.theyOweCents > 0) {
      return '这张单现在$who还欠你 ¥${Money.formatGrouped(result.theyOweCents)}。';
    }
    // 剩下就是「我欠对方」：多收/少付造成的那一侧
    final String why = toCustomer ? '退得比收得多' : '付得比应付多';
    return '$why —— 现在你欠$who ¥${Money.formatGrouped(result.weOweCents)}。';
  }

  /// 送货单的「签收」行（`in_transit` 才有按钮）。
  Widget _deliverRow(ThemeData theme, Document doc) {
    // §审查 BUG-05：客户拒收 ⇒ 已作废，不能说「已签收」
    if (doc.status == DocStatus.cancelled) {
      return Text(
        '这张送货单已作废（客户拒收，货已退回）。',
        style: TextStyle(height: 1.6, color: theme.colorScheme.error),
      );
    }
    if (doc.status != DocStatus.inTransit) {
      return Text(
        '这张送货单已签收。',
        style: TextStyle(height: 1.6, color: theme.textTheme.bodySmall?.color),
      );
    }
    if (widget.deliveries == null) {
      return Text(
        '签收入口暂时用不了（数据还没就绪）。',
        style: TextStyle(height: 1.6, color: theme.textTheme.bodySmall?.color),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        key: const Key('mark-delivered-button'),
        onPressed: _markDelivered,
        icon: const Icon(Icons.local_shipping_outlined),
        label: const Text('签收'),
      ),
    );
  }

  /// 签收（RULE-003）。**重复点是 no-op**（core 返回 `alreadyDone`，
  /// 文案已说清「这次什么都没变」）—— 中老年用户多点一次不该看到报错。
  Future<void> _markDelivered() async {
    final DeliveryService? deliveries = widget.deliveries;
    if (deliveries == null) return;
    try {
      final DeliverySigned signed = deliveries.markDelivered(widget.documentId);
      if (!mounted) return;
      setState(_load);
      widget.onChanged?.call();
      showSnack(
        context,
        SnackBar(
          content: Text(signed.message),
          duration: const Duration(seconds: 3),
        ),
      );
    } on RuleRejected catch (error) {
      // #23（裁定甲）：签收的业务拒绝（如状态已变）—— 文案照实显示；
      // 不调 onStorageFailure（detail 已由引擎进宿主日志）。
      if (!mounted) return;
      showSnack(
        context,
        SnackBar(
          content: Text(error.reason),
          duration: const Duration(seconds: 6),
        ),
      );
    } catch (error, stack) {
      // #43：原始异常进日志，界面只给分类文案（M15 两通道）
      widget.onStorageFailure?.call(error, stack);
      if (!mounted) return;
      showSnack(
        context,
        SnackBar(
          content: Text(storageFailureNote(error)),
          duration: const Duration(seconds: 6),
        ),
      );
    }
  }

  /// 明细行下方那行小字（F5）：`¥3.50 × 24  ·  录入原文：2 箱`。
  ///
  /// `null` = 什么都不用说（盘点单且没有录入原文）。
  String? _linePriceNote(int index, bool showUnitPrice) {
    final DocumentLine line = _lines[index];
    final List<String> parts = <String>[];
    if (showUnitPrice) {
      parts.add('¥${Money.format(line.unitPrice)} × ${line.quantity}');
    }
    // 2026-11-28：录入原文已经**升到主行**显示（`× 60 箱` + `（共 1440 件）`），
    // 这里不再重复一遍，否则同一行同一件事说两遍。
    return parts.isEmpty ? null : parts.join('  ·  ');
  }

  /// 明细表（2026-12-04，提案 66 阶段 3）：宽屏走表格、窄屏保持原卡片行。
  ///
  /// 列：`商品 · 单位 · 数量 · 单价 · 金额 · 备注`。
  /// - 备注列**只在真有备注时出现**（盘点原因），否则整列是 `—`，纯占地方；
  /// - 盘点单不显示单价（`unit_price` 恒 0，显示只会添乱，与窄屏同一判断）。
  Widget _linesTable(ThemeData theme, {required bool showUnitPrice}) {
    final bool anyRemark = _lines.any(
      (DocumentLine l) => (l.remark ?? '').trim().isNotEmpty,
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool useTable =
            constraints.maxWidth >= scaledOf(context, kDetailTableMinWidth);
        if (useTable) return _linesWideTable(theme, showUnitPrice, anyRemark);
        return _linesCards(theme, showUnitPrice: showUnitPrice);
      },
    );
  }

  Widget _linesWideTable(ThemeData theme, bool showUnitPrice, bool anyRemark) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          children: <Widget>[
            WideTableHeader(
              keySuffix: 'doc-lines',
              cells: <WideCell>[
                WideCell(const Text('商品'), const WideCol(6)),
                WideCell(const Text('单位'), const WideCol(2)),
                WideCell(
                  const Text('数量'),
                  const WideCol(3, align: TextAlign.right),
                ),
                if (showUnitPrice)
                  WideCell(
                    const Text('单价'),
                    const WideCol(3, align: TextAlign.right),
                  ),
                WideCell(
                  const Text('金额'),
                  const WideCol(3, align: TextAlign.right),
                ),
                if (anyRemark) WideCell(const Text('备注'), const WideCol(4)),
              ],
            ),
            const SizedBox(height: 2),
            for (int i = 0; i < _lines.length; i++) ...<Widget>[
              if (i > 0) const Divider(height: 1),
              _lineWideRow(theme, i, showUnitPrice, anyRemark),
              // 盘点单的「盘前 / 差异」不占列，紧贴该行下面一行小字
              if (_stockFlow.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 12, bottom: 6),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _stocktakeDiffLine(theme, i),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _lineWideRow(
    ThemeData theme,
    int index,
    bool showUnitPrice,
    bool anyRemark,
  ) {
    final DocumentLine line = _lines[index];
    final ({String main, String? base}) parts = _quantityParts(line);
    final TextStyle base = TextStyle(
      height: 1.6,
      fontSize: theme.textTheme.bodyMedium?.fontSize,
    );
    final TextStyle dim = TextStyle(
      height: 1.6,
      fontSize: theme.textTheme.bodySmall?.fontSize,
      color: theme.textTheme.bodySmall?.color,
    );
    // 数量与单位分列：`main` 形如 `× 60 箱` ⇒ 单位格取「箱」，数量格取 60。
    // 没切单位时 `main` = `× 36 瓶`，同样拆出「瓶」。
    final String unitText = line.entryUnit ?? _productUnit(line) ?? '';
    final int qtyValue = line.entryQuantity ?? line.quantity;

    return WideTableRow(
      key: Key('doc-line-row-$index'),
      cells: <WideCell>[
        WideCell(
          Text(
            _productLabel(line),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: base,
          ),
          const WideCol(6),
        ),
        WideCell(
          Text(
            unitText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: dim,
          ),
          const WideCol(2),
        ),
        WideCell(
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '$qtyValue',
                maxLines: 1,
                style: base.copyWith(
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
              if (parts.base != null)
                Text(
                  parts.base!,
                  maxLines: 1,
                  style: TextStyle(
                    height: 1.5,
                    fontSize: 11,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                ),
            ],
          ),
          const WideCol(3, align: TextAlign.right),
        ),
        if (showUnitPrice)
          WideCell(
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                '¥${Money.format(line.unitPrice)}',
                maxLines: 1,
                style: dim,
              ),
            ),
            const WideCol(3, align: TextAlign.right),
          ),
        WideCell(
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              '¥${Money.formatGrouped(line.amount)}',
              maxLines: 1,
              style: base.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          const WideCol(3, align: TextAlign.right),
        ),
        if (anyRemark)
          WideCell(
            Text(
              (line.remark ?? '').trim().isEmpty ? '—' : line.remark!.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: dim,
            ),
            const WideCol(4),
          ),
      ],
    );
  }

  Widget _linesCards(ThemeData theme, {required bool showUnitPrice}) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: <Widget>[
          for (int i = 0; i < _lines.length; i++) ...<Widget>[
            if (i > 0) const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _productLabel(_lines[i]),
                          style: const TextStyle(height: 1.6),
                        ),
                      ),
                      // 2026-11-28（真机）：按箱盘 60 箱的单子，这里原来只印
                      // `× 1440`（最小单位），用户第一反应是"我明明填的 60 箱"。
                      // 现在**优先显示他录入时的单位**，基础数量降级成下面一行小字。
                      _quantityCell(theme, _lines[i]),
                      // 2026-11-28（用户真机）：`× 60 箱` 与 `¥0.00` 之间太挤；
                      // 数量格现在是两行，视觉重量更大，间距跟着加到 20。
                      const SizedBox(width: 20),
                      Text(
                        '¥${Money.formatGrouped(_lines[i].amount)}',
                        style: const TextStyle(
                          height: 1.6,
                          fontWeight: FontWeight.w600,
                          fontFeatures: <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                    ],
                  ),
                  // F5（2026-10-26 复跑）：只写「× 24」和金额，看不出**单价**，
                  // 也看不出用户当初是按什么单位录的（2 箱 vs 24 瓶）。两样都在库里
                  //（`unit_price` / `entry_quantity` / `entry_unit`），一行小字说清，
                  // 回看这张单时不必再翻开单页。
                  if (_linePriceNote(i, showUnitPrice) != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        _linePriceNote(i, showUnitPrice)!,
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ),
                  // 2026-12-02（用户裁定 ③）：**每一行的增减原因**要看得见。
                  // 盘点时填「破损 / 自用 / 被偷」，回看这张单必须能对上"为什么少了 12 件"。
                  // 空 = 没填 ⇒ 整行不出现（不占位、不说"无"）。
                  if ((_lines[i].remark ?? '').trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '原因：${_lines[i].remark!.trim()}',
                        key: Key('doc-line-remark-$i'),
                        style: TextStyle(
                          height: 1.6,
                          fontSize: 12,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ),
                  // §审查 OBS-09②：盘点单要看得见「盘之前是多少、差多少」——
                  // 只有实盘数的话，用户没法判断这次盘点动了什么
                  if (_stockFlow.isNotEmpty) _stocktakeDiffLine(theme, i),
                  // v3：有让价的行显示一行小字 —— 原始报价与让价额都可追溯
                  //（amount 是真相；原始报价 = (amount + discount) / entry_quantity）
                  if (_lines[i].discountAmount > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '让价 -¥${Money.format(_lines[i].discountAmount)}'
                        '（折前 ¥${Money.format(_lines[i].amount + _lines[i].discountAmount)}）',
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 盘点单某一行的「账面 / 差额」小字（§审查 OBS-09②）。
  ///
  /// 账面 = 实盘 − 差额。差额来自该单的 `stock_ledger` 流水（引擎在事务内写的
  /// ±数量），**不是**从行上读的 —— 行的 `quantity` 是盘点后的**实际数量**。
  Widget _stocktakeDiffLine(ThemeData theme, int index) {
    final DocumentLine line = _lines[index];
    final int diff = _stockFlow[line.productId] ?? 0;
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        stocktakeDiffText(
          book: line.quantity - diff,
          actual: line.quantity,
          diff: diff,
          baseUnit: _productUnit(line),
          entryUnit: line.entryUnit,
          entryQuantity: line.entryQuantity,
        ),
        style: TextStyle(height: 1.6, color: theme.textTheme.bodySmall?.color),
      ),
    );
  }

  /// 商品的基础单位（查不到商品 ⇒ `null`，调用方按"不带单位"处理）
  String? _productUnit(DocumentLine line) =>
      widget.products?.byId(line.productId)?.unit;

  /// 主行右侧的**数量格**（2026-11-28 真机）。
  ///
  /// 两行：第一行是**用户录入时的单位**（`× 60 箱`），第二行是基础单位换算
  ///（`共 1440 件`）。为什么这样排：数据层 `quantity` 永远是最小单位
  ///（1440），而用户脑子里是「60 箱」—— 把 1440 放在最显眼的位置，
  /// 等于每次回看都要自己除一遍。
  Widget _quantityCell(ThemeData theme, DocumentLine line) {
    final ({String main, String? base}) parts = _quantityParts(line);
    final String? base = parts.base;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Text(
          parts.main,
          style: const TextStyle(height: 1.6, fontWeight: FontWeight.w600),
        ),
        if (base != null)
          Text(
            base,
            style: TextStyle(
              height: 1.5,
              fontSize: 12,
              color: theme.textTheme.bodySmall?.color,
            ),
          ),
      ],
    );
  }

  /// 数量格的文字：有包装录入且**与基础单位不同** ⇒ 主行用录入单位。
  ({String main, String? base}) _quantityParts(DocumentLine line) {
    final String? unit = _productUnit(line);
    final String? entryUnit = line.entryUnit;
    final int? entryQty = line.entryQuantity;
    final bool entryIsPackage =
        entryUnit != null &&
        entryQty != null &&
        (unit == null || entryUnit != unit);
    if (entryIsPackage) {
      return (
        main: '× $entryQty $entryUnit',
        base: unit == null ? null : '共 ${line.quantity} $unit',
      );
    }
    return (
      main: unit == null ? '× ${line.quantity}' : '× ${line.quantity} $unit',
      base: null,
    );
  }

  String _productLabel(DocumentLine line) {
    final Product? product = widget.products?.byId(line.productId);
    return product?.name ?? '商品 ${line.productId.substring(0, 8)}';
  }

  /// 「退货记录」区块（§审查 2026-10-05）。
  ///
  /// 为什么要有它：这张单退过货之后，「未收」会比「金额」小 —— 用户会问
  /// 「单子要 60，怎么后来给 40 就结清了」。把每一次退货摆出来就自洽了。
  /// 整单拒收的退货单**不在列表里单独出现**（见 `DocumentDao._summaries`），
  /// 但在这里一定看得到 —— 它是原单的一部分历史，不是另一个入口。
  ///
  /// ⚠️ 2026-10-18（#26 批 3）：列表改成「一笔生意一行」后，这一块成了
  /// 退货单的**唯一入口** ⇒ ① 位置从页面底部上移到金额卡下方；
  /// ② 标题带次数与金额（**醒目**，不是灰字）；③ 每行可点进退货单详情。
  Widget _returnsSection(ThemeData theme) {
    final int total = _returns.fold<int>(
      0,
      (int sum, DocumentSummary e) => sum + e.document.totalAmount,
    );
    return Column(
      key: const Key('detail-returns'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              Icons.assignment_return_outlined,
              size: 20,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 6),
            Text(
              '退货记录 · ${_returns.length} 次 · ¥${Money.formatGrouped(total)}',
              style: TextStyle(
                fontSize: theme.textTheme.titleSmall?.fontSize,
                fontWeight: FontWeight.w600,
                color: theme.colorScheme.primary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          '点下面任意一行可以看那张退货单；收款 / 付款按扣掉退货后的金额算。',
          style: TextStyle(
            height: 1.8,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
        const SizedBox(height: 6),
        Card(
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: <Widget>[
              for (int i = 0; i < _returns.length; i++) ...<Widget>[
                if (i > 0) const Divider(height: 1),
                InkWell(
                  key: Key('return-row-${_returns[i].document.id}'),
                  onTap: () => _openDoc(_returns[i].document.id),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                _returns[i].document.docNo,
                                style: const TextStyle(height: 1.6),
                              ),
                              Text(
                                '${_returns[i].document.docType.label} · '
                                '${formatDate(_returns[i].document.occurredAt)}',
                                style: TextStyle(
                                  height: 1.6,
                                  color: theme.textTheme.bodySmall?.color,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          '−¥${Money.formatGrouped(_returns[i].document.totalAmount)}',
                          style: const TextStyle(
                            height: 1.6,
                            fontWeight: FontWeight.w600,
                            fontFeatures: <FontFeature>[
                              FontFeature.tabularFigures(),
                            ],
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right,
                          size: 18,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _linksSection(ThemeData theme, DocumentSummary summary) {
    final bool isMoneyDoc =
        summary.document.docType == DocType.receipt ||
        summary.document.docType == DocType.payment;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _sectionTitle(theme, isMoneyDoc ? '这笔钱核销到了' : '这单被哪些收付款核销过'),
        const SizedBox(height: 6),
        if (_links.isEmpty)
          Text(
            isMoneyDoc ? '还没有核销到具体单据（预收 / 预付）。' : '还没有被核销过。',
            style: TextStyle(
              height: 1.8,
              color: theme.textTheme.bodySmall?.color,
            ),
          )
        else
          Card(
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: <Widget>[
                for (int i = 0; i < _links.length; i++) ...<Widget>[
                  if (i > 0) const Divider(height: 1),
                  // 可点 ⇒ 打开那张收付款单（#26 批 3 收尾）：
                  // 列表把这些单折进主单后，这里是**唯一入口**，
                  // 不可点就等于「还得人工去找那张单」—— 正是用户复跑的意见。
                  // `docId == null`（预收 / 预付）没有单据可开，保持不可点。
                  InkWell(
                    key: _links[i].docId == null
                        ? null
                        : Key('settle-row-${_links[i].docId}'),
                    onTap: _links[i].docId == null
                        ? null
                        : () => _openDoc(_links[i].docId!),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              _links[i].docNo ?? '预收 / 预付（未指定单据）',
                              style: const TextStyle(height: 1.6),
                            ),
                          ),
                          Text(
                            '¥${Money.formatGrouped(_links[i].amount)}',
                            style: const TextStyle(
                              height: 1.6,
                              fontWeight: FontWeight.w600,
                              fontFeatures: <FontFeature>[
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          if (_links[i].docId != null) ...<Widget>[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.chevron_right,
                              size: 18,
                              color: theme.textTheme.bodySmall?.color,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  Widget _sectionTitle(ThemeData theme, String text) =>
      Text(text, style: theme.textTheme.titleMedium);

  Widget _kv(ThemeData theme, String key, String value, {bool big = false}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Row(
          children: <Widget>[
            SizedBox(
              // 批 3 第 13 条：键名列宽随缩放派生
              width: scaledOf(context, dateColumnBase),
              child: Text(
                key,
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
            ),
            Text(
              value,
              style: TextStyle(
                height: 1.6,
                fontSize: big ? 20 : null,
                fontWeight: big ? FontWeight.w700 : null,
              ),
            ),
          ],
        ),
      );
}

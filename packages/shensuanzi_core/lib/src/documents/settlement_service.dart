/// 核销（收款 / 付款）—— 从**被核销单**发起，创建独立收付款单（RULE-004 / RULE-005）。
///
/// ## 为什么在 core 而不是 UI
///
/// 「未收额是多少、这单能不能核销、超了怎么提示、提交后还欠多少」都是**规则**，
/// 不是摆放。放纯 Dart 就能 `dart test` 钉住；UI 只负责把结论摆出来
/// （`Agents.md` 铁律：**判断放纯 Dart，Flutter 只摆放**）。
///
/// ## 与「立即收付款」的区别（`docs/rules.md` §零）
///
/// | | 谁生成收付款单 | `ref_doc_id` |
/// |---|---|---|
/// | 开单时的立即收付款（RULE-001/002） | 主机**自动生成** | 指向来源主单 |
/// | 本服务（事后核销） | 用户**手动发起** | `null`（因此**会**出现在单据列表里） |
///
/// ## 方向判定（`docs/rules.md` RULE-004 / RULE-005）
///
/// `sale` / `sale_return` / `delivery` = **对方欠我** → 收款（`receipt`）；
/// `purchase` / `purchase_return` = **我欠对方** → 付款（`payment`）。
/// 其余类型（盘点 / 收付款单自身 / 调拨）不能核销。
library;

import '../dao/document_dao.dart';
import '../dao/settlement_dao.dart';
import '../dao/account_dao.dart';
import '../db/database.dart';
import '../models/account.dart';
import '../models/document.dart';
import 'outstanding.dart';
import '../models/document_line.dart';
import '../models/settlement.dart';
import '../rules/payment_entry.dart';
import '../rules/rule_engine.dart';
import '../rules/rule_rejection.dart';
import '../util/ids.dart';
import '../util/money.dart';
import 'overpay.dart';

/// 核销失败（文案已说清「怎么办」，UI 直接显示）。
/// **#23（2026-10-17 裁定甲·设计②）**：核销路径的专用拒绝类型 —— 现改为
/// 继承 [RuleRejected]（统一类型，避免分叉漂移）。5 个抛点的 `message`
/// 本就是用户能照着改的中文，语义与 `RuleRejected.reason` 完全一致；
/// 界面既有 `on SettlementInvalid` 分支不受影响（子类仍被它捕获）。
class SettlementInvalid extends RuleRejected {
  const SettlementInvalid(super.reason);

  /// 旧字段名（既有 UI / 测试消费点用 `error.message`）—— 与 [reason] 同源。
  String get message => reason;
}

/// 核销成功的结果
class SettlementSaved {
  const SettlementSaved({
    required this.docId,
    required this.docNo,
    required this.amountCents,
    required this.inbound,
    required this.targetUnsettledAfterCents,
    this.changeCents = 0,
  });

  /// 新建的收付款单 id（详情页可据此跳转）
  final String docId;

  /// 新建的收付款单号（主机已分配正式号）
  final String docNo;

  /// **实际入账**金额（分）—— 用户填的超过未收额时**已封顶**（§AX·一）
  final int amountCents;

  /// `true` = 收款（`receipt`）；`false` = 付款（`payment`）
  final bool inbound;

  /// 核销后**被核销单**还差多少（0 = 已结清）
  final int targetUnsettledAfterCents;

  /// **找零**（分）—— 用户填的超出未收额的部分。`0` = 没有找零。
  ///
  /// UI 用它在 SnackBar 里说清「已收 ¥93（找零 ¥7）」——
  /// 裁定的**第二处告知**（第一处是提交前的内联提示与按钮文字，§AX·一）。
  final int changeCents;
}

/// 「退货之后，这张原单现在是谁欠谁、欠多少」—— 给界面拼一句话用。
///
/// ## 为什么要一个专门的类型，而不是让 UI 自己算
///
/// 用户裁定（2026-10-30）：*「金额和债务方向由服务层计算，不让 UI 自己拼公式。」*
///
/// 因为 UI 拼公式一定会漏一种情况：`totalAmount - paid - returned` 的结果**可以是负数**
/// （退得比收得多 ⇒ 反过来是我们欠客户）。负号在界面上一会儿读作「多收」、
/// 一会儿读作「欠」，正是那种「看着合理、实际误导」的数字。
/// 所以**方向由这里定死**，界面只负责按 `(cents, inbound)` 选词。
class OutstandingAfterReturn {
  const OutstandingAfterReturn({
    required this.cents,
    required this.inbound,
    required this.docType,
  });

  /// 带符号的未结金额。
  ///
  /// - `> 0`：`inbound == true` ⇒ **对方还欠我**；`inbound == false` ⇒ **我还欠对方**
  /// - `== 0`：两清
  /// - `< 0`：方向反过来（`inbound == true` ⇒ 我欠对方；`false` ⇒ 对方欠我）
  final int cents;

  /// `true` = 这张单我方**应收**（`sale` / `delivery`）；`false` = 我方**应付**（`purchase`）
  final bool inbound;

  final DocType docType;

  bool get settled => cents == 0;

  /// 我欠对方的金额（`cents < 0 && inbound`，或 `cents > 0 && !inbound`）
  int get weOweCents =>
      (inbound && cents < 0) || (!inbound && cents > 0) ? cents.abs() : 0;

  /// 对方欠我的金额
  int get theyOweCents =>
      (inbound && cents > 0) || (!inbound && cents < 0) ? cents.abs() : 0;
}

class SettlementService {
  SettlementService({required Db db, required RuleEngine engine})
    : _db = db,
      _engine = engine;

  final Db _db;
  final RuleEngine _engine;

  // ------------------------------------------------------------ 读（详情页）

  /// 启用中的账户（收付款下拉）
  /// 账户**当前余额**（2026-12-03）：`id -> 分`。
  ///
  /// 只给 UI 做「余额不足提示」用 —— 判定与文案在 `balance_warning.dart`
  /// （纯函数，可单测）。**不参与任何保存逻辑**：透支照样能出单（用户裁定）。
  Map<String, int> accountBalances() {
    final AccountDao dao = AccountDao(_db);
    return <String, int>{
      for (final Account a in dao.findAll(active: true))
        a.id: dao.balanceOf(a.id),
    };
  }

  List<Account> activeAccounts() => AccountDao(_db).findAll(active: true);

  /// 单据一行（含对方名）
  DocumentSummary? summaryOf(String documentId) =>
      DocumentDao(_db).summaryById(documentId);

  /// 明细行
  List<DocumentLine> linesOf(String documentId) =>
      DocumentDao(_db).linesOf(documentId);

  /// 这笔钱核销了哪些单（对收款 / 付款单）
  List<SettlementView> allocationsOf(String receiptDocId) =>
      SettlementDao(_db).settlementsOfReceipt(receiptDocId);

  /// 这单被哪些收付款核销过（对被核销单）
  List<SettlementView> settledBy(String targetDocId) =>
      SettlementDao(_db).settlementsOfTarget(targetDocId);

  /// 未收 / 未付额 = `total_amount − SUM(settlements.amount)`
  /// 该单**真实未收付额** = 单据金额 − 已核销 − **已发生的退货冲减**。
  ///
  /// ⚠️ 第三项是 §审查 BUG-04 的修复：退货走 `party_ledger` 冲减往来，
  /// 原单的 `paid_amount` 只累计 `settlements` —— 不减退货的话，
  /// 「未收」永远比真相多、单据永远结不清，用户会**多收/多付**。
  /// 退货额用派生查询（`DocumentDao.returnedAgainst`），不动 `documents` 表。
  ///
  /// ⚠️ **退货单本身读作「未退款额」**（2026-10-07，`docs/reply.md` §2）：
  /// 退货单是**冲减方**，它身上的 `settlements` 是「已经退给客户的钱」
  /// （由 `payment` 单核销它产生，见 `RuleEngine._settle` 的退货口径注释），
  /// 所以不再叠加「被别人退货冲减」那一项 —— 它自己的 `total_amount`
  /// 就是该退的钱（`returnedAgainst` 也只统计**别的**单据对它的冲减）。
  int unsettledCentsOf(String documentId) {
    final DocumentDao documents = DocumentDao(_db);
    final Document? doc = documents.findById(documentId);
    if (doc == null) return 0;
    final int settled = SettlementDao(_db).settledAmountOf(documentId);
    // 退货单读作「未退款额」（封顶口径，见上文）—— 不交给债权口径函数
    if (isReturnType(doc.docType)) return doc.totalAmount - settled;
    // 3a：其余类型与列表 / 详情 / 文案共用同一个纯函数
    final returns = documents.returnTotalsOf(documentId);
    return outstandingCentsOf(
      docType: doc.docType,
      status: doc.status,
      totalAmount: doc.totalAmount,
      paidAmount: settled,
      returnedAmount: returns.sum,
      refundedAmount: returns.refunded,
    );
  }

  /// 退货凭证既能冲减赊账也能退现金。付款入口只显示当前可实际退回的部分。
  int cashToSettleOf(Document doc) {
    if (doc.status == DocStatus.cancelled && doc.docType == DocType.delivery) {
      final summary = DocumentDao(_db).summaryById(doc.id);
      return -(summary?.pendingCashRefundCents ?? 0);
    }
    final outstanding = unsettledCentsOf(doc.id);
    if (!isReturnType(doc.docType)) return outstanding;
    final origin = doc.refDocId;
    if (origin == null || outstanding <= 0) return 0;
    final paid = SettlementDao(_db).settledAmountOf(origin);
    final refunded = DocumentDao(_db).returnTotalsOf(origin).refunded;
    return (paid - refunded).clamp(0, outstanding);
  }

  /// 退货之后的债务结论（用户裁定 2026-10-30 ⑤）。
  ///
  /// 调用时机：退货单**刚提交完**，原单的 `returnedAmount` 已经含这一笔。
  /// 返回的东西足够界面拼出三种话之一：「对方还欠我 ¥X」/「两清」/「我欠对方 ¥X」。
  OutstandingAfterReturn outstandingAfterReturn(String documentId) {
    final Document? doc = DocumentDao(_db).findById(documentId);
    // 单据读不到时按「我方应收」兜底：这是最常见的方向，且 `cents` 会是 0
    // （`unsettledCentsOf` 对不存在的单据返回 0）⇒ 界面显示「两清」，
    // 不会编出一个凭空的欠款数字。
    final DocType type = doc?.docType ?? DocType.sale;
    return OutstandingAfterReturn(
      cents: unsettledCentsOf(documentId),
      inbound: isInbound(type) ?? true,
      docType: type,
    );
  }

  /// 给界面看的「未收 / 未付 / 未退款」金额：**欠款不会小于 0**（#38 甲，2026-10-14）。
  ///
  /// ⚠️ 与 [unsettledCentsOf] **成对存在**，含义不同、都要留着：
  /// - [unsettledCentsOf] = **算术**，也是 `settle()` 封顶用的口径 ⇒ **不许 clamp**；
  /// - 本函数 = **展示语义** ⇒ clamp 到 0。
  ///
  /// 为什么不直接把算术也 clamp —— 「退货冲减」与「退款单核销」是不是**同一笔钱**
  /// 还没裁（`§AR·二` #38 第二步）；先改算术 = 拿一个未裁的量级去改业务。
  ///
  /// ⚠️ **全退**（[isFullyReturned]）那一路由界面另说「已全部退清」，不走这里；
  /// 本函数兜的是**其余**会算出负数的残角（典型：先全额收款、再退一部分货 ⇒
  /// 我方其实欠对方一笔退款）。那笔退款该不该在这里露出，属第二步口径问题。
  int unsettledForDisplayCentsOf(String documentId) {
    final int value = unsettledCentsOf(documentId);
    return value < 0 ? 0 : value; // 不用 dart:math（省一个导入）
  }

  /// 是不是退货单（方向与语义都和普通单据相反的那一类）。
  ///
  /// `sale_return` 该退钱给客户（`payment` 核销它）；
  /// `purchase_return` 该收供应商退回的钱（`receipt` 核销它）——
  /// 与 [isInbound] 的判定同源（销售系 = `receipt` 方向）。
  static bool isReturnType(DocType type) =>
      type == DocType.saleReturn || type == DocType.purchaseReturn;

  /// 该单**发生过哪些退货**（§审查 2026-10-05）—— 详情页「退货记录」区块。
  ///
  /// 转 `DocumentDao`：详情页只拿得到服务（拿不到 DAO），这里是它唯一的查询面
  /// —— 与 [summaryOf] / [linesOf] / [settledBy] 同款。
  List<DocumentSummary> returnsAgainst(String documentId) =>
      DocumentDao(_db).returnsAgainst(documentId);

  /// 该单产生的**库存流水差额**（商品 → 带符号数量）—— 盘点单详情页算
  /// 「账面 / 差额」用（§审查 OBS-09②）。同样是详情页的查询面转发。
  Map<String, int> stockFlowOf(String documentId) =>
      DocumentDao(_db).stockFlowByProductOf(documentId);

  /// 展示态（**只用于界面**，不改库）：已确认且真实未收付 ≤ 0 ⇒ 显示「已结清」。
  ///
  /// 状态列是引擎写的缓存（依据 `paid_amount`），退货冲减后它不会自己变 ——
  /// §审查 BUG-04 要求界面用「真实未收」判断，且**只在 `confirmed` 上做这一层
  /// 覆盖**：`cancelled` / `in_transit` / `delivered` 各有自己的语义，不许被改写。
  static DocStatus displayStatus(Document doc, int trueUnsettledCents) =>
      doc.status == DocStatus.confirmed && trueUnsettledCents <= 0
      ? DocStatus.settled
      : doc.status;

  /// 这单是不是**已全部退清**（被退货冲减的金额 ≥ 单据金额）。
  ///
  /// **定义只有这一处**，两处用它 —— 同一件事各写一份必然漂移
  /// （`Agents.md` 纪律 18「同构代码是高发区」）：
  /// - **#39**：全退之后**隐去「退货」入口**（否则可反复点、继续退款）；
  /// - **#38**：全退之后**不再显示「未收 / 欠多少」的数字**，改说「已全部退清」。
  ///
  /// 这张单的退货单**已经退回去多少钱**（退货单的 `paid_amount` 合计）。
  ///
  /// ## 为什么要它（F3，2026-10-25 裁定 **D1 甲**）
  ///
  /// 「货全退了」不等于「钱退完了」：退货单可以先建、退款后补。
  /// 复跑实测 `XS…-001` 全退 ¥14.00，但只有 ¥3.50 退了款，
  /// 卡片却只写「已全部退清 / 已结清」—— **一个字都没提还欠客户 ¥10.50**。
  ///
  /// 用户裁定原话：「商品全退了，但钱没退，状态写『已结清』是自欺欺人。
  /// 必须显示『还欠客户退款 ¥X』。」
  ///
  /// ⚠️ 方向：**销售退货** = 我方退钱给客户（客户应收）；**采购退货** = 供应商退钱给我们。
  /// 本方法只给"已退回去多少"，方向由调用方按 `isInbound` 决定措辞。
  int refundedAgainstCentsOf(String documentId) =>
      DocumentDao(_db).returnTotalsOf(documentId).refunded;

  bool allGoodsReturned(Document original) => DocumentDao(_db).allGoodsReturned(
    original.id,
    original.docType == DocType.purchase
        ? DocType.purchaseReturn
        : DocType.saleReturn,
  );

  /// [returnedCents] 由 `DocumentDao.returnedAgainst` 按退货单冲减算好
  /// （`DocumentSummary.returnedCents`）。⚠️ `> 0` 不能省：金额为 0 的单据
  /// 会让后面的 `>=` **空真**，把一张空单说成「已全退」。
  static bool isFullyReturned(Document doc, int returnedCents) =>
      returnedCents > 0 && returnedCents >= doc.totalAmount;

  /// 这单**结清时钱往哪个方向走**：`true` = 我方收钱（`receipt`）、
  /// `false` = 我方付钱（`payment`）；`null` = **不能核销**。
  ///
  /// | 单据 | 方向 | 为什么 |
  /// |---|---|---|
  /// | `sale` / `delivery` | 收（`true`） | 客户欠我 |
  /// | `purchase` | 付（`false`） | 我欠供应商 |
  /// | **`saleReturn`** | **付（`false`）** | **我方退钱给客户**（2026-10-07 修正，`docs/reply.md` §2） |
  /// | **`purchaseReturn`** | **收（`true`）** | **供应商退钱给我** |
  ///
  /// ⚠️ **退货两行原先写反了**（`saleReturn` 记成收）。退货单本身由 RULE-007
  /// 冲减往来，它「结清」= **把钱真的付出去/收回来**，所以方向与它冲减的原单
  /// **相反**。写反的后果不是显示问题：退款入口会生成 `receipt`，
  /// 把「付出去的钱」记成「收进来的钱」（门禁实测抓到，见 §CL·三点五）。
  ///
  /// ⚠️ 另注意：字段名 `inbound` 在**退货单**上读作「这单结清时钱进不进来」，
  /// 而 `RuleEngine._return` 里的 `moneyOut: inbound`（`inbound` = 是不是
  /// `saleReturn`）说的是**退货开单那一刻的立即退款**方向 —— 两者各自正确、
  /// 不要互相套用（一个是「核销这单」，一个是「开这单时顺手退款」）。
  static bool? isInbound(DocType type) => switch (type) {
    DocType.sale || DocType.delivery || DocType.purchaseReturn => true,
    DocType.purchase || DocType.saleReturn => false,
    _ => null,
  };

  // ------------------------------------------------------------ 文案（纯函数，可测）

  /// 金额输入的**内联提示**（UI 每帧调用；`null` = 没问题）。
  ///
  /// 内联而不是弹窗（reply.md 六个待审查项 · 2 / `ui_principles.md` §1.3）：
  /// 「可以不拦人的提醒一律内联，弹窗只留给重大 / 危险 / 不可逆操作」。
  ///
  /// **硬错误**（必须拦住）：填了但不是数字 / ≤ 0。
  ///
  /// ⚠️ **超收不在此列**（§AX·一，2026-10-02 裁定）—— 填的超过未收额
  /// 是**找零**，不是错误。它走 [changeNotice] / [actionLabel] 的**告知**路径。
  static String? amountError({
    required String rawAmount,
    required int unsettledCents,
  }) {
    final String text = rawAmount.trim();
    if (text.isEmpty) return null; // 还没填 —— 不打扰
    final int? cents = Money.tryParseYuan(text);
    if (cents == null) {
      return '只能填数字，比如 ${Money.format(unsettledCents)}';
    }
    if (cents <= 0) return '金额要大于 0';
    return null;
  }

  /// **超收告知**（橙色，**不是错误**）：`实收 ¥100，其中 ¥93 入账、找零 ¥7`。
  /// 未超收 ⇒ `null`（不打扰）。文案在 [Overpay]，与开单页**同源**。
  static String? changeNotice({
    required String rawAmount,
    required int unsettledCents,
    required bool inbound,
  }) {
    final int? cents = Money.tryParseYuan(rawAmount.trim());
    if (cents == null) return null;
    return Overpay(
      givenCents: cents,
      dueCents: unsettledCents,
    ).notice(paidVerb: inbound ? '收' : '付');
  }

  /// **提交按钮文字**：超收 ⇒ `记 ¥93 并找零 ¥7`；否则 `null`（调用方用默认文字）。
  static String? actionLabel({
    required String rawAmount,
    required int unsettledCents,
  }) {
    final int? cents = Money.tryParseYuan(rawAmount.trim());
    if (cents == null) return null;
    return Overpay(givenCents: cents, dueCents: unsettledCents).actionLabel;
  }

  /// 提交前的结论句：「…… 后这张单就结清了」/「…… 后还欠 ¥Y」。
  ///
  /// ⚠️ 按**入账金额**（封顶后）算 —— 超收时 `amountCents` 大于未收额，
  /// 直接拿它减会得到负数（§AX·一）。
  static String resultLine({
    required int amountCents,
    required int unsettledCents,
    required bool inbound,
  }) {
    final String verb = inbound ? '收' : '付';
    final int recorded = Overpay(
      givenCents: amountCents,
      dueCents: unsettledCents,
    ).recordedCents;
    final int after = unsettledCents - recorded;
    return after <= 0
        ? '$verb ¥${Money.format(recorded)} 后这张单就结清了'
        : '$verb ¥${Money.format(recorded)} 后还欠 ¥${Money.format(after)}';
  }

  // ------------------------------------------------------------ 写（核销）

  /// 执行核销（**创建独立的收付款单 + 核销关系**，RULE-004 / RULE-005）。
  ///
  /// 校验不过抛 [SettlementInvalid]（文案已说清怎么办）。
  /// ⚠️ 服务层**自己校验一遍**，不假设调用方校验过（与 `ProductService` 同款）；
  /// 界面上的内联提示只是**提前告知**，不是唯一防线。
  SettlementSaved settle({
    required String targetDocId,
    required String accountId,
    required int amountCents,
    int? now,
  }) {
    final Document? target = DocumentDao(_db).findById(targetDocId);
    if (target == null) {
      throw const SettlementInvalid('找不到这张单，可能已经被删掉了。');
    }
    final bool? inbound = isInbound(target.docType);
    if (inbound == null) {
      throw SettlementInvalid('「${target.docType.label}」这类单据不能核销。');
    }

    // ⚠️ **必须与 `unsettledCentsOf` 同一口径**（金额 − 已核销 − 退货冲减）：
    // 界面上的「收款 ¥45」按钮与这里封顶用的数必须是同一个，否则会出现
    // 「按钮说 45、输入 60 也照收」的分叉（§审查 BUG-04 的收尾）。
    final int unsettled = unsettledCentsOf(targetDocId);
    if (amountCents <= 0) {
      throw const SettlementInvalid('金额要大于 0。');
    }
    // §AX·一（3甲）：超收**不再抛** —— 按未收额**封顶**，多出的是**找零**
    // （现金箱内部的物理流动，不落库）。老板不必心算改回应收额。
    //
    // 但「这张单已经结清了」仍要拦：那时封顶后是 0，落一张 0 元的收付款单
    // 没有意义（规则层也会拒），而且它**不是**超收语义。
    if (unsettled <= 0) {
      throw const SettlementInvalid('这张单已经结清了，不用再收付。');
    }
    final Overpay over = Overpay(givenCents: amountCents, dueCents: unsettled);
    final int recorded = over.recordedCents;

    final int stamp = now ?? DateTime.now().millisecondsSinceEpoch;
    final Document receipt = Document(
      id: newId(),
      // 占位号：`dispatch` 会换成正式单号（SK… / FK…）
      docNo: '${Document.pendingDocNoPrefix}${newId().substring(0, 8)}',
      docType: inbound ? DocType.receipt : DocType.payment,
      // 收付款单创建即终态（RULE-004 输出 1）
      status: DocStatus.settled,
      partyId: target.partyId,
      accountId: accountId,
      totalAmount: recorded,
      occurredAt: stamp,
      createdAt: stamp,
      updatedAt: stamp,
    );

    final RuleOutcome outcome = _engine.dispatch(
      document: receipt,
      allocations: <Allocation>[
        Allocation(targetDocId: targetDocId, amount: recorded),
      ],
      now: stamp,
    );
    final Document? applied = outcome.document;
    if (outcome.status != RuleStatus.applied || applied == null) {
      throw SettlementInvalid(outcome.reason ?? '没能记账（${outcome.status.name}）');
    }

    // ⚠️ 按 id **重读**（outcome 里的对象是刷新前的，见 SaleService 同款注）
    final Document? stored = DocumentDao(_db).findById(applied.id);

    return SettlementSaved(
      docId: stored?.id ?? applied.id,
      docNo: stored?.docNo ?? applied.docNo,
      amountCents: recorded,
      inbound: inbound,
      // 与守卫同一个函数 —— 「收完后还欠多少」不可能与「收之前欠多少」分叉
      targetUnsettledAfterCents: unsettledCentsOf(targetDocId),
      changeCents: over.changeCents,
    );
  }
}

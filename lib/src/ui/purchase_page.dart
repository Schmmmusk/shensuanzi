/// 采购入库开单页（沉浸模式 —— 无面包屑，左侧导航仍在）。
///
/// ## 分工
///
/// - **校验与落库全在 core**（`PurchaseDraft` + `PurchaseService`，`dart test` 覆盖）。
///   本文件只做：摆放输入框、把错误标到对应栏、调 `create`、保存后的反馈。
/// - **状态以控制器为真相**：数量 / 单价 / 金额的 `TextEditingController`
///   由页面 State 持有（`_RowCtl` / `_PayCtl`），保存时**合成** `PurchaseDraft`。
///   预填进价、清空表单都是直接操作控制器，简单直接。
///
/// ## 裁定落点（`docs/reply_review.md` §X 六）
///
/// | 裁定 | 落点 |
/// |---|---|
/// | P-2 常驻付款区 + 「全款」替换 + 多账户 + 默认账户 | `_paymentSection()` |
/// | P-3 保存后**保留供应商与日期**，只清明细与付款 | `_afterSaved()` |
/// | P-4 搜索列表 + 最近使用 + 扫码枪 + 「＋新建商品」 | `_showProductPicker()` |
/// | P-5 → P-7 最小供应商新建（名称必填、电话可选） | `_showPartyPicker()` |
/// | 遗漏 1 日期默认今天可改 | `_pickDate()` |
/// | 遗漏 2 取消：空表单直接清，有内容先确认 | `_cancel()` |
/// | 遗漏 3/4 键盘 + 数字键盘 | `CallbackShortcuts` + `numberWithOptions` |
/// | 遗漏 5 合计大字 + 右对齐 + 千分位 | `_totalBar()` |
/// | 遗漏 6 预填依据 = `cost_price` | `PurchaseLineDraft.fromProduct` |
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'account_hint_dialog.dart';
import 'app_dialog.dart';
import 'app_colors.dart';
import 'package:flutter/services.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart'
    show
        DraftsStore,
        MasterDataPolicy,
        MobileGuideTopic,
        mirrorEmptyMessage,
        partyMutationNotice,
        partySameNameHint;
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'keyboard_reveal.dart';
import 'mobile_guidance_dialog.dart';
import 'missing_product_dialog.dart';
import 'product_form_dialog.dart';
import 'product_name_autocomplete.dart';
import 'entry_page_title.dart';
import 'line_row.dart';
import 'scaled.dart';
import 'draft_banner.dart';
import 'submit_error_summary.dart';
import 'notice.dart';
import 'paint_first.dart';

/// 宽屏表格阈值（与销售页同一份判据：`scaledOf(720)`）
const double kLineTableMinWidth = 720;

/// 采购入库开单页。
///
/// [service] 为 `null` 时显示「数据未就绪」（数据库没打开成功）。
class PurchasePage extends StatefulWidget {
  const PurchasePage({
    super.key,
    required this.service,
    required this.productService,
    required this.sink,
    this.onSubmitted,
    this.onStorageFailure,
    required this.masterDataPolicy,
    this.partySink,
    required this.masterDataSink,
    this.mobileShell = false,
    this.drafts,
    this.showCostEstimate = true,
    this.costEstimateDays = 30,
  });

  /// 是否给「参考价」提示（提案 65；关掉 = 完全不提示）
  final bool showCostEstimate;

  /// 参考值窗口（业务日，默认 30 天）
  final int costEstimateDays;

  /// 开单页**查询**用（选择器 / 库存快照 —— 读）。
  final PurchaseService service;

  /// 提交**出口**（B3b·§CA）：页面对 [DocumentSink] 编程，**不出现
  /// 「是不是客户端」的分支**。桌面 = `ServiceSink`；手机 = `QueueSink`。
  final DocumentSink sink;

  /// 提交成功回调（B3b）。手机端注入 = 刷新三态条 + 触发自动推送（裁定 ③）。
  final void Function(DocumentSubmitResult result)? onSubmitted;

  /// 保存失败时把**原始异常**交给宿主记日志（M15，2026-10-08）。
  ///
  /// 界面只显示 [storageFailureNote] 的分类文案 —— `SqliteException` 的文本
  /// 带着整条 SQL 与绑定参数（等于把这张单的 payload 印给用户看）。
  /// `null` = 不记（测试）；生产由 `app.dart` 接到 `AppLog`。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  /// **主数据门控**（§CV·七 ① 乙，2026-10-09）：三族各自能不能在**本机**建档。
  /// 桌面 = `MasterDataPolicy.desktop()`；手机 v1 = `MasterDataPolicy.mobile()`
  /// （**只开商品**；往来仍「保留入口 + 引导」）。⚠️ **required** —— 缺省 `false`
  /// 那版默默漏装就是「手机上一切都能建」（静默丢数据），宁可编不过。
  final MasterDataPolicy masterDataPolicy;

  /// **往来方写入口的队列出口**（2026-10-20，§CV·七十七）。
  ///
  /// 手机 = `QueuePartySink`（写镜像 + 入队 + 立即推）；桌面 = `null`（服务直连主库）。
  final QueuePartySink? partySink;

  /// 主数据提交**出口**（桌面 `ServiceMasterSink` / 手机 `QueueMasterSink`）。
  /// ⚠️ 商品表单**必须**走它 —— 手机端的 `ProductService` 建在镜像上。
  final MasterDataSink masterDataSink;

  /// **壳类型**（#37①，2026-10-14）：手机壳**没有键盘** ⇒ 按钮文案不带
  /// `(Esc)` / `(Ctrl+S)` 后缀。判据沿用 `AppShell.mobileShell`（**不新造 flag**）。
  final bool mobileShell;

  /// **草稿自动保存**（真实诉求批 ①，2026-10-24，§CV·一百零三）。
  ///
  /// `null` = 不启用（现有测试都不传）。语义与销售页**逐字相同**：
  /// 1.5 s 防抖写盘、进页挂橙条不自动填、保存/放弃/取消即删。
  /// ⚠️ 三个开单页同构 —— 改这里必须扫另外两页。
  final DraftsStore? drafts;

  /// 商品搜索与「＋新建商品」复用商品建档。
  final ProductService productService;

  @override
  State<PurchasePage> createState() => _PurchasePageState();
}

/// 本页的行编辑模型 —— 实现搬到 `line_row.dart`（2026-11-26 抽离）。
///
/// ⚠️ 保留 `_RowCtl` 这个名字：本文件里有几十处 `List<_RowCtl>` / `row.xxx`，
/// 改名会制造一个巨大的、纯噪音的 diff。**类型就是同一个** [LineRowModel]。
typedef _RowCtl = LineRowModel;

/// 一条立即付款的控制器
class _PayCtl {
  _PayCtl({this.account, String amount = ''})
    : amount = TextEditingController(text: amount);

  Account? account;
  final TextEditingController amount;
  final FocusNode amountFocus = FocusNode();
  final FocusNode accountFocus = FocusNode();

  bool get isBlank => amount.text.trim().isEmpty;

  void dispose() {
    amount.dispose();
    amountFocus.dispose();
    accountFocus.dispose();
  }
}

class _PurchasePageState extends State<PurchasePage> {
  /// **本机能不能建往来方**：策略放开 **且** 出口齐备。
  ///
  /// 手机上的 `partyService` / `service` 建在**镜像**上，直写不入队 ⇒ 到不了电脑
  ///（静默丢数据）。桌面没有这个问题（直连主库）⇒ 只在策略就是「手机」且
  /// 没装出口时拦住。
  bool get _canCreateParty =>
      widget.masterDataPolicy.canCreateParties &&
      (widget.partySink != null ||
          widget.masterDataPolicy != const MasterDataPolicy.mobile());
  List<Account> _accounts = <Account>[];

  /// 账户余额（`id -> 分`，2026-12-03）：只用于"余额不足提示"。
  /// 手机离线拿不到 ⇒ 空表 ⇒ 不提示（不报错、不影响出单）。
  Map<String, int> _balances = <String, int>{};

  /// 自动补全的候选池（进页取一次；见 `initState`）
  List<Product> _products = const <Product>[];

  /// 进价**参考值**（`productId -> 分`；2026-12-04 提案 65）。
  /// 只用于「参考价 ¥X [填入]」这句提示，**绝不预填进单价框**。
  Map<String, int> _estimates = const <String, int>{};

  // ---- 表单状态 ----
  String? _partyId;
  String? _partyName;
  DateTime _date = DateTime.now();
  final TextEditingController _remark = TextEditingController();
  final List<_RowCtl> _rows = <_RowCtl>[];
  final List<_PayCtl> _pays = <_PayCtl>[];

  /// 上一次提交后仍待修正的字段。
  PurchaseDraftInvalid? _invalid;

  /// 多处错误时返回页首摘要。
  final ScrollController _scroll = ScrollController();
  final FocusNode _partyFocus = FocusNode();
  final FocusNode _dateFocus = FocusNode();
  final FocusNode _remarkFocus = FocusNode();

  // 提案 60（乙）：摘要卡上的「跳到…」只挂 4 个**静态区块** key（见
  // `submit_error_summary.dart` 的说明；行级 key 是纪律 18 的高发区，不挂）。
  final GlobalKey _headerKey = GlobalKey();
  final GlobalKey _linesKey = GlobalKey();
  final GlobalKey _paymentKey = GlobalKey();
  final GlobalKey _remarkKey = GlobalKey();

  bool _saving = false;

  // ---- 草稿（①）----
  Timer? _draftTimer;
  String _lastDraftSig = '';

  /// **保存后那一刻的表单指纹**（F2，2026-10-25 复跑）。
  ///
  /// P-3 裁定"保存后保留供应商"（连续录单更快），于是保存完表单里还剩一个往来方。
  /// 离开页面时 `_writeDraftNow()` 会把这堆"残留"当成一份草稿写下去 ——
  /// 下次进页面弹「恢复草稿」，恢复出来是空表单（复跑实测的假草稿）。
  /// 记下基线：**表单没再动过**就不写（也不调度）。
  String _savedSig = '';

  String _draftSig() {
    final Map<String, Object?> json = purchaseDraftToJson(_draft);
    json.remove('savedAt');
    return jsonEncode(json);
  }

  Map<String, Object?>? _restoreRaw;

  @override
  void initState() {
    super.initState();
    _accounts = widget.service.activeAccounts();
    if (widget.showCostEstimate) {
      try {
        _estimates = widget.service.costEstimates(
          days: widget.costEstimateDays,
        );
      } catch (_) {
        // 拿不到参考值不影响开单（它只是"看一眼"）
        _estimates = const <String, int>{};
      }
    }
    try {
      _balances = widget.service.accountBalances();
    } catch (_) {
      // 离线 / 只读 / 镜像库没有资金流水 ⇒ 拿不到就不提示
      _balances = <String, int>{};
    }
    // 自动补全的候选池：**进页取一次**，之后全在内存里筛（不按键查库）。
    // `active: null` = 含停用 —— 输入完整名称时也要给出来，否则用户会
    // 以为它不存在，反手建一个重名的（与 findByExactName 同口径）。
    _products = widget.productService.list(active: null, limit: 5000);
    final Map<String, Object?>? raw = widget.drafts?.read(DraftKind.purchase);
    if (raw != null) {
      if (purchaseDraftFromJson(raw) == null) {
        widget.drafts!.delete(DraftKind.purchase);
      } else {
        _restoreRaw = raw;
      }
    }
    // 默认账户：第一个启用中的（一般是现金）—— 用户不用每次都选
    if (_accounts.isNotEmpty) {
      _pays.add(_PayCtl(account: _accounts.first));
    }
    _addRow();
  }

  @override
  void dispose() {
    // ① 先同步落盘再 dispose 控制器（顺序反了就读不到用户输入）
    _draftTimer?.cancel();
    _writeDraftNow();
    _scroll.dispose();
    _partyFocus.dispose();
    _dateFocus.dispose();
    _remarkFocus.dispose();
    _remark.dispose();
    for (final _RowCtl row in _rows) {
      row.dispose();
    }
    for (final _PayCtl pay in _pays) {
      pay.dispose();
    }
    super.dispose();
  }

  // ------------------------------------------------------------ 草稿自动保存（①）

  void _maybeScheduleDraft() {
    if (widget.drafts == null) return;
    if (_savedSig.isNotEmpty && _draftSig() == _savedSig) return; // F2：保存后的残留
    final Map<String, Object?> json = purchaseDraftToJson(_draft);
    json.remove('savedAt');
    final String sig = jsonEncode(json);
    if (sig == _lastDraftSig) return;
    _lastDraftSig = sig;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 1500), _writeDraftNow);
  }

  void _writeDraftNow() {
    final DraftsStore? store = widget.drafts;
    if (store == null) return;
    // F2：保存后表单没再动过 ⇒ 这是残留，不是用户要留的草稿
    if (_savedSig.isNotEmpty && _draftSig() == _savedSig) {
      store.delete(DraftKind.purchase);
      return;
    }
    final PurchaseDraft draft = _draft;
    if (!purchaseDraftHasContent(draft)) {
      // F1（2026-10-25 复跑）：**表单空 ≠ 用户清空了草稿**。
      // 进页时草稿只被读进 `_restoreRaw` 等用户点「恢复」，表单本来就还是空的；
      // 此时删掉 = 「切两次页面就丢」。宁可多留一份脏数据，也不吞用户输入。
      if (_restoreRaw != null) return;
      store.delete(DraftKind.purchase);
      return;
    }
    store.writeSync(DraftKind.purchase, purchaseDraftToJson(draft));
  }

  void _discardDraft() {
    widget.drafts?.delete(DraftKind.purchase);
    setState(() {
      _restoreRaw = null;
      _lastDraftSig = '';
    });
  }

  void _restoreDraft() {
    final PurchaseDraft? draft = purchaseDraftFromJson(_restoreRaw);
    if (draft == null) {
      _discardDraft();
      return;
    }
    setState(() {
      _partyId = draft.partyId;
      _partyName = draft.partyName.isEmpty ? null : draft.partyName;
      final DateTime? day = DateTime.tryParse(draft.date);
      if (day != null) _date = day;
      _remark.text = draft.remark;

      for (final _RowCtl row in _rows) {
        row.dispose();
      }
      _rows.clear();
      for (final PurchaseLineDraft line in draft.lines) {
        final _RowCtl row = _RowCtl(
          quantity: line.quantity,
          unitPrice: line.unitPrice,
        );
        final Product? product = line.productId.isEmpty
            ? null
            : widget.productService.byId(line.productId);
        row.product = product;
        // ② 手打名字的行也要把名字填回去（草稿里存了 `productName`）
        row.name.text = line.productName.trim().isEmpty
            ? (product?.name ?? '')
            : line.productName.trim();
        row.baseUnit = line.baseUnit ?? product?.unit;
        row.packageUnit = line.packageUnit ?? product?.packageUnit;
        row.packageSize = line.packageSize ?? product?.packageSize;
        row.entryUnit = line.entryUnit;
        _rows.add(row);
      }
      if (_rows.isEmpty) _rows.add(_RowCtl());

      for (final _PayCtl pay in _pays) {
        pay.dispose();
      }
      _pays.clear();
      for (final PurchasePaymentDraft p in draft.payments) {
        Account? account;
        for (final Account a in _accounts) {
          if (a.id == p.accountId) {
            account = a;
            break;
          }
        }
        _pays.add(_PayCtl(account: account, amount: p.amount));
      }
      if (_pays.isEmpty && _accounts.isNotEmpty) {
        _pays.add(_PayCtl(account: _accounts.first));
      }

      _restoreRaw = null;
      _lastDraftSig = '';
    });
  }

  Widget _draftBanner(ThemeData theme) {
    final Object? rawLines = _restoreRaw?['lines'];
    return DraftBanner(
      prefix: 'purchase',
      savedAt: draftSavedAt(_restoreRaw),
      lineCount: rawLines is List ? rawLines.length : 0,
      onRestore: _restoreDraft,
      onDiscard: _discardDraft,
    );
  }

  // ------------------------------------------------------------ 草稿合成

  /// 从控制器合成草稿。**控制器是真相**，草稿按需构造。
  PurchaseDraft get _draft => PurchaseDraft(
    partyId: _partyId,
    partyName: _partyName ?? '',
    date: _fmtDate(_date),
    remark: _remark.text,
    lines: <PurchaseLineDraft>[
      for (final _RowCtl row in _rows)
        PurchaseLineDraft(
          // ② 手打名字的行：`productId` 为空、`productName` 有值（服务层补档）
          productId: row.product?.id ?? '',
          productName: row.name.text.trim(),
          quantity: row.quantity.text,
          unitPrice: row.unitPrice.text,
          entryUnit: row.entryUnit,
          baseUnit: row.baseUnit,
          packageUnit: row.packageUnit,
          packageSize: row.packageSize,
        ),
    ],
    payments: <PurchasePaymentDraft>[
      for (final _PayCtl pay in _pays)
        PurchasePaymentDraft(
          accountId: pay.account?.id ?? '',
          accountName: pay.account?.name ?? '',
          amount: pay.amount.text,
        ),
    ],
  );

  static String _fmtDate(DateTime date) =>
      '${date.year}-${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  // ------------------------------------------------------------ 动作

  // 只有提交失败后才继续校验，改完一格仍能直接找到其余错误。
  void _refreshErrors() {
    if (_invalid != null) _invalid = purchaseDraftFailure(_draft);
  }

  void _addRow() {
    setState(() {
      _rows.add(_RowCtl());
      _refreshErrors();
    });
  }

  void _removeRow(int index) {
    setState(() {
      _rows[index].dispose();
      _rows.removeAt(index);
      if (_rows.isEmpty) _addRow();
      _refreshErrors();
    });
  }

  void _addPayment() {
    setState(() {
      _pays.add(_PayCtl(account: _accounts.isEmpty ? null : _accounts.first));
      _refreshErrors();
    });
  }

  void _removePayment(int index) {
    setState(() {
      _pays[index].dispose();
      _pays.removeAt(index);
      _refreshErrors();
    });
  }

  /// 「全款」：**替换**语义 —— 清掉已有多条付款，填入一条等额
  /// （点全款意味着「我不打算部分付了」）。
  void _fillFullPayment() {
    final int total = _draft.totalCents;
    setState(() {
      for (final _PayCtl pay in _pays) {
        pay.dispose();
      }
      _pays
        ..clear()
        ..add(
          _PayCtl(
            account: _accounts.isEmpty ? null : _accounts.first,
            amount: Money.format(total),
          ),
        );
      _refreshErrors();
    });
  }

  Future<void> _pickDate() async {
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: _date,
      // 2026-10-28 用户实测：原先是 ±730 / +365 天，导致日期选择器**只能选到
      // 2024–2027 年**（他原话「为何只能选到 2024 到 2027」）。补录老单 / 选未来
      // 送货日都够不着。取 20 年前 ~ 10 年后：覆盖个体户全部合理场景，又不至于
      // 让年份列表从 1826 年开始（那反而难选）。
      firstDate: _date.subtract(const Duration(days: 7300)),
      lastDate: _date.add(const Duration(days: 3650)),
      helpText: '选择采购日期',
    );
    if (picked == null) return;
    setState(() {
      _date = picked;
      _refreshErrors();
    });
  }

  /// 选供应商：底部弹层（搜索 + 新建）。返回后刷新供应商列表。
  Future<void> _pickParty() async {
    final PartyMutation? picked = await _showPartyPicker(
      context,
      widget.service,
    );
    if (picked == null) return;
    final Party party = picked.party;
    setState(() {
      _partyId = party.id;
      _partyName = party.name;
      _refreshErrors();
    });
    // #40①：提交后**如实告知**发生了什么（以前采购页整个丢掉这个信息）
    final String? notice = partyMutationNotice(
      picked,
      role: PartyRole.supplier,
    );
    if (notice != null && mounted) {
      showSnack(
        context,
        SnackBar(content: Text(notice), duration: const Duration(seconds: 4)),
      );
    }
  }

  /// 清除供应商 = 改为散采（当场结清）
  void _clearParty() {
    setState(() {
      _partyId = null;
      _partyName = null;
      _refreshErrors();
    });
  }

  /// 打开商品表单（名字预填），建好后绑到同名的那一行（「去填详细信息」那条路）。
  Future<void> _openProductFormFor(String name) async {
    final Product? created = await showProductFormDialog(
      context,
      service: widget.productService,
      sink: widget.masterDataSink,
      initialName: name,
    );
    if (created == null || !mounted) return;
    setState(() {
      for (final _RowCtl row in _rows) {
        if (row.product == null && row.name.text.trim() == name.trim()) {
          row.attachProduct(created);
        }
      }
    });
  }

  /// `sink.submitPurchase` 是**同步**的（库操作 / 入队进程内完成，无 IO 等待）。
  Future<void> _save() async {
    if (_saving) return;

    // ② 无缝建档（2026-10-25，§CV·一百零五）：手打名字的行先按名字绑一次
    // 已有商品（只读），剩下的才是真·缺档 —— 名字一样就不拿弹窗打扰用户（④甲）。
    final ProductBackfill backfill = ProductBackfill(widget.productService.db);
    for (final _RowCtl row in _rows) {
      if (row.product != null || row.name.text.trim().isEmpty) continue;
      final Product? found = backfill.findByName(row.name.text);
      if (found != null) row.attachProduct(found);
    }
    final List<String> missing = <String>[
      for (final _RowCtl row in _rows)
        if (row.product == null && row.name.text.trim().isNotEmpty)
          row.name.text.trim(),
    ];
    if (missing.isNotEmpty) {
      final MissingProductChoice choice = await showMissingProductDialog(
        context,
        names: missing.toSet().toList(),
      );
      if (!mounted) return;
      if (choice == MissingProductChoice.cancel) return;
      if (choice == MissingProductChoice.openForm) {
        await _openProductFormFor(missing.first);
        return; // 本单不保存
      }
    }

    final PurchaseDraft draft = _draft;
    setState(() => _saving = true);
    await letBusyStatePaint();
    if (!mounted) return;
    try {
      // B3b：提交走 Sink（桌面 = 落库+规则；手机 = 入队）——页面无分支
      final DocumentSubmitResult result = widget.sink.submitPurchase(draft);
      if (result.isFailure) {
        // 校验失败（裁定 ⑥）：带着原始的 PurchaseDraftInvalid 标红字段
        setState(() {
          _invalid = result.error! as PurchaseDraftInvalid;
          _saving = false;
        });
        final SubmitErrorItem? error = _submitErrorItems().singleOrNull;
        if (error?.focusNode != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && identical(_invalid, result.error)) {
              error!.revealField();
            }
          });
        } else {
          _scrollToTop();
        }
        return;
      }
      _afterSaved(result);
    } on RuleRejected catch (error) {
      // #23（2026-10-17 裁定甲）：**业务拒绝** —— 规则层的文案已写「怎么办」，
      // 照实显示（此前的「请再试一次」对它必然重试再败）。不调
      // onStorageFailure：这不是内部错误（detail 已由引擎经 onInternalError
      // 进宿主日志）。草稿保留，改完能直接再交。
      setState(() => _saving = false);
      showSnack(
        context,
        SnackBar(
          content: Text(error.reason),
          duration: const Duration(seconds: 8),
        ),
      );
    } catch (error, stack) {
      setState(() => _saving = false);
      // M15（2026-10-08）：界面只给**分类文案**，原始异常交给宿主记日志 ——
      // `SqliteException` 的文本带着整条 SQL 与绑定参数（等于把这张单印出来）
      widget.onStorageFailure?.call(error, stack);
      showSnack(
        context,
        SnackBar(
          content: Text(storageFailureNote(error)),
          duration: const Duration(seconds: 8),
        ),
      );
    }
  }

  /// 保存成功：**保留供应商与日期**（连续给同一供应商录多笔 / 补录同一天是常态），
  /// 只清明细与付款 —— 每次开单不多两步（§X 六 / P-3）。
  void _afterSaved(DocumentSubmitResult result) {
    // ① 保存成功 ⇒ 草稿使命完成
    widget.drafts?.delete(DraftKind.purchase);
    _lastDraftSig = '';
    // F2：等这一帧的 setState 落地（明细已清空、只留往来方）再记"保存后基线"；
    // 用户之后再动任何输入，指纹就偏离基线 ⇒ 照常写草稿。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _savedSig = _draftSig();
    });
    setState(() {
      _invalid = null;
      for (final _RowCtl row in _rows) {
        row.dispose();
      }
      _rows.clear();
      _addRow();
      for (final _PayCtl pay in _pays) {
        pay.dispose();
      }
      _pays.clear();
      if (_accounts.isNotEmpty) {
        _pays.add(_PayCtl(account: _accounts.first));
      }
      _saving = false;
    });

    // B3b：提交成功回调（手机端装配 = 刷新三态条 + 自动推送；桌面为 null）
    widget.onSubmitted?.call(result);

    // 裁定 ②：入队成功的文案在 core（`queuedNotice`），UI 不造句
    if (result.isQueued) {
      showSnack(
        context,
        SnackBar(
          content: Text(result.queuedNotice!),
          duration: const Duration(seconds: 6),
        ),
      );
      return;
    }

    final String due = result.dueCents > 0
        ? '，欠款 ¥${Money.formatGrouped(result.dueCents)}'
        : '（已结清）';
    // §AY·四 的**第二处告知**：SnackBar 再说一次「记了多少、找了多少」。
    // 措辞取自 core 的 `Overpay.savedNoteOf` —— 与销售页、核销对话框**同源**。
    final String change = Overpay.savedNoteOf(
      recordedCents: result.paidCents,
      changeCents: result.changeCents,
    );
    final String partyDue = (result.partyDueCents ?? 0) > 0
        ? '；$_partyName 累计欠款 ¥${Money.formatGrouped(result.partyDueCents!)}'
        : '';
    showSnack(
      context,
      SnackBar(
        content: Text(
          '单号 ${result.finalDocNo} 已保存 ¥${Money.formatGrouped(result.totalCents)}'
          '$due${change.isEmpty ? '' : '，$change'}$partyDue',
        ),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  /// 取消：空表单直接清；有内容先确认「确定要放弃吗」
  /// （`ui_principles.md` §1.2「给『我错了也能补救』的信心」）。
  ///
  /// 本页是导航内容区的一部分（不是独立路由），「离开」即回到初始状态。
  /// 草稿是否有内容 —— **取消确认**与**返回拦截**（M09）共用同一判据。
  ///
  /// ⚠️ M11（2026-10-08）：**备注也算内容**。以前只填备注时点取消会直接清空，
  /// 用户白打了一行字（三种表单都如此，报告实测）。
  bool get _hasContent =>
      _partyId != null ||
      _rows.any((_RowCtl row) => !row.isEmpty) ||
      _pays.any((_PayCtl pay) => !pay.isBlank) ||
      _remark.text.trim().isNotEmpty;

  /// 「取消这次开单」：有内容先确认；确认（或本来为空）⇒ 清草稿并返回 `true`。
  ///
  /// ⚠️ 只回答「是否放弃」，**不负责退出页面**（#51 裁定乙）—— 退出是调用方
  /// （`PopScope` 的返回拦截）的事：手机确认后 pop 路由，桌面不退出。
  Future<bool> _cancel() async {
    if (_hasContent) {
      final bool? confirmed = await showDialog<bool>(
        context: context,
        builder: (BuildContext dialogContext) => AppDialog(
          title: const Text('放弃这次开单？'),
          content: const Text(
            '已填写的内容会被清空，且不会保存。',
            style: TextStyle(height: 1.6),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('继续填'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('放弃'),
            ),
          ],
        ),
      );
      if (confirmed != true) return false;
    }
    if (!mounted) return false;
    // ① 用户确认放弃 ⇒ 草稿一起删
    widget.drafts?.delete(DraftKind.purchase);
    _lastDraftSig = '';
    setState(() {
      _partyId = null;
      _partyName = null;
      _date = DateTime.now();
      _remark.clear();
      for (final _RowCtl row in _rows) {
        row.dispose();
      }
      _rows.clear();
      _addRow();
      for (final _PayCtl pay in _pays) {
        pay.dispose();
      }
      _pays.clear();
      if (_accounts.isNotEmpty) {
        _pays.add(_PayCtl(account: _accounts.first));
      }
      _invalid = null;
    });
    // #51（裁定乙）：本方法只回答「是否确认放弃」—— 退不退出由调用方定
    return true;
  }

  /// 从**自动补全候选**里选中一条（2026-10-29，提案「商品名称自动补全」）。
  ///
  /// 与 [_pickProduct]（对话框选择）只差一件事：**要不要问「覆盖」**。
  /// 裁定 `D1′乙`（前缀豁免）：用户正在往这个候选搜（输入是名称前缀 /
  /// 正好是编码）就直接填，不问；只有「本来写着别的商品、突然要换成它」才问。
  Future<void> _pickCandidate(
    _RowCtl row,
    Product picked, {
    required String typedBefore,
  }) async {
    final String typed = typedBefore.trim();
    if (typed.isNotEmpty && !_isTypingTowards(typed, picked)) {
      final bool replace = await _confirmReplaceProduct(typed, picked.name);
      if (!replace || !mounted) {
        // ⚠️ 取消必须**把字还回去**：`RawAutocomplete` 在回调之前就已经把
        // 输入框改成候选名了（Flutter 源码 `_RawAutocompleteState._select`）。
        row.name.text = typedBefore;
        return;
      }
    }
    // 与对话框选择**完全同款**的绑定与预填
    row.attachProduct(picked);
    // 2026-12-04（提案 65）：**不预填 0.00** —— 未填进价的商品会变成"单价 0"，
    // 用户以为软件替他填好了。没进价就留空，另给「参考价」提示让他自己决定。
    if (picked.costPrice > 0) {
      row.unitPrice.text = Money.format(picked.costPrice);
    }
    setState(_refreshErrors);
    if (mounted) FocusScope.of(context).nextFocus();
  }

  /// 输入框里的词是不是「正在往这个候选搜」：名称前缀，或编码完全相同。
  bool _isTypingTowards(String typed, Product picked) {
    final String t = typed.toLowerCase();
    if (t.isEmpty) return true;
    return picked.name.trim().toLowerCase().startsWith(t) ||
        picked.code.trim().toLowerCase() == t;
  }

  /// 「换掉这一行的商品？」—— 只在 `D1′乙` 判定要问的时候才弹。
  Future<bool> _confirmReplaceProduct(String from, String to) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AppDialog(
        title: const Text('换掉这一行的商品？'),
        content: Text('原来是「$from」，要换成「$to」吗？'),
        actions: <Widget>[
          TextButton(
            key: const Key('replace-product-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('replace-product-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('换掉'),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  /// 同一个名字**只问一次**（防重复弹窗）
  final Set<String> _createOffered = <String>{};

  /// 回车且名字在库里找不到 ⇒ 问「要不要现在建档」（提案 §四·B / 诉求 6）。
  ///
  /// 选「先不建」⇒ 该行保持「只有名字」，保存时仍由 `missing_product_dialog`
  /// 兜底 —— **两条路互不替代**。
  Future<void> _offerCreate(_RowCtl row, String typedName) async {
    final String name = typedName.trim();
    if (name.isEmpty || !_createOffered.add(name)) return;
    final Product? created = await offerCreateMissingProduct(
      context,
      typedName: name,
      service: widget.productService,
      sink: widget.masterDataSink,
      allowOpeningStock: widget.mobileShell,
    );
    if (created == null || !mounted) return;
    // 建好了 ⇒ 直接绑到这一行（与「选商品」同款：无条件预填价格）
    row.attachProduct(created);
    row.unitPrice.text = Money.format(created.costPrice);
    setState(_refreshErrors);
  }

  // ------------------------------------------------------------ 选择器

  /// 商品选择器：搜索 + 最近使用 + 扫码枪回车 + 「＋新建商品」
  Future<void> _pickProduct(int rowIndex) async {
    final Product? picked = await _showProductPicker(context);
    if (picked == null || rowIndex >= _rows.length) return;
    final _RowCtl row = _rows[rowIndex];
    row.attachProduct(picked); // v3：带换算上下文 + 重置录入单位（含 priceTouched = false）
    // ⚠️ **无条件**预填进价 —— 别在这里加守卫。换商品（**含重选同一商品**）时，
    // 旧价对新商品没有意义，必须覆盖；而 `priceTouched` 的语义是「用户**手改过**」，
    // 不是「是否预填过」—— 把它当预填守卫用**正是 #25 的病根**（§CV·二四·一 / §CV·二五）。
    // 与「切单位」（§BG 方案 A）判据**不同**：那里换的是**同一商品**的价格单位，
    // 手改过的价仍是用户的意愿 ⇒ 「未被手改才跟随」；这里换的是**不同商品** ⇒ 总覆盖。
    // 2026-12-04（提案 65）：**不预填 0.00** —— 未填进价的商品会变成"单价 0"，
    // 用户以为软件替他填好了。没进价就留空，另给「参考价」提示让他自己决定。
    if (picked.costPrice > 0) {
      row.unitPrice.text = Money.format(picked.costPrice);
    }
    setState(_refreshErrors);
  }

  /// 选供应商 + 最小新建
  ///
  /// 返回 [PartyMutation]（#40① 裁定甲-改）：页面要据此说出「新建了 / 追加了身份 /
  /// 复活了停用档」。选中已有供应商时 action = `existing`（没什么要解释的）。
  Future<PartyMutation?> _showPartyPicker(
    BuildContext context,
    PurchaseService service,
  ) {
    return showModalBottomSheet<PartyMutation>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => _PartyPickerSheet(
        service: service,
        canCreate: _canCreateParty,
        partySink: widget.partySink,
      ),
    );
  }

  /// 商品选择器
  ///
  /// 「最近采购」查的是 `document_lines`（采购数据，不是主数据），
  /// 所以在 `PurchaseService` 上 —— 由页面查好**当参数传入**；
  /// 搜索与新建仍走 `ProductService`。
  Future<Product?> _showProductPicker(BuildContext context) {
    return showModalBottomSheet<Product>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext sheetContext) => _ProductPickerSheet(
        service: widget.productService,
        recentProducts: widget.service.recentlyPurchased(),
        canCreate: widget.masterDataPolicy.canCreateProducts,
        sink: widget.masterDataSink,
        allowOpeningStock: widget.mobileShell,
      ),
    );
  }

  // ------------------------------------------------------------ 摆放

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // ① 草稿：任何输入变化都会重建 ⇒ 在这里统一调度防抖（与销售页同款）
    _maybeScheduleDraft();
    // M09（2026-10-08）：**返回键也要走放弃确认** —— AppBar 返回箭头（手机壳的
    // 整屏开单页）与系统返回都绕过下面绑定的 Escape，以前填了数量点返回直接丢草稿。
    return PopScope(
      // #51（2026-10-15 裁定）：**手机** = 有内容拦返回，确认放弃 ⇒ 清草稿 +
      // 退出页面（开单页是推入的整屏路由，返回键语义 = 离开）；**桌面** =
      // 一律不 pop —— 系统返回键（Alt+← / 鼠标侧键）不启用：中老年用户不认识
      // 它，误触会走到「放弃确认」、有丢草稿风险；桌面清空只走 Esc / 取消按钮。
      canPop: widget.mobileShell && !_hasContent,
      onPopInvokedWithResult: (bool didPop, Object? result) async {
        if (didPop) return;
        if (!widget.mobileShell) return; // 桌面吞掉系统返回（见上）
        final bool confirmed = await _cancel();
        if (confirmed && context.mounted) Navigator.of(context).pop();
      },
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.escape): _cancel,
        },
        child: FocusScope(
          // #37甲（2026-10-14）：这里**必须**是 `FocusScope`，不能降回 `Focus` ——
          // `CallbackShortcuts` 内部是 `Focus(canRequestFocus: false)`，按键只能靠
          // **后代节点上溯**经过它；而点页内空白会触发 `EditableText.onTapOutside`
          // （桌面专属）调 `unfocus()`，默认 `disposition: scope` 把焦点升到
          // **最近的外层 scope**。若是普通 `Focus`，焦点升到路由的 `FocusScope`
          // （在 `CallbackShortcuts` **之上**）⇒ 上溯不再经过它 ⇒ Ctrl+S / Esc 静默失效。
          // 换成 `FocusScope` ⇒ 最近 scope 就是本页 ⇒ 焦点留在页内 ⇒ 恒生效。
          autofocus: true,
          // C3·真机反馈 ④：键盘（含输入法候选栏）高度变化时，把焦点字段滚回可视区
          child: KeyboardReveal(
            child: Scaffold(
              body: SafeArea(
                child: SingleChildScrollView(
                  controller: _scroll,
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      // 2026-11-26（提案 §1.3）：沉浸模式下页面内**没有标题**时，
                      // 用户开单前无法确认"我在开哪一种单"（三页录入区几乎一样）。
                      const EntryPageTitle('采购入库'),
                      // ① 草稿橙条（最上面：进页第一眼看到「上次的东西还在」）
                      if (_restoreRaw != null) _draftBanner(theme),
                      // §CV·八十 批 1 ③：失败时把「哪几处要填」摆在页顶
                      SubmitErrorSummary(
                        items: _submitErrorItems(),
                        onJump: _jumpTo,
                      ),
                      KeyedSubtree(key: _headerKey, child: _headerRow(theme)),
                      const Divider(height: 24),
                      KeyedSubtree(key: _linesKey, child: _linesSection(theme)),
                      _totalBar(theme),
                      const Divider(height: 24),
                      KeyedSubtree(
                        key: _paymentKey,
                        child: _paymentSection(theme),
                      ),
                      const SizedBox(height: 16),
                      KeyedSubtree(key: _remarkKey, child: _remarkField()),
                      // 2026-12-01（真机 P0）：手机上「保存」不许随内容滚走 ——
                      // 键盘一弹它就永远点不到（用户实测）。桌面保持原位。
                      if (!widget.mobileShell) ...<Widget>[
                        const SizedBox(height: 24),
                        _actions(theme),
                      ] else
                        const SizedBox(height: 96),
                    ],
                  ),
                ),
              ),
              bottomNavigationBar: widget.mobileShell
                  ? _stickyActions(theme)
                  : null,
            ),
          ),
        ),
      ),
    );
  }

  /// 供应商 + 日期
  /// 失败时滚回页顶（用户视线在页底的保存按钮）
  void _scrollToTop() {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(0);
  }

  /// 摘要卡上的「跳到 XX」：把那个区块滚进视口（提案 60 · 乙）。
  Future<void> _jumpTo(SubmitSection section) async {
    final BuildContext? target = switch (section) {
      SubmitSection.header => _headerKey.currentContext,
      SubmitSection.lines => _linesKey.currentContext,
      SubmitSection.payments => _paymentKey.currentContext,
      SubmitSection.remark => _remarkKey.currentContext,
    };
    if (target == null) return;
    await Scrollable.ensureVisible(
      target,
      alignment: 0.12,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  /// 按行和字段保留每一处错误。
  List<SubmitErrorItem> _submitErrorItems() {
    final PurchaseDraftInvalid? invalid = _invalid;
    if (invalid == null) return const <SubmitErrorItem>[];

    // 采购页叫「供应商」「付款」，不叫「往来方」「收款」
    SubmitErrorItem headerError(PurchaseField field, String message) {
      final (section, label, focus) = switch (field) {
        PurchaseField.party => (SubmitSection.header, '供应商', _partyFocus),
        PurchaseField.date => (SubmitSection.header, '日期', _dateFocus),
        PurchaseField.lines => (
          SubmitSection.lines,
          '明细',
          _rows.firstOrNull?.nameFocus,
        ),
        PurchaseField.payments => (
          SubmitSection.payments,
          '付款',
          _pays.firstOrNull?.amountFocus,
        ),
        PurchaseField.remark => (SubmitSection.remark, '备注', _remarkFocus),
      };
      return SubmitErrorItem(
        message,
        section: section,
        sectionLabel: label,
        focusNode: focus,
      );
    }

    return <SubmitErrorItem>[
      for (final entry in invalid.fieldErrors.entries)
        headerError(entry.key, entry.value),
      for (final (i, errors) in invalid.lineErrors.indexed)
        for (final e in errors.entries)
          SubmitErrorItem(
            '第 ${i + 1} 行：${e.value}',
            section: SubmitSection.lines,
            focusNode: switch (e.key) {
              PurchaseLineField.product => _rows[i].nameFocus,
              PurchaseLineField.quantity => _rows[i].quantityFocus,
              PurchaseLineField.unitPrice => _rows[i].priceFocus,
              PurchaseLineField.entryUnit =>
                _rows[i].canSwitchPackage
                    ? _rows[i].unitFocus
                    : _rows[i].quantityFocus,
              PurchaseLineField.discount => _rows[i].priceFocus,
            },
          ),
      for (final (i, errors) in invalid.paymentErrors.indexed)
        for (final e in errors.entries)
          SubmitErrorItem(
            '第 ${i + 1} 笔付款：${e.value}',
            section: SubmitSection.payments,
            focusNode: e.key == PurchasePaymentField.amount
                ? _pays[i].amountFocus
                : _pays[i].accountFocus,
          ),
    ];
  }

  Widget _headerRow(ThemeData theme) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Expanded(
        flex: 3,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('供应商', style: theme.textTheme.bodySmall),
            const SizedBox(height: 4),
            InkWell(
              onTap: _saving ? null : _pickParty,
              focusNode: _partyFocus,
              child: InputDecorator(
                isEmpty: _partyName == null,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _invalid?.fieldErrors[PurchaseField.party],
                ),
                child: Text(
                  _partyName ?? '散采（不记往来）',
                  style: TextStyle(
                    height: 1.6,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ),
            if (_partyName != null)
              TextButton(onPressed: _clearParty, child: const Text('改为散采')),
          ],
        ),
      ),
      const SizedBox(width: 16),
      Expanded(
        flex: 2,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('日期', style: theme.textTheme.bodySmall),
            const SizedBox(height: 4),
            InkWell(
              onTap: _saving ? null : _pickDate,
              focusNode: _dateFocus,
              child: InputDecorator(
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  isDense: true,
                  errorText: _invalid?.fieldErrors[PurchaseField.date],
                ),
                child: Text(
                  _fmtDate(_date),
                  style: TextStyle(
                    height: 1.6,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ],
  );

  Widget _linesSection(ThemeData theme) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      Row(
        children: <Widget>[
          // 2026-10-22（§CV·八十一 批 2 第 8 条）：必填红星与销售/送货同款
          Expanded(child: Text('商品明细 *', style: theme.textTheme.titleMedium)),
        ],
      ),
      if (_invalid?.fieldErrors[PurchaseField.lines] != null) ...<Widget>[
        const SizedBox(height: 4),
        Text(
          _invalid!.fieldErrors[PurchaseField.lines]!,
          style: TextStyle(color: theme.colorScheme.error, height: 1.6),
        ),
      ],
      const SizedBox(height: 8),
      // 2026-11-29（§2.2 第二轮）：与销售页 1:1 —— 宽屏表格、窄屏卡片。
      LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final bool useTable =
              constraints.maxWidth >= scaledOf(context, kLineTableMinWidth);
          final List<Widget> rows = <Widget>[
            for (int i = 0; i < _rows.length; i++)
              _purchaseRow(context, i, useTable),
          ];
          if (!useTable) return Column(children: rows);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[const LineTableHeader(), ...rows],
          );
        },
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: _saving ? null : _addRow,
          icon: const Icon(Icons.add),
          label: const Text('加一行'),
        ),
      ),
    ],
  );

  /// 一行明细：宽屏给表格行、窄屏给卡片（Key 与行为完全一致）。
  Widget _purchaseRow(BuildContext context, int i, bool useTable) {
    final Map<PurchaseLineField, String>? raw =
        _invalid == null || i >= _invalid!.lineErrors.length
        ? null
        : _invalid!.lineErrors[i];
    final LineCardErrors errors = LineCardErrors(
      product: raw?[PurchaseLineField.product],
      quantity: raw?[PurchaseLineField.quantity],
      price: raw?[PurchaseLineField.unitPrice],
      unit: raw?[PurchaseLineField.entryUnit],
    );
    final ValueChanged<String> onCreate =
        widget.masterDataPolicy.canCreateProducts
        ? (String typed) => _offerCreate(_rows[i], typed)
        : (String _) {};
    final VoidCallback? onRemove = _rows.length > 1
        ? () => _removeRow(i)
        : null;

    final Widget rowWidget = useTable
        ? LineTableRow(
            key: ValueKey<int>(i),
            keyPrefix: 'purchase',
            row: _rows[i],
            index: i,
            errors: errors,
            enabled: !_saving,
            allowTypedName: widget.sink.canCreateProducts,
            forPurchase: true,
            // 采购不显示库存提示（入库前后库存都会变，快照只会误导）
            showStockHint: false,
            products: _products,
            onPickedProduct: (Product p, {required String typedBefore}) =>
                _pickCandidate(_rows[i], p, typedBefore: typedBefore),
            onCreateRequested: onCreate,
            onPickProduct: () => _pickProduct(i),
            onChanged: () => setState(_refreshErrors),
            onRemove: onRemove,
          )
        : _LineCard(
            key: ValueKey<int>(i),
            row: _rows[i],
            index: i,
            errors: raw,
            enabled: !_saving,
            products: _products,
            onPickedProduct: (Product p, {required String typedBefore}) =>
                _pickCandidate(_rows[i], p, typedBefore: typedBefore),
            onCreateRequested: onCreate,
            allowTypedName: widget.sink.canCreateProducts,
            onPickProduct: () => _pickProduct(i),
            onChanged: () => setState(_refreshErrors),
            onRemove: onRemove,
          );
    // 「参考价」提示（2026-12-04 提案 65）：**只在三个条件同时成立时出现** ——
    // ① 开关开；② 该行商品档案里没填进价；③ 窗口内有参考值。
    // 单价框**不预填**，用户点「填入」才写进去；手填的值不拦不改。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        rowWidget,
        if (_costHintFor(i) case final Widget hint) hint,
      ],
    );
  }

  /// 该行要不要给「参考价」提示；不要就是 `null`。
  Widget? _costHintFor(int i) {
    if (!widget.showCostEstimate) return null;
    final _RowCtl row = _rows[i];
    // ⚠️ 不能只看 `row.product`：选完商品后那条模型会被刷新（实测 `product` 为 null），
    // 所以**按名称回查**已加载的商品表 —— 与页面其它地方同一套判定。
    Product? product = row.product;
    if (product == null) {
      final String typed = row.name.text.trim();
      for (final Product p in _products) {
        if (p.name.trim() == typed) {
          product = p;
          break;
        }
      }
    }
    if (product == null) return null;
    if (product.costPrice > 0) return null; // 档案里有进价，不用参考
    final int? estimate = _estimates[product.id];
    if (estimate == null) return null;
    if (row.unitPrice.text.trim().isNotEmpty) return null; // 用户已经填了，不打扰
    return Padding(
      padding: const EdgeInsets.only(left: 12, right: 12, bottom: 6),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '参考价 ≈ ¥${Money.format(estimate)}'
              '（最近 ${widget.costEstimateDays} 天进价，仅供参考）',
              style: TextStyle(
                height: 1.5,
                fontSize: 12,
                color: Theme.of(context).textTheme.bodySmall?.color,
              ),
            ),
          ),
          TextButton(
            key: Key('purchase-cost-fill-$i'),
            onPressed: () => setState(() {
              row.unitPrice.text = Money.format(estimate);
              _refreshErrors();
            }),
            child: const Text('填入'),
          ),
        ],
      ),
    );
  }

  /// 合计：**大字 + 右对齐 + 千分位**（用户最关心的数字）
  Widget _totalBar(ThemeData theme) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    // 2026-11-18（极窄护栏）：`Row` + `Expanded` 救不了「金额是不可断行的词」
    // —— 108 宽 + 2 倍字号下溢出 8.3 px（销售页同款，纪律 18 一次改齐三页）。
    // 改 `Wrap`：放得下时 spaceBetween 与旧视觉一致（标签靠左、金额贴右），
    // 放不下就让金额落第二行。
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: 2,
      children: <Widget>[
        // 与销售页 1:1（2026-11-29）：标签小字、金额大字
        Text('合计', style: theme.textTheme.titleMedium),
        Text(
          '¥ ${Money.formatGrouped(_draft.totalCents)}',
          key: const Key('purchase-total-amount'),
          textAlign: TextAlign.right,
          style: theme.textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w700,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ],
    ),
  );

  /// **付款区**（2026-11-29 与销售页 1:1）：一个"收银台"区块。
  Widget _paymentSection(ThemeData theme) => LayoutBuilder(
    builder: (BuildContext context, BoxConstraints constraints) {
      // 极窄（108 内容区）时容器内边距会把下拉框挤爆 ⇒ 压到 4
      final double pad = constraints.maxWidth < scaledOf(context, 220) ? 0 : 14;
      return Container(
        padding: EdgeInsets.fromLTRB(pad, 10, pad, 12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.45,
          ),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: theme.dividerColor, width: 0.8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 4,
              children: <Widget>[
                Text('本次付款', style: theme.textTheme.titleMedium),
                // 极窄（108）时图标会把按钮撑爆（F18-4 同款）⇒ 只留文字
                _fullPaymentButton(
                  theme,
                  compact: constraints.maxWidth < scaledOf(context, 260),
                ),
              ],
            ),
            if (_invalid?.fieldErrors[PurchaseField.payments] !=
                null) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                _invalid!.fieldErrors[PurchaseField.payments]!,
                style: TextStyle(color: theme.colorScheme.error, height: 1.6),
              ),
            ],
            if (_accounts.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '还没有资金账户，先到「账户」页新建一个再付款；'
                  '在那之前只能全赊（需选供应商）。',
                  style: TextStyle(height: 1.6, color: AppColors.warningOrange),
                ),
              )
            else ...<Widget>[
              const SizedBox(height: 8),
              for (int i = 0; i < _pays.length; i++)
                _PayCard(
                  key: ValueKey<int>(i),
                  pay: _pays[i],
                  accounts: _accounts,
                  balances: _balances,
                  index: i,
                  errors:
                      _invalid == null || i >= _invalid!.paymentErrors.length
                      ? null
                      : _invalid!.paymentErrors[i],
                  enabled: !_saving,
                  onAccountChanged: (Account? account) => setState(() {
                    _pays[i].account = account;
                    _refreshErrors();
                  }),
                  onChanged: () => setState(_refreshErrors),
                  onRemove: _pays.length > 1 ? () => _removePayment(i) : null,
                ),
              // 多付告知（§AY·四，与销售同构）：橙色内联、不拦提交
              if (_draft.overpayNotice != null) ...<Widget>[
                const SizedBox(height: 4),
                _overpayLine(theme, _draft.overpayNotice!),
              ],
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _saving ? null : _addPayment,
                  icon: const Icon(Icons.add),
                  label: const Text('添加账户'),
                ),
              ),
            ],
            // 灰字说明放区块最末（与销售页 1:1）
            const SizedBox(height: 2),
            Text(
              '留空 = 全部赊账；有供应商时欠款记到名下。',
              key: const Key('purchase-payment-hint'),
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
          ],
        ),
      );
    },
  );

  /// 「全款」按钮（销售页同款）：浅底 + 图标，看得出能点。
  ///
  /// [compact] = 极窄时**去掉图标** —— 图标 + 两个汉字在 108 px 里会溢出 5.6 px。
  Widget _fullPaymentButton(ThemeData theme, {required bool compact}) {
    final ButtonStyle style = TextButton.styleFrom(
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      foregroundColor: theme.colorScheme.primary,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      minimumSize: const Size(0, 44),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    );
    void onPressed() => _fillFullPayment();
    if (compact) {
      return TextButton(
        onPressed: (_saving || _accounts.isEmpty) ? null : onPressed,
        style: style,
        child: const Text('全款'),
      );
    }
    return TextButton.icon(
      onPressed: (_saving || _accounts.isEmpty) ? null : onPressed,
      style: style,
      icon: const Icon(Icons.price_check, size: 18),
      label: const Text('全款'),
    );
  }

  /// 多付告知行（橙色）—— 与「错误红」区分：它**不拦人**。
  /// 文案来自 core（`PurchaseDraft.overpayNotice`），这里只摆放。
  Widget _overpayLine(ThemeData theme, String text) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      const Icon(Icons.info_outline, color: AppColors.warningOrange, size: 18),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          text,
          style: const TextStyle(height: 1.6, color: AppColors.warningOrange),
        ),
      ),
    ],
  );

  /// 备注框。
  ///
  /// ⚠️ `onChanged` 只为**触发重建**：返回拦截（M09）的 `canPop` 在 build 时求值，
  /// 备注变了不重建的话，「只填备注 + 按返回」仍会直接走掉（M11）。
  Widget _remarkField() => TextField(
    controller: _remark,
    focusNode: _remarkFocus,
    enabled: !_saving,
    maxLines: 2,
    onChanged: (_) => setState(() {}),
    decoration: const InputDecoration(
      labelText: '备注（可选）',
      border: OutlineInputBorder(),
    ),
  );

  /// 手机端的动作条：白底 + 上边框，永远在屏幕（或键盘）上方。
  /// （与销售页同款：真机上「保存被键盘挡住」= 开不了单，必须钉住。）
  Widget _stickyActions(ThemeData theme) => Material(
    color: theme.colorScheme.surface,
    elevation: 8,
    child: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: _actions(theme),
      ),
    ),
  );

  /// ⚠️ M13（2026-10-08）：用 `Wrap` 而不是 `Row` —— 小屏 + 超大字号下
  /// 「取消 + 保存（文案可能很长）」会横向溢出，**保存按钮越出屏幕**（点不到）。
  /// `Wrap` 放不下就换行；`spacing` 取代原来的 `SizedBox`。
  Widget _actions(ThemeData theme) => Wrap(
    alignment: WrapAlignment.end,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: 16,
    runSpacing: 8,
    children: <Widget>[
      TextButton(
        onPressed: _saving ? null : _cancel,
        // #37①：手机壳没有键盘 ⇒ 不显示快捷键后缀（判据 = AppShell.mobileShell）
        child: Text('取消${widget.mobileShell ? '' : ' (Esc)'}'),
      ),
      FilledButton.icon(
        // ⚠️ **稳定 Key**：按钮文案会随「有没有找回」变（§AY·四），
        // 测试**不要**按文案找它 —— 按 Key 找。
        key: const Key('purchase-save'),
        onPressed: _saving ? null : _save,
        icon: _saving
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.save_outlined),
        // §AY·四（与销售同构）：**按钮文字是用户动作的最终确认**。
        // 文案由 core 给（`PurchaseDraft.saveActionLabel`），这里只取值。
        label: Text(
          _saving
              ? '保存中…'
              : '${_draft.saveActionLabel()}${widget.mobileShell ? '' : ' (Ctrl+S)'}',
        ),
      ),
    ],
  );
}

/// 一行明细的摆放。控制器由页面持有，本组件**无状态**。
class _LineCard extends StatelessWidget {
  const _LineCard({
    super.key,
    required this.row,
    required this.index,
    required this.errors,
    required this.enabled,
    required this.allowTypedName,
    required this.products,
    required this.onPickedProduct,
    required this.onPickProduct,
    required this.onCreateRequested,
    required this.onChanged,
    required this.onRemove,
  });

  final _RowCtl row;
  final int index;
  final Map<PurchaseLineField, String>? errors;
  final bool enabled;

  /// 能不能**手打商品名**（② 无缝建档）= `widget.sink.canCreateProducts`。
  /// 手机队列出口建不了主数据 ⇒ 保持原来的「点此选商品」单元格。
  final bool allowTypedName;

  /// 自动补全的候选池（页面进页取一次；**不是**每次按键查库）
  final List<Product> products;

  /// 选中候选：页面负责绑定商品 + 覆盖确认。
  /// `typedBefore` 是**选中之前**输入框里的字（不能读 controller —— 已被改成候选名）。
  final void Function(Product product, {required String typedBefore})
  onPickedProduct;
  final VoidCallback onPickProduct;

  /// 回车且名字在库里找不到 ⇒ 页面问「要不要现在建档」
  final ValueChanged<String> onCreateRequested;
  final VoidCallback onChanged;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) => LineCard(
    keyPrefix: 'purchase',
    row: row,
    index: index,
    errors: LineCardErrors(
      product: errors?[PurchaseLineField.product],
      quantity: errors?[PurchaseLineField.quantity],
      price: errors?[PurchaseLineField.unitPrice],
      unit: errors?[PurchaseLineField.entryUnit],
    ),
    enabled: enabled,
    allowTypedName: allowTypedName,
    forPurchase: true,
    showStockHint: false,
    products: products,
    onPickedProduct: onPickedProduct,
    onPickProduct: onPickProduct,
    onCreateRequested: onCreateRequested,
    onChanged: onChanged,
    onRemove: onRemove,
  );
}

/// 一条立即付款的摆放。控制器由页面持有。
class _PayCard extends StatelessWidget {
  const _PayCard({
    super.key,
    required this.pay,
    required this.accounts,
    this.balances = const <String, int>{},
    required this.index,
    required this.errors,
    required this.enabled,
    required this.onAccountChanged,
    required this.onChanged,
    required this.onRemove,
  });

  final _PayCtl pay;
  final List<Account> accounts;

  /// 账户当前余额（`id -> 分`）。空 = 拿不到（手机离线）⇒ 不提示，不报错。
  final Map<String, int> balances;
  final int index;
  final Map<PurchasePaymentField, String>? errors;
  final bool enabled;
  final ValueChanged<Account?> onAccountChanged;
  final VoidCallback onChanged;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    // 2026-12-03（用户裁定 A+B）：**余额不足只提示、不拦保存**。
    // 个体工商户会用微信零钱/私人卡垫付，硬拦会挡正常记账。
    final int? balance = pay.account == null ? null : balances[pay.account!.id];
    final int? payCents = Money.tryParseYuan(pay.amount.text.trim());
    final String? warn = (balance == null || payCents == null)
        ? null
        : accountBalanceWarning(
            accountName: pay.account!.name,
            balanceCents: balance,
            payCents: payCents,
          );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (warn != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                warn,
                key: Key('purchase-balance-warning-$index'),
                style: const TextStyle(
                  height: 1.6,
                  color: AppColors.warningOrange,
                ),
              ),
            ),
          Row(
            children: <Widget>[
              Expanded(
                flex: 3,
                // 用**完全受控**的 DropdownButton 而不是 DropdownButtonFormField：
                // ① 后者的 `value:` 已废弃、`initialValue:` 只在首帧生效 ——
                //    而本页用 ValueKey 复用卡片（删行 / 清空后下标会挪），FormField
                //    的内部状态会跟控制器错位，显示一个已不存在的选择；
                // ② 控制器（`pay.account`）是真相，受控组件才与「控制器为真相」一致。
                child: InputDecorator(
                  decoration: InputDecoration(
                    labelText: '账户 *',
                    isDense: true,
                    border: const OutlineInputBorder(),
                    errorText: errors?[PurchasePaymentField.account],
                  ),
                  child: DropdownButton<Account>(
                    value: pay.account,
                    focusNode: pay.accountFocus,
                    isDense: true,
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    items: <DropdownMenuItem<Account>>[
                      for (final Account account in accounts)
                        DropdownMenuItem<Account>(
                          value: account,
                          child: Text(
                            account.name,
                            style: const TextStyle(height: 1.6),
                          ),
                        ),
                      // 2026-12-02（用户裁定 ②）：末尾给「+ 添加新账户」入口，
                      // 点击只弹说明（新建走「账户」页），不在本页写主数据。
                      DropdownMenuItem<Account>(
                        value: addAccountSentinel,
                        child: Text(
                          '+ 添加新账户',
                          style: TextStyle(
                            height: 1.6,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ),
                    ],
                    onChanged: enabled
                        ? (Account? value) {
                            if (value != addAccountSentinel) {
                              onAccountChanged(value);
                              return;
                            }
                            showAddAccountHint(
                              context,
                              hasDraft:
                                  accounts.isNotEmpty ||
                                  pay.amount.text.trim().isNotEmpty,
                            );
                          }
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: TextField(
                  key: const Key('purchase-pay-amount'),
                  controller: pay.amount,
                  focusNode: pay.amountFocus,
                  enabled: enabled,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  textInputAction: TextInputAction.next,
                  onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                  onChanged: (_) => onChanged(),
                  decoration: InputDecoration(
                    labelText: '金额（元）',
                    isDense: true,
                    // 与左边「账户」框同款描边（与销售页 1:1）
                    border: const OutlineInputBorder(),
                    errorText: errors?[PurchasePaymentField.amount],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (onRemove != null)
                IconButton(
                  tooltip: '删除这一笔',
                  onPressed: onRemove,
                  icon: const Icon(Icons.delete_outline),
                )
              else
                const SizedBox(width: 48),
            ],
          ),
        ],
      ),
    );
  }
}

/// 供应商选择器（搜索 + 最小新建）。
///
/// 空查询列出全部启用中的供应商；搜索按名称过滤（客户端过滤，量级足够）。
class _PartyPickerSheet extends StatefulWidget {
  const _PartyPickerSheet({
    required this.service,
    this.canCreate = false,
    this.partySink,
  });

  final PurchaseService service;

  /// 本机能不能建供应商（`MasterDataPolicy.canCreateParties`）。
  final bool canCreate;

  /// **手机队列出口**（`null` = 桌面 / 未装配 ⇒ 走 `service.createSupplier`）。
  ///
  /// 手机上的 `service` 建在**镜像**上，直写不入队 ⇒ 到不了电脑（2026-10-20
  /// 放开手机往来方建档时补的，§CV·七十七）。
  final QueuePartySink? partySink;

  @override
  State<_PartyPickerSheet> createState() => _PartyPickerSheetState();
}

class _PartyPickerSheetState extends State<_PartyPickerSheet> {
  final TextEditingController _query = TextEditingController();

  /// #40①：名称框失焦时查同名（**不在 `onChanged` 查** —— 每敲一个字查一次库
  /// 再 `setState`，中老年用户打字慢，会一直闪；`docs/reply.md` 2026-10-18）
  final FocusNode _nameFocus = FocusNode();
  String? _sameNameHint;

  late List<Party> _items = widget.service.activeSuppliers();
  String? _newNameError;
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    _nameFocus.addListener(_onNameFocusChanged);
  }

  @override
  void dispose() {
    _nameFocus.removeListener(_onNameFocusChanged);
    _nameFocus.dispose();
    _query.dispose();
    super.dispose();
  }

  void _onNameFocusChanged() {
    if (_nameFocus.hasFocus) return;
    final String name = _query.text.trim();
    final Party? existing = name.isEmpty
        ? null
        : widget.service.findPartyByNameIncludingInactive(name);
    final String? hint = partySameNameHint(
      existing,
      adding: const <PartyRole>[PartyRole.supplier],
    );
    if (hint != _sameNameHint) setState(() => _sameNameHint = hint);
  }

  void _search(String text) {
    final String q = text.trim();
    setState(() {
      // ⚠️ 不能 `activeSuppliers()..removeWhere(...)` —— DAO 返回的是**定长列表**
      // （sqlite3 的结果行不是 growable），removeWhere 直接抛
      // `Cannot remove from a fixed-length list`，而且 onChanged 里每敲一个字崩一次。
      // 用 where().toList() 生成新列表，不碰原对象。
      _items = widget.service
          .activeSuppliers()
          .where((Party party) => q.isEmpty || party.name.contains(q))
          .toList();
    });
  }

  Future<void> _create() async {
    // 本机不能建 ⇒ 保留入口、点击后引导
    if (!widget.canCreate) {
      await showMobileGuideDialog(context, MobileGuideTopic.newParty);
      return;
    }
    // 搜索框里已有的文字就是供应商名称（少一步复制粘贴）；空名必须拦 ——
    // 「名称必填」是 P-7 的约定，默默造一个「供应商」会让列表长出垃圾数据。
    final String name = _query.text.trim();
    setState(() => _creating = true);
    try {
      final PartyMutation mutation = widget.partySink == null
          ? widget.service.createSupplier(name)
          : widget.partySink!.createFull(
              name: name,
              roles: const <PartyRole>[PartyRole.supplier],
            );
      if (!mounted) return;
      Navigator.of(context).pop(mutation);
    } on StateError {
      if (!mounted) return;
      setState(() {
        _newNameError = '请先在上面输入供应商名称';
        _creating = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('选择供应商', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          TextField(
            key: const Key('picker-search'),
            controller: _query,
            focusNode: _nameFocus,
            autofocus: true,
            onChanged: _search,
            onSubmitted: _search,
            decoration: InputDecoration(
              labelText: '搜索 / 输入新供应商名称',
              border: const OutlineInputBorder(),
              isDense: true,
              errorText: _newNameError,
            ),
          ),
          // #40① 内联提醒（不拦人）：说清「保存后会发生什么」
          if (_sameNameHint != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _sameNameHint!,
                key: const Key('party-same-name-hint'),
                style: const TextStyle(
                  height: 1.6,
                  color: AppColors.warningOrange,
                ),
              ),
            ),
          const SizedBox(height: 8),
          // 2026-10-22（§CV·八十一 批 2 第 8 条）：**空态要有出路**。
          // 原来搜不到就一片空白，用户不知道是「没有」还是「卡了」；
          // 供应商与商品不同（可以现场建），所以直接告诉他下一步。
          if (_items.isEmpty && _query.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                '没有这个供应商。点下面的「新建供应商」把他建进来 —— 建完就能直接选。',
                key: const Key('supplier-picker-empty'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  height: 1.6,
                  color: Theme.of(context).textTheme.bodySmall?.color,
                ),
              ),
            ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: _items.length,
              itemBuilder: (BuildContext context, int index) => ListTile(
                dense: true,
                title: Text(
                  _items[index].name,
                  style: const TextStyle(height: 1.6),
                ),
                subtitle: _items[index].phone == null
                    ? null
                    : Text(_items[index].phone!),
                // 选中已有供应商 = 什么都没改 ⇒ `existing`
                onTap: () => Navigator.of(context).pop(
                  PartyMutation(
                    party: _items[index],
                    action: PartyMutationAction.existing,
                  ),
                ),
              ),
            ),
          ),
          FilledButton.tonalIcon(
            onPressed: _creating ? null : _create,
            icon: const Icon(Icons.person_add_alt),
            label: const Text('新建供应商（用上面的名称）'),
          ),
        ],
      ),
    ),
  );
}

/// 商品选择器：搜索 + 最近使用 + 「＋新建商品」（复用商品建档对话框）。
class _ProductPickerSheet extends StatefulWidget {
  const _ProductPickerSheet({
    required this.service,
    required this.recentProducts,
    required this.sink,
    this.canCreate = false,
    // #31：手机壳才显示「当前库存」框（桌面期初有独立入口）
    this.allowOpeningStock = false,
  });

  final ProductService service;

  /// 空查询时展示的「最近采购」列表 —— 由页面查好传入
  /// （查询在 `PurchaseService` 上，本组件只拿 `ProductService` 做搜索与新建）。
  final List<Product> recentProducts;

  /// 本机能不能建商品（`MasterDataPolicy.canCreateProducts`）。
  final bool canCreate;

  /// 建档 / 编辑的**提交出口**（桌面落库 / 手机乐观写 + 入队）。
  final MasterDataSink sink;

  /// **#31（2026-10-16 裁定甲）**：`true` =「新建商品」对话框显示可选的
  /// 「当前库存」框（手机壳）。桌面期初有独立入口 ⇒ 恒 false。
  final bool allowOpeningStock;

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  final TextEditingController _query = TextEditingController();
  late List<Product> _items = List<Product>.of(widget.recentProducts);
  bool _searched = false;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _search(String text) {
    final String q = text.trim();
    setState(() {
      _searched = q.isNotEmpty;
      _items = q.isEmpty
          ? List<Product>.of(widget.recentProducts)
          : widget.service.list(query: q, limit: 50);
    });
  }

  Future<void> _createProduct() async {
    // 本机不能建 ⇒ 保留入口、点击后引导
    if (!widget.canCreate) {
      await showMobileGuideDialog(context, MobileGuideTopic.newProduct);
      return;
    }
    // 复用商品建档对话框（§X P-4：搜不到就建，不打断录入）
    final Product? created = await showProductFormDialog(
      context,
      service: widget.service,
      sink: widget.sink,
      // #31：手机建档带可选期初（堵「不能填库存 ⇒ 超卖」，A1 验收发现）
      allowOpeningStock: widget.allowOpeningStock,
    );
    if (created == null || !mounted) return;
    Navigator.of(context).pop(created);
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        // C3·真机反馈 ④：键盘补偿（客户 picker 既有模式，商品 picker 此前漏了）
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text('选择商品', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          TextField(
            key: const Key('picker-search'),
            controller: _query,
            autofocus: true,
            onChanged: _search,
            onSubmitted: _search,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(
              labelText: '商品名 / 编码 / 条码（可扫码）',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            _searched ? '搜索结果' : '最近采购',
            style: TextStyle(
              height: 1.6,
              color: Theme.of(context).textTheme.bodySmall?.color,
            ),
          ),
          Flexible(
            child: _items.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      !widget.canCreate
                          ? mirrorEmptyMessage('商品列表')
                          : _searched
                          ? '没有匹配的商品，可以点下面新建。'
                          : '还没有采购记录，直接搜索或新建。',
                      textAlign: TextAlign.center,
                      style: const TextStyle(height: 1.6),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int index) => ListTile(
                      dense: true,
                      title: Text(
                        _items[index].name,
                        style: const TextStyle(height: 1.6),
                      ),
                      subtitle: Text(
                        '${_items[index].code}  ·  进价 ¥${Money.format(_items[index].costPrice)}',
                      ),
                      onTap: () => Navigator.of(context).pop(_items[index]),
                    ),
                  ),
          ),
          FilledButton.tonalIcon(
            onPressed: _createProduct,
            icon: const Icon(Icons.add),
            label: const Text('新建商品'),
          ),
        ],
      ),
    ),
  );
}

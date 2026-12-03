/// 单据列表页（§AC 四 / SC-3、SC-6、§审查 2026-10-05）。
///
/// ## 三排筛选键（都可以组合）
///
/// 1. **时间**（单选）：今天 / 本周 / 本月 / 最近 30 天（默认）/ 自定义 / 全部。
///    「自定义」弹日期范围选择器；「全部」档提示「只显示最近 200 条」（SC-3）
/// 2. **类型**（**多选**，空 = 全部）：采购入库 / 店内销售 / 送货 / 销售退货 /
///    采购退货 / 收款 / 付款。⚠️ **只列已实现**的类型 —— 盘点 / 调拨 v1 不做，
///    摆出来点了没数据会让用户以为「软件坏了」
/// 3. **状态**（**多选**，空 = 不限）：未结清 / 已作废 / 待签收。
///    「未结清」= 金额 − 已核销 − 退货冲减 > 0（与详情页「未收」同一口径）
///
/// - **SC-6**：对方名列（`listDocuments` JOIN parties）；散客/散采显示文字而非空白
/// - 行**整行可点 = 打开详情**（1a 起；复制单号已挪到详情页右上角）
/// - **派生单据**（自动生成的收付款单、拒收产生的整单退货单）默认不进列表；
///   用户明确按这些类目筛时才放开 —— 见 `DocumentDao._summaries`
library;

import 'dart:async';
import 'dart:isolate' show Isolate;

import 'package:flutter/material.dart';
import 'app_colors.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'document_detail_page.dart';
import 'export_button.dart';
import 'page_width.dart';
import 'snapshot_cache.dart';
import 'list_scaffold.dart';
import 'card_rows_sliver.dart';
import 'wide_table.dart';
import 'scaled.dart';

/// 时间范围档位
enum _TimeRange {
  today('今天'),
  thisWeek('本周'),
  thisMonth('本月'),
  last30('最近 30 天'),
  custom('自定义'),
  all('全部');

  const _TimeRange(this.label);
  final String label;
}

/// 单据列表页。
/// 单据页一次查询的结果（工作 isolate 的返回值，纯数据）。
/// [items]：单据 id → 商品摘要（`苹果 ×10、可乐 ×3`）。
///
/// 2026-11-25（用户）：列表行要能看出「这张单卖了什么」——只显示金额与对方，
/// 找单时还得一张张点进去。
///
/// 成本（真实压测库 26 万单 / 291 行明细，热态实测）：逐个 `linesOf` + 名字映射
/// + 拼串 **p50 4.0 ms**（200 张单）；商品名一次取全 300 件 8 ms。
/// ⇒ 不需要动 core 加批量 API，也不必退成"只给首行商品"。
typedef DocumentsSnapshot = ({
  int total,
  List<DocumentSummary> rows,
  Map<String, String> items,
});

/// 在**工作 isolate** 里查单据列表 + 总数（只读连接 + 单只读事务）。
///
/// 为什么要挪：冷盘实测 `list_documents` 485 ms + `doc_count` 377 ms（台账 §一百一十三），
/// 而且这两个数在 26 万单的库上是**每次切进页面**都要付的。同步跑会把整窗按住。
Future<DocumentsSnapshot> loadDocumentsSnapshot({
  required String dbPath,
  required Set<DocType> types,
  required Set<DocumentStatusView> statusViews,
  required int? sinceMillis,
  required int? untilMillis,
  required bool includeDerived,
  required bool rootsOnly,
  required String? query,
  required int limit,
}) => Isolate.run(
  () => loadDocumentsSnapshotSync(
    dbPath: dbPath,
    types: types,
    statusViews: statusViews,
    sinceMillis: sinceMillis,
    untilMillis: untilMillis,
    includeDerived: includeDerived,
    rootsOnly: rootsOnly,
    query: query,
    limit: limit,
  ),
);

/// 一张单的**商品摘要**（列表行用）：`苹果 ×10、可乐 ×3`。
///
/// 规则（用户 2026-11-25）：
/// - 最多列 **3 行商品**，再多写「等 N 项」—— 行只有一行位置，列全就折行了；
/// - 商品被删（名字查不到）写「已删商品」，**不写空**（空会让人以为这行没录商品）；
/// - 一行都没有 ⇒ 返回空串（调用方整行不渲染）。
String summarizeDocumentLines(
  List<DocumentLine> lines,
  Map<String, String> productNames,
) {
  if (lines.isEmpty) return '';
  const int maxShown = 3;
  final List<String> parts = <String>[
    for (final DocumentLine line in lines.take(maxShown))
      '${productNames[line.productId] ?? '已删商品'} ×${line.quantity}',
  ];
  final String head = parts.join('、');
  if (lines.length <= maxShown) return head;
  return '$head 等 ${lines.length} 项';
}

/// 表格用的短日期：`2026-12-01` → `12-01`（2026-12-03）。
///
/// 为什么砍年份：720 px 临界点上「2026-12-01」那一格只有 ~70 px，会被截成
/// `2026-1…`；而年份在**单号**里（`CG20261201-001`）和**期间筛选**里都有，
/// 表格里重复一遍不值得。不是 `yyyy-MM-dd` 形态（带时分等）⇒ 原样返回。
String tableDateText(String formatted) {
  // ⚠️ 不只认 `yyyy-MM-dd`：盘点 / 退货 / 收付款单的 `occurred_at` 是**精确时刻**，
  // `formatOccurredAt` 会返回 `2026-12-01 09:25` —— 早先只匹配纯日期，这类行
  // 就原样吐回完整字符串，在 720 下被截成 `2026-12-...`，和别的行混排（真机截图）。
  // 现在：**有日期就取 MM-DD**，后面跟时间也不影响。
  final RegExpMatch? m = RegExp(
    r'^\d{4}-(\d{2}-\d{2})(?:[ T].*)?$',
  ).firstMatch(formatted);
  return m == null ? formatted : m.group(1)!;
}

/// 表格里那一列商品摘要的**最终文案**：`牛奶 ×54 等 2 件`。
///
/// - 只有 1 种 ⇒ 只写 `牛奶 ×54`；
/// - 多于 1 种 ⇒ 追加 `等 N 件`，N = **另外还有几种**（用户 2026-12-03 的例子
///   「牛奶 x54 等 3 件」就是这个读法）；
/// - 摘要为空（收付款单没有明细）⇒ 空串（格子照样占位，只是没有字）。
String tableItemsText(String summary) {
  final ({String name, int quantity, int kinds}) parsed = parseItemSummary(
    summary,
  );
  if (parsed.name.isEmpty || parsed.kinds <= 0) return '';
  final String head = parsed.quantity > 0
      ? '${parsed.name} ×${parsed.quantity}'
      : parsed.name;
  if (parsed.kinds <= 1) return head;
  // 2026-12-03 用户裁定：量词用「项」、数字用**总种类数** ——
  // 「牛奶 ×54 等 2 项」= 这张单一共 2 项货，老板一眼看懂，不会误解成"还有 2 项没写"。
  return '$head 等 ${parsed.kinds} 项';
}

/// **宽屏表格用的一行商品摘要**：第一个商品 + 种类数（2026-12-03）。
///
/// ## 为什么还要一个函数
///
/// 卡片版的 [summarizeDocumentLines] 是**多商品长串**（`苹果 ×10、可乐 ×3 等 4 项`），
/// 放进表格一列会换行/被截断。表格只要「第一个商品 + 还有几种」。
///
/// **不重新查库**：入参就是卡片用的那份摘要（同一次 `linesSummaryMany` 批量结果），
/// 这里只做字符串归一 —— 所以没有第二套 SQL、也不会出现两处数字不一致。
///
/// 解析约定（与 [summarizeDocumentLines] 的输出逐字对应）：
/// - 每项是 `名称 ×数量`，项之间用 `、` 分隔；
/// - 超过 3 项时结尾追加 `等 N 项`（N = **总项数**）。
///
/// ⚠️ 用 `^(.+?) ×\d+` 非贪婪匹配，是为了容忍**商品名里带`、`**（如「盐、糖」）——
/// 按 `、` 直接 split 会把名字切坏。
({String name, int quantity, int kinds}) parseItemSummary(String summary) {
  if (summary.trim().isEmpty) {
    return (name: '', quantity: 0, kinds: 0);
  }
  final RegExpMatch? first = RegExp(r'^(.+?) ×(\d+)').firstMatch(summary);
  final String name = first?.group(1) ?? summary;
  final int quantity = int.tryParse(first?.group(2) ?? '') ?? 0;
  // 已展示的项数（` ×数量` 出现的次数）与「等 N 项」里的 N，取大的那个
  int kinds = RegExp(r' ×\d+').allMatches(summary).length;
  final RegExpMatch? tail = RegExp(r'等 (\d+) 项$').firstMatch(summary);
  if (tail != null) {
    final int total = int.tryParse(tail.group(1)!) ?? kinds;
    if (total > kinds) kinds = total;
  }
  return (name: name, quantity: quantity, kinds: kinds);
}

/// [loadDocumentsSnapshot] 的同步实体（也直接给「没有库路径」的兜底路径用）。
DocumentsSnapshot loadDocumentsSnapshotSync({
  required String dbPath,
  required Set<DocType> types,
  required Set<DocumentStatusView> statusViews,
  required int? sinceMillis,
  required int? untilMillis,
  required bool includeDerived,
  required bool rootsOnly,
  required String? query,
  required int limit,
}) {
  final Db db = Db.openReadOnly(dbPath);
  try {
    final DocumentDao dao = DocumentDao(db);
    // **一个只读事务**：计数与列表读的是同一个快照（否则「共 N 条」与实际行数对不上）
    return db.readTransaction(() {
      final int total = dao.countDocuments(
        types: types,
        statusViews: statusViews,
        sinceMillis: sinceMillis,
        untilMillis: untilMillis,
        includeDerived: includeDerived,
        query: query,
        rootsOnly: rootsOnly,
      );
      final List<DocumentSummary> rows = dao.listDocuments(
        types: types,
        statusViews: statusViews,
        sinceMillis: sinceMillis,
        untilMillis: untilMillis,
        limit: limit,
        includeDerived: includeDerived,
        rootsOnly: rootsOnly,
        query: query,
      );
      // 商品名：一次取全（与库存导出同一个 API）。库里商品几百件量级，
      // 一次取全比拼 200 次单查便宜（实测 300 件 8 ms）。
      final Map<String, String> names = <String, String>{
        for (final Product product in ProductDao(db).findAllForExport())
          product.id: product.name,
      };
      final Map<String, String> items = <String, String>{
        for (final DocumentSummary row in rows)
          row.document.id: summarizeDocumentLines(
            dao.linesOf(row.document.id),
            names,
          ),
      };
      return (total: total, rows: rows, items: items);
    });
  } finally {
    db.close();
  }
}

/// 单据列表切表格的最小宽度（与开单页 `kLineTableMinWidth` 同值，两处都改才一致）
const double kDocumentsTableMinWidth = 720;

class DocumentsPage extends StatefulWidget {
  const DocumentsPage({
    super.key,
    required this.dao,
    this.dbPath,
    this.remoteVersion = 0,
    this.exports,
    this.settlements,
    this.deliveries,
    this.products,
    this.returnService,
    this.onStorageFailure,
  });

  /// **主机落库版本号**（2026-11-01 真机）：手机推上来一张单，主机这边
  /// 已经落库、库存都变了，但这页的查询结果**缓存在 State 里**（性能裁定：
  /// 26 万单上每次 build 重查 ≈227 ms），父级 `setState` 不会让它重查。
  /// ⇒ 壳把这个数字传下来，变了就**只重查**（不动筛选、不动滚动位置）。
  final int remoteVersion;

  final DocumentDao dao;

  /// **库文件路径**（2026-11-20，乙）：给了它 ⇒ 首屏查询进工作 isolate；
  /// `null` ⇒ 同步（内存库 / 单跑测试）。
  ///
  /// ⚠️ 只有**首屏 / 宿主落库后的重查**走 isolate；改筛选与搜索仍是同步的
  /// （`_applyFilters`）—— 那是交互路径，必须与筛选状态在同一个 `setState`
  /// 里落地，异步化会让「新筛选 + 旧结果」闪一帧。
  final String? dbPath;

  /// 导出服务（`null` = 不显示导出按钮，与其他可选服务同款判定）
  final ExportSink? exports;

  /// 核销服务（`null` = 行不可点进详情 —— 与其他可选服务同款判定）
  final SettlementService? settlements;

  /// 送货服务（详情页的 **[签收]** 按钮用；`null` = 签收入口不可用）
  final DeliveryService? deliveries;

  /// 商品服务（详情页的明细行显示商品名）
  final ProductService? products;

  /// 退货服务（详情页的 **[退货]** / **[客户拒收]** 入口；§BI R2）
  final ReturnService? returnService;

  /// **#43（2026-10-16）**：详情链路保存失败的原始异常出口（透传给
  /// 详情页 / 退货页 / 记账对话框 —— M15 两通道）。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  @override
  State<DocumentsPage> createState() => _DocumentsPageState();
}

class _DocumentsPageState extends State<DocumentsPage> {
  _TimeRange _range = _TimeRange.last30;

  /// 自定义时间范围（只在 `_range == _TimeRange.custom` 且选过之后有效）
  DateTimeRange? _customRange;

  /// 搜索词（#26 批 2）—— **输入即筛**；空串 = 不筛。
  ///
  /// 匹配四路：本单号 / 对方名 / 子单号 / 明细里的商品名（全在 core 的
  /// `DocumentDao._summaries` 里，本页只负责把词传下去）。
  String _query = '';

  /// 非空 = 搜索时**自动把时间范围切成了「全部」**，用它显示说明行。
  ///
  /// 为什么要自动切：默认档是「最近 30 天」，搜三个月前的单会**一条都搜不到**，
  /// 用户会以为单丢了。为什么不静默切：静默跨范围 = UI 撒谎（显示的范围
  /// 与实际过滤不一致）⇒ 必须**说出来**。用户手动点时间档时清掉它 —— 那是他自己的选择。
  _TimeRange? _autoSwitchedFrom;

  final TextEditingController _searchController = TextEditingController();

  /// **查询结果缓存**（2026-10-28，性能实测后改）。
  ///
  /// 从前 `countDocuments` + `listDocuments` 直接写在 `build()` 里 —— 任何一次
  /// 重建（切页、父级 setState、字号/主题变化）都要重跑一遍。26 万单的库上
  /// 实测 **≈227 ms/次**（计数 64 + 列表 159），而 `build()` 一次切页会跑不止一次。
  ///
  /// 现在：只在**筛选条件变化**时重查，`_applyFilters` 是唯一入口。
  /// ⚠️ 新增筛选条件时**必须**走 `_applyFilters`，否则界面会显示旧数据（比慢更糟）。
  int _total = 0;
  List<DocumentSummary> _rows = const <DocumentSummary>[];

  /// 单据 id → 商品摘要（2026-11-25）。与 [_rows] 同一次查询带出，不另查。
  Map<String, String> _items = const <String, String>{};

  /// 首屏载入中（乙）。`true` 时 `_rows` 还是空的，别把它画成「没有单据」。
  bool _loading = false;

  /// isolate 抛出来的错误。
  Object? _loadError;

  /// 过期结果守卫（换库 / 重连 / 用户改筛选都会 ++）。
  int _generation = 0;

  /// 是否已经有一份可画的快照（甲：上次的结果；`_rows` 可能合法为空，所以不用它判空）。
  bool _hasSnapshot = false;

  /// 命中了上次的快照、正在后台重算（甲，2026-11-21）—— 必须说出来。
  bool _refreshing = false;

  /// 快照键 = **库路径 + 完整筛选签名**（评审写死的边界）。
  ///
  /// 为什么不能只用库路径：切页会把 State 扔掉、筛选回默认；若拿一份「别的筛选」
  /// 的快照来画，用户会看到「筛选是默认、行却是上次那个筛选的结果」——
  /// 那比多等 0.3 s 糟得多。
  String? get _snapshotKey {
    final String? path = widget.dbPath;
    if (path == null) return null;
    final List<String> types = _types.map((DocType t) => t.name).toList()
      ..sort();
    final List<String> views =
        _statusViews.map((DocumentStatusView v) => v.name).toList()..sort();
    return 'documents:$path|${types.join(',')}|${views.join(',')}'
        '|${_range.name}|${_customRange ?? ''}|$_query';
  }

  /// 查一次并写进缓存（**不** setState —— 由调用方决定要不要刷）。
  void _loadInto() {
    final String query = _query.trim();
    final bool hasQuery = query.isNotEmpty;
    _total = widget.dao.countDocuments(
      types: _types,
      statusViews: _statusViews,
      sinceMillis: _sinceMillis,
      untilMillis: _untilMillis,
      includeDerived: _includeDerived,
      query: hasQuery ? query : null,
      rootsOnly: !_includeDerived,
    );
    _rows = widget.dao.listDocuments(
      types: _types,
      statusViews: _statusViews,
      sinceMillis: _sinceMillis,
      untilMillis: _untilMillis,
      limit: 200,
      includeDerived: _includeDerived,
      rootsOnly: !_includeDerived,
      query: hasQuery ? query : null,
    );
    // 摘要：与列表同一次装载算好（无 dbPath 的兜底路径 —— 桌面壳一般都有 dbPath，
    // 走 isolate 那趟；这里只是手机壳 / 无路径时的一致性）。
    // 没有商品服务就拿不到名字 ⇒ 宁可不显示摘要，也不要把每行都写成「已删商品」。
    final ProductService? products = widget.products;
    _items = products == null
        ? const <String, String>{}
        : <String, String>{
            for (final DocumentSummary row in _rows)
              row.document.id: summarizeDocumentLines(
                widget.dao.linesOf(row.document.id),
                <String, String>{
                  for (final Product product in products.list())
                    product.id: product.name,
                },
              ),
          };
  }

  /// **改筛选 + 重查**（唯一入口）：一次 setState 里把状态和结果一起换掉，
  /// 不会闪一帧「新筛选 + 旧数据」。
  void _applyFilters(VoidCallback mutate) {
    setState(() {
      mutate();
      // 乙：还在跑的 isolate 已经带了旧筛选 ⇒ 作废它，别让旧结果盖掉新筛选
      _generation++;
      _loading = false;
      _refreshing = false;
      _loadError = null;
      _loadInto();
      _hasSnapshot = true;
    });
  }

  @override
  void initState() {
    super.initState();
    // 甲（2026-11-21）：先把上次同一筛选下的结果画出来，**但仍然会重算**
    _restoreSnapshot();
    // 首屏：build 之前查一次（不在 build 里查）
    _loadFirstScreen();
  }

  /// 甲：命中同筛选的快照就先画（见 [_snapshotKey] 的注释）。
  void _restoreSnapshot() {
    final String? key = _snapshotKey;
    if (key == null) return;
    final DocumentsSnapshot? cached = snapshotOf<DocumentsSnapshot>(key);
    if (cached == null) return;
    _total = cached.total;
    _rows = cached.rows;
    _items = cached.items;
    _hasSnapshot = true;
  }

  /// 首屏 / 换库后的重查：**有库路径就进工作 isolate**。
  void _loadFirstScreen({bool notify = false}) {
    final String? path = widget.dbPath;
    final int generation = ++_generation;
    if (path == null) {
      _loadInto();
      return;
    }
    // 有快照 ⇒ 不出载入态（表格已经在屏幕上了），只在计数行后缀「正在刷新…」
    void mark() {
      _loading = !_hasSnapshot;
      _refreshing = _hasSnapshot;
      _loadError = null;
    }

    if (notify && mounted) {
      setState(mark);
    } else {
      mark();
    }
    unawaited(_loadFirstScreenInIsolate(generation, path));
  }

  /// isolate 那一趟的收尾：**先比版本号再回写**。
  Future<void> _loadFirstScreenInIsolate(int generation, String path) async {
    final String query = _query.trim();
    try {
      final DocumentsSnapshot snapshot = await loadDocumentsSnapshot(
        dbPath: path,
        // ⚠️ 传**副本**：活着的集合之后会被 `_applyFilters` 改
        types: Set<DocType>.of(_types),
        statusViews: Set<DocumentStatusView>.of(_statusViews),
        sinceMillis: _sinceMillis,
        untilMillis: _untilMillis,
        includeDerived: _includeDerived,
        rootsOnly: !_includeDerived,
        query: query.isEmpty ? null : query,
        limit: 200,
      );
      if (!mounted || generation != _generation) return;
      final String? key = _snapshotKey;
      if (key != null) rememberSnapshot(key, snapshot);
      setState(() {
        _total = snapshot.total;
        _rows = snapshot.rows;
        _items = snapshot.items;
        _loading = false;
        _refreshing = false;
        _hasSnapshot = true;
      });
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        _loadError = error;
      });
    }
  }

  @override
  void didUpdateWidget(DocumentsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 主机落库了 ⇒ 重查（**不**重置筛选、不跳回顶部：用户可能正看着某一张）
    if (oldWidget.remoteVersion != widget.remoteVersion ||
        oldWidget.dbPath != widget.dbPath) {
      _loadFirstScreen(notify: true);
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// 搜索框变化：更新词；首次输入时把范围切到「全部」并记下原档位。
  void _onQueryChanged(String value) {
    _applyFilters(() {
      _query = value;
      if (value.trim().isNotEmpty && _range != _TimeRange.all) {
        _autoSwitchedFrom = _range;
        _range = _TimeRange.all;
      }
    });
  }

  /// 计数行文案：**说真实总数**，不说「只显示这一屏」。
  ///
  /// `listDocuments` 有 `limit: 200` —— 原来页面没有任何提示，
  /// 用户对着账会说「我这个月就 200 单」。现在把真实数说出来。
  String _countText(int total, int shown) {
    final String base = shown < total
        ? '只显示 $shown 条 / 共 $total 条'
        : '共 $total 条';
    // 甲（2026-11-21）：先用上次的结果画、后台正在重算 —— 必须说出来，
    // 否则用户以为这就是最终数字。
    return _refreshing ? '$base · 正在刷新…' : base;
  }

  /// **清空全部筛选**（用户裁定 ③ 的闭环）：搜索文字 + 三排筛选 + 自动切范围，一次清完。
  ///
  /// 搜索文字由 [ListHeader] 负责清（它顺便把 `_query` 置空），
  /// 这里只管**筛选状态本身**。
  void _clearAllFilters() {
    _applyFilters(() {
      _types.clear();
      _statusViews.clear();
      _range = _TimeRange.last30;
      _customRange = null;
      _autoSwitchedFrom = null;
    });
  }

  /// 类型筛选 —— **多选**（空 = 全部）。可同时看「送货 + 退货」。
  final Set<DocType> _types = <DocType>{};

  /// 状态视图筛选 —— **多选**（空 = 不限）：未结清 / 已作废 / 待签收。
  final Set<DocumentStatusView> _statusViews = <DocumentStatusView>{};

  /// 类型 chips 的顺序与范围（§审查 2026-10-05）。
  ///
  /// 只列**已实现**的类型：盘点 / 调拨 v1 不做，摆出来点了没数据会让用户
  /// 以为「软件坏了」（`docs/ui_principles.md` §二）。
  static const List<DocType> _typeChoices = <DocType>[
    DocType.purchase,
    DocType.sale,
    DocType.delivery,
    DocType.saleReturn,
    DocType.purchaseReturn,
    DocType.receipt,
    DocType.payment,
  ];

  /// **派生单据**的类目：自动生成的收付款单、拒收产生的整单退货单。
  /// 默认不进列表（否则「一笔生意两条记录」）；用户**明确按这些类目筛选**
  /// 时才放开 —— 否则选了「销售退货」会是一片空白。
  static const Set<DocType> _derivedCategories = <DocType>{
    DocType.receipt,
    DocType.payment,
    DocType.saleReturn,
    DocType.purchaseReturn,
  };

  bool get _includeDerived => _types.any(_derivedCategories.contains);

  /// 时间起点（毫秒）；「全部」/ 自定义但没选过 → `null`
  int? get _sinceMillis {
    final DateTime now = DateTime.now();
    final DateTime startOfToday = DateTime(now.year, now.month, now.day);
    return switch (_range) {
      _TimeRange.today => startOfToday.millisecondsSinceEpoch,
      _TimeRange.thisWeek =>
        startOfToday
            .subtract(Duration(days: now.weekday - 1))
            .millisecondsSinceEpoch,
      _TimeRange.thisMonth => DateTime(
        now.year,
        now.month,
        1,
      ).millisecondsSinceEpoch,
      _TimeRange.last30 =>
        startOfToday.subtract(const Duration(days: 30)).millisecondsSinceEpoch,
      _TimeRange.custom =>
        _customRange == null
            ? null
            : DateTime(
                _customRange!.start.year,
                _customRange!.start.month,
                _customRange!.start.day,
              ).millisecondsSinceEpoch,
      _TimeRange.all => null,
    };
  }

  /// 时间终点（毫秒，**开区间**）。只有自定义范围有上界 ——
  /// 选到 10-05 的含义是「到 10-05 当天结束」，所以传次日 00:00。
  int? get _untilMillis {
    if (_range != _TimeRange.custom || _customRange == null) return null;
    final DateTime end = _customRange!.end;
    return DateTime(
      end.year,
      end.month,
      end.day,
    ).add(const Duration(days: 1)).millisecondsSinceEpoch;
  }

  /// 选自定义范围（取消 ⇒ 保持原来的档位，不把用户丢进空列表）
  Future<void> _pickCustomRange() async {
    final DateTime now = DateTime.now();
    final DateTimeRange? picked = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 5),
      lastDate: DateTime(now.year + 1),
      initialDateRange: _customRange,
    );
    if (picked == null || !mounted) return;
    _applyFilters(() {
      _customRange = picked;
      _range = _TimeRange.custom;
      // 手选范围 ⇒ 搜索的「已切到全部」说明不再成立
      _autoSwitchedFrom = null;
    });
  }

  /// 打开单据详情（1a 起：行点击 = 看详情；**复制单号挪到详情页**）。
  ///
  /// 没接核销服务（`settlements == null`）时行不可点 —— 与其他可选服务
  /// 同款判定（「没接就是不显示 / 不响应」）。
  Future<void> _openDetail(String documentId) async {
    final SettlementService? settlements = widget.settlements;
    if (settlements == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => DocumentDetailPage(
          documentId: documentId,
          settlements: settlements,
          deliveries: widget.deliveries,
          products: widget.products,
          returnService: widget.returnService,
          onStorageFailure: widget.onStorageFailure,
        ),
      ),
    );
    // 详情里可能核销过 —— 回来重查列表（**显式重查**：查询已不在 build 里了）
    if (mounted) _applyFilters(() {});
  }

  /// 筛选行的左侧说明（「时间：」「类型：」「状态：」）。
  ///
  /// 用 `Text` 而不是 chip：它不是可点的东西 —— 做成 chip 会被误当筛选项点。
  /// 放 `Wrap` 里（不占固定宽度）⇒ 窄窗时它会自己占一行，不会把 chips 挤窄。
  Widget _filterLabel(ThemeData theme, String text) => Padding(
    padding: const EdgeInsets.only(right: 2),
    child: Text(
      '$text：',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    ),
  );

  /// 首屏的两种非正常态：**载入中** / **失败**。
  ///
  /// ⚠️ **不许用 `CircularProgressIndicator`**：无限动画会让 `pumpAndSettle`
  /// 永远等不到静止（台账 §一百一十五，概览页那次实测整包 16 条超时）。
  Widget _firstScreenStatus(ThemeData theme, {required bool loading}) {
    final Object? error = _loadError;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              loading ? Icons.hourglass_empty : Icons.error_outline,
              size: 22,
              color: loading
                  ? theme.textTheme.bodySmall?.color
                  : theme.colorScheme.error,
            ),
            const SizedBox(height: 10),
            Text(
              loading
                  ? '正在读单据…（读盘慢的话会等几秒，界面不用管它）'
                  : '读单据失败：${error.toString().split('\n').first}',
              key: Key(loading ? 'documents-loading' : 'documents-load-error'),
              textAlign: TextAlign.center,
              style: const TextStyle(height: 1.6),
            ),
            if (!loading) ...<Widget>[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('documents-reload'),
                onPressed: () => _loadFirstScreen(notify: true),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重试'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // ---- 首屏载入中 / 失败（乙，2026-11-20）----
    // 整页短路：筛选条依赖 `_rows` 算出来的东西（计数、时间说明），
    // 半截渲染会露出「共 0 条」这种假数字。
    if (_loading) return _firstScreenStatus(theme, loading: true);
    if (_loadError != null) return _firstScreenStatus(theme, loading: false);
    // ⚠️ 时间起点**只算一次**：列表与导出必须用同一个值，
    // 否则「列表显示 30 天、导出却从 30 天前那一秒算起」这类缝隙就出来了
    final int? since = _sinceMillis;
    final int? until = _untilMillis;
    final String query = _query.trim();
    final bool hasQuery = query.isNotEmpty;
    // §审查 2026-10-05：退货冲减额由 `_summaries` 一次 JOIN 带出（`returnedCents`）
    // —— 不再单独发一条批量查询
    // ⚠️ **build 里不查库**（2026-10-28）：结果来自 `_loadInto()` 的缓存，
    // 只在筛选变化时刷新（见 `_applyFilters`）。从前这两条查询写在这里，
    // 任何一次重建都要重跑 ≈227 ms。
    final int total = _total;
    final List<DocumentSummary> rows = _rows;

    // ⚠️ **列表懒加载**（2026-11-09，用户实测「切页卡 4 秒」）：
    // 从前是 `SingleChildScrollView + Column(for … 200 行)` —— 一次性 build
    // 全部卡片。现在头是 sliver、行是 `SliverList`：只有可见的几行会被 build。
    // 2026-11-25（批 B·1 续）：宽屏内容上限 1080，**滚动体仍全宽**
    // ⇒ 鼠标滚轮在左右留白上也有效（壳层 `ConstrainedBox` 那版就死在这一点，
    // 见 `page_width.dart` 头注释）。页内标题「单据」与内容同列 —— 壳层的
    // 面包屑才是全宽标题栏，这里不必再拆。
    // 2026-12-03（提案 66 阶段 1）：宽屏走**表格**，窄屏保持原来的卡片。
    // 阈值与开单三页同一个（`scaledOf(720)`），字号放大时阈值跟着放大。
    // ⚠️ 判据在 `buildList` 里算（`width` 是它的入参，此处还没有）。
    Widget buildList(double inset, double width) {
      final bool useTable = width >= scaledOf(context, kDocumentsTableMinWidth);
      return CustomScrollView(
        slivers: <Widget>[
          SliverPadding(
            padding: EdgeInsets.fromLTRB(inset, 16, inset, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  // §BH·六 B1c·补：超大字号下标题被按钮挤成竖排 ⇒ Wrap 自适应换行
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text('单据', style: theme.textTheme.titleLarge),
                      if (widget.exports != null)
                        ExportButton(
                          key: const Key('export-documents'),
                          // AF-2：说清导的是**当前筛选**，不是「这一屏 200 条」。
                          // ⚠️ 2026-10-18（#26 批 3）：屏幕上是**合并**的（一笔生意一行），
                          // 导出**不合并**（退货单单独一行）—— 不写这句，会计核对时会
                          // 以为软件导错了（`docs/reply.md` 裁定 6 甲）。
                          label: '导出当前筛选的单据（不做合并：退货单独一行）',
                          // ⚠️ **取数也交给 isolate**（2026-11-09，用户实测「导出时假死」）：
                          // 26.4 万单实测 查库 1.7 s + 拼表 2.0 s + 拼 CSV 0.6 s
                          // 全在主线程上 —— 界面冻住，连「导出中…」都画不出来。
                          // 现在主线程只传一个**作业描述**（路径 + 筛选条件，全是可发送的值），
                          // 查询 / 拼表 / 拼字节 / 写盘都在那边做完。
                          export: () => widget.exports!.write(
                            ExportTable.lazy(
                              label: '单据',
                              header: documentExportHeader,
                              job: DocumentExportJob(
                                // AF-5：导出走**独立查询**（无 200 上限），
                                // 筛选条件与列表同一份（`since` 是同一个局部变量）
                                dbPath: widget.dao.db.path!,
                                types: <String>[
                                  for (final DocType t in _types) t.wire,
                                ],
                                statusViews: <String>[
                                  for (final DocumentStatusView v
                                      in _statusViews)
                                    v.name,
                                ],
                                sinceMillis: since,
                                untilMillis: until,
                                // F10（D2 甲）：**不传** `includeDerived` —— 导出恒全量，
                                // 列表那个开关只管"屏幕上显示什么"，不该决定"带走什么"。
                                // AF-5：导出必须带**同一个搜索词**，否则
                                // 「导出当前筛选」在用户打字的那一刻就变成谎话
                                query: hasQuery ? query : null,
                              ),
                            ),
                            from: since == null
                                ? null
                                : DateTime.fromMillisecondsSinceEpoch(since),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // 搜索（#26 批 2）：一个框，四路匹配（单号 / 对方 / 子单号 / 商品名）。
                  // ⚠️ 不做防抖：本地 SQLite + 200 行上限，防抖只会制造
                  // 「我打了字但列表没动」的错觉（中老年用户会重复输入）。
                  // 批 3 第 16 条：换成共用列表头 —— 补三样东西：
                  // ① **防抖 300ms**（四路 LIKE 逐键查库，低配机器会卡）
                  // ② **真实总数**（原来 `limit: 200` 静默截断，用户以为总共 200 单）
                  // ③ **清空全部筛选**（三排筛选能叠出一片空白，用户不知道是自己筛没了）
                  ListHeader(
                    searchKey: const Key('doc-search'),
                    controller: _searchController,
                    hintText: '找单号、对方、商品名',
                    onQueryChanged: _onQueryChanged,
                    countText: _countText(total, rows.length),
                    onClearAll: _clearAllFilters,
                  ),
                  // 自动切范围的**说明**：不写这句就是静默跨范围（UI 撒谎）
                  if (hasQuery && _autoSwitchedFrom != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '已切到「全部」来找（原来只显示${_autoSwitchedFrom!.label}）。',
                        style: TextStyle(
                          height: 1.6,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ),
                  const SizedBox(height: 4),
                  Text(
                    // §审查 OBS-10：排序规则原来只写在代码里 —— 用户看到
                    // 「SK-005 排在 SH-002 前面」会以为软件乱排。说清楚就好。
                    // ⚠️ 2026-10-18（#26①）：这段话**本来就是对的**，是 SQL 没做到
                    // （按 occurred_at 排，主单是 00:00 ⇒ 同一天的派生单全压在上面）。
                    // 现在实现已对齐文案；末尾补一句解释「为什么有的行只写日期」。
                    '点一行看单据详情；收款、付款、复制单号都在详情页里。\n'
                    '最新的排在最上面：先按「单据日期」，同一天里按「录入时间」倒序'
                    '（退货、收款按记账时刻，所以带时分）。\n'
                    '退货和收款不单独占一行：折在对应的那笔生意里，行内会写「已退 N 次」。',
                    style: TextStyle(
                      height: 1.6,
                      color: theme.textTheme.bodySmall?.color,
                    ),
                  ),
                  const SizedBox(height: 12),

                  // 时间范围 chips（SC-3 + §审查 2026-10-05 的「自定义」）
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      // 2026-11-22（用户）：三排筛选只有按钮、没有一句话说明，
                      // 新用户不知道「今天/本周」与「采购入库/店内销售」分别管什么。
                      _filterLabel(theme, '时间'),
                      for (final _TimeRange range in _TimeRange.values)
                        ChoiceChip(
                          key: Key('doc-range-${range.name}'),
                          // 自定义选过之后，chip 上直接印出这段范围
                          label: Text(
                            range == _TimeRange.custom && _customRange != null
                                ? '${formatDate(_customRange!.start.millisecondsSinceEpoch)}'
                                      '~'
                                      '${formatDate(_customRange!.end.millisecondsSinceEpoch)}'
                                : range.label,
                          ),
                          selected: _range == range,
                          onSelected: (bool selected) {
                            // #33（2026-10-14）：「自定义」是**唯一有副作用**的档（点击要弹
                            // 选择器），而 `ChoiceChip` 点「已选中」项时回调收到的是 `false`
                            //（SDK `chip.dart:1128` = `onSelected(!widget.selected)`）——
                            // 所以它**不能**吃 `!selected` 守卫：否则选过一段范围
                            //（`_range == custom`）之后就再也打不开，必须先点别的档绕回来。
                            if (range == _TimeRange.custom) {
                              // 日期范围选择器要 await —— 不能在 setState 里做
                              unawaited(_pickCustomRange());
                            } else if (selected) {
                              _applyFilters(() {
                                _range = range;
                                // 用户**自己**选了范围 ⇒ 不再替他解释（说明行收起）
                                _autoSwitchedFrom = null;
                              });
                            }
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // 类型 chips —— **多选**（§审查 2026-10-05：4 类不够用，
                  // 补上送货与两种退货；可同时选多个）
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      _filterLabel(theme, '类型'),
                      for (final DocType type in _typeChoices)
                        FilterChip(
                          key: Key('doc-type-${type.wire}'),
                          label: Text(type.label),
                          selected: _types.contains(type),
                          onSelected: (bool selected) => _applyFilters(() {
                            if (selected) {
                              _types.add(type);
                            } else {
                              _types.remove(type);
                            }
                          }),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // 状态 chips —— **多选**（空 = 不限）。「未结清」= 金额 − 已核销 −
                  // 退货冲减 > 0，与详情页的「未收」同一个口径。
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      _filterLabel(theme, '状态'),
                      for (final DocumentStatusView view
                          in DocumentStatusView.values)
                        FilterChip(
                          key: Key('doc-status-${view.name}'),
                          label: Text(view.label),
                          selected: _statusViews.contains(view),
                          onSelected: (bool selected) => _applyFilters(() {
                            if (selected) {
                              _statusViews.add(view);
                            } else {
                              _statusViews.remove(view);
                            }
                          }),
                        ),
                    ],
                  ),
                  if (_range == _TimeRange.all)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '「全部」只显示最近 200 条；想看更早的请用时间范围筛选。',
                          style: TextStyle(
                            height: 1.6,
                            color: theme.textTheme.bodySmall?.color,
                          ),
                        ),
                      ),
                    ),
                  // 平铺 / 聚合两种模式并存 ⇒ 必须告诉用户现在是哪种（#26 批 3）
                  if (_includeDerived)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '当前按单张单据平铺显示（你筛了收付款 / 退货）；'
                          '清掉这些筛选就看「一笔生意一行」。',
                          style: TextStyle(
                            height: 1.6,
                            color: theme.textTheme.bodySmall?.color,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
          // ---- 行（懒加载）----
          if (rows.isEmpty)
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: inset, vertical: 40),
              sliver: SliverToBoxAdapter(
                child: Text(
                  // 搜索无结果 ≠ 这个范围没单（口径不同，别让用户以为单丢了）
                  hasQuery ? '没有找到和「$query」有关的单据。' : '这个范围里没有单据。',
                  textAlign: TextAlign.center,
                  style: TextStyle(height: 1.8, color: theme.hintColor),
                ),
              ),
            )
          else if (useTable)
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: inset),
              sliver: SliverList(
                delegate: SliverChildListDelegate(<Widget>[
                  WideTableHeader(
                    keySuffix: 'docs',
                    cells: <WideCell>[
                      WideCell(const Text('日期'), const WideCol(2)),
                      WideCell(const Text('单号'), const WideCol(6)),
                      WideCell(const Text('类型'), const WideCol(2)),
                      WideCell(const Text('对方'), const WideCol(3)),
                      WideCell(const Text('商品'), const WideCol(5)),
                      WideCell(
                        const Text('金额'),
                        const WideCol(4, align: TextAlign.right),
                      ),
                      WideCell(
                        const Text('已结'),
                        const WideCol(4, align: TextAlign.right),
                      ),
                      WideCell(const Text('状态'), const WideCol(4)),
                    ],
                  ),
                  const SizedBox(height: 2),
                  for (int i = 0; i < rows.length; i++) ...<Widget>[
                    if (i > 0) const Divider(height: 1),
                    _DocumentTableRow(
                      key: Key('doc-row-${rows[i].document.id}'),
                      entry: rows[i],
                      items: _items[rows[i].document.id] ?? '',
                      onTap: widget.settlements == null
                          ? null
                          : () => _openDetail(rows[i].document.id),
                    ),
                  ],
                ]),
              ),
            )
          else
            cardRowsSliver(
              key: const Key('doc-rows'),
              itemCount: rows.length,
              padding: EdgeInsets.symmetric(horizontal: inset),
              itemBuilder: (BuildContext context, int i) => _DocumentRow(
                key: Key('doc-row-${rows[i].document.id}'),
                entry: rows[i],
                returnedCents: rows[i].returnedCents,
                items: _items[rows[i].document.id] ?? '',
                onTap: widget.settlements == null
                    ? null
                    : () => _openDetail(rows[i].document.id),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 24)),
        ],
      );
    }

    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) =>
              buildList(
                pageContentInset(constraints.maxWidth),
                constraints.maxWidth,
              ),
        ),
      ),
    );
  }
}

/// 单据列表里的一行（1a 起：整行可点 = **打开详情**；复制单号在详情页）
class _DocumentRow extends StatelessWidget {
  const _DocumentRow({
    super.key,
    required this.entry,
    required this.returnedCents,
    this.items = '',
    this.onTap,
  });

  final DocumentSummary entry;

  /// 该单**已发生的退货冲减额**（分）—— 真实未收的第三项（§审查 BUG-04）
  final int returnedCents;

  /// 商品摘要（`苹果 ×10、可乐 ×3`）；空串 = 不显示（收付款单没有明细，
  /// 或取不到商品名）。规则见 [summarizeDocumentLines]。
  final String items;

  /// `null` = 不可点（没接核销服务 —— 与其他可选服务同款判定）
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Document doc = entry.document;
    // SC-6：散客 / 散采显示文字，不是空白
    // ⚠️ 措辞走**共用函数**（`documentPartyLabel`）—— 导出的「对方」列用的是
    //    同一句，两处各写一遍就会漂（§AF AF-9）
    final String party = documentPartyLabel(entry.partyName, doc.docType);
    // 赊账未结清 → 一眼看出「这张还欠钱」（比状态词直接）。
    // 收付款单自身不显示（它**就是**那笔钱）。
    // §审查 BUG-04：真实未收 = 金额 − 已核销 − 退货冲减
    final int unsettled = entry.outstandingCents;
    // §审查 BUG-05：已作废（拒收）不显示「未收」—— 不对着废单收款
    // §审查 OBS-07：**退货单是冲减方**，没有「未收」这个概念
    //（它天生"没收到钱"：退货就是把欠款冲掉，不是又欠了一笔）
    final bool isReturnDoc =
        doc.docType == DocType.saleReturn ||
        doc.docType == DocType.purchaseReturn;
    final bool showUnsettled =
        unsettled > 0 &&
        !isReturnDoc &&
        doc.status != DocStatus.cancelled &&
        doc.docType != DocType.receipt &&
        doc.docType != DocType.payment;
    final String unsettledVerb =
        SettlementService.isInbound(doc.docType) == false ? '未付' : '未收';
    // 「已收 / 已付 N 笔」的动词 —— 与上面「未收/未付」同源，不另写一份判断
    final String paidVerb = SettlementService.isInbound(doc.docType) == false
        ? '已付'
        : '已收';

    // 生命周期摘要（#26 批 3 甲案）：子单被折叠进本行，用户必须能看出
    // 「这笔生意后来退过、收过」。**加粗 + 主色**是裁定要求的强制补偿项
    //（`docs/reply.md` 2026-10-18：「不能是灰扑扑的辅助文字」）。
    // 退货单 / 收付款单自己不显示（它们就是那些动作本身）。
    final bool isMoneyDoc =
        doc.docType == DocType.receipt || doc.docType == DocType.payment;
    final List<String> trailParts = <String>[
      if (!isReturnDoc && !isMoneyDoc && entry.returnedCount > 0)
        '已退 ${entry.returnedCount} 次 ¥${Money.formatGrouped(returnedCents)}',
      // 用户 2026-11-22：「已收 1 笔」不写金额，得点进详情才知道收了多少 ——
      // 而右边就写着「未收 ¥10.00」，左边缺一半信息。金额取 `paid_amount`
      // （缓存列，与流水同源刷新），不额外查库。
      if (!isReturnDoc && !isMoneyDoc && entry.settlementCount > 0)
        '$paidVerb ${entry.settlementCount} 笔 ¥${Money.formatGrouped(doc.paidAmount)}',
    ];

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          // 首行（对方 / 金额）对齐 —— 右列有 3 行、左列 2 行，居中会让两个
          // 「最重要的数」错开半行（#26②）
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // ⚠️ 左列必须是 `Expanded`：**宽度 = 行宽 − 右列实宽**，
            // 所以再长的对方名也撑不破行（配合下面 `maxLines: 1` + 省略号）。
            // 2026-10-18 实证：一长串 `1` 曾把行撑成 3 行、把金额挤到屏幕边缘。
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 第 1 行 = **交易对象**（用户列的四项里，这是「谁」）
                  Text(
                    party,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      height: 1.6,
                      fontSize: theme.textTheme.bodyLarge?.fontSize,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  // 第 2 行 = **类型 · 时间 · 单号**（单号降级到灰小字，
                  // 但**仍完整可见**、仍可搜索 —— #26② 裁定甲）
                  Text(
                    '${doc.docType.label} · '
                    '${formatOccurredAt(doc.occurredAt)} · ${doc.docNo}',
                    style: TextStyle(
                      height: 1.6,
                      color: theme.textTheme.bodySmall?.color,
                    ),
                  ),
                  // 第 3 行 = **商品摘要**（2026-11-25 用户：要能看出这张单卖了什么）。
                  // 收付款单没有明细 ⇒ 空串，整行不渲染。
                  if (items.isNotEmpty)
                    Text(
                      items,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        height: 1.6,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                    ),
                  // 第 4 行 = **生命周期摘要**（只在有子单时出现）
                  if (trailParts.isNotEmpty)
                    Text(
                      trailParts.join(' · '),
                      style: TextStyle(
                        height: 1.6,
                        fontWeight: FontWeight.w600,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            // 右列**不参与弹性分配**（intrinsic 宽度）⇒ 金额永远完整显示。
            // 左列是 `Expanded`，它只能吃剩下的宽度，抢不走右列的位置。
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                // 第 1 行 = **交易金额**（用户列的第一位）
                Text(
                  '¥ ${Money.formatGrouped(doc.totalAmount)}',
                  style: TextStyle(
                    height: 1.6,
                    fontSize: theme.textTheme.bodyLarge?.fontSize,
                    fontWeight: FontWeight.w700,
                    color: doc.totalAmount >= 0
                        ? theme.colorScheme.onSurface
                        : theme.colorScheme.error,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                Text(
                  // ⚠️ 走共用词汇表（`docStatusLabel`）：以前这里是内联三元，
                  //    非「已结清」非「在途」时**直接印英文 wire 值**（`confirmed`）
                  // §审查 BUG-04：状态展示用真实未收判定
                  docStatusLabel(
                    SettlementService.displayStatus(doc, unsettled),
                  ),
                  style: TextStyle(
                    height: 1.6,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                ),
                if (showUnsettled)
                  Text(
                    '$unsettledVerb ¥${Money.formatGrouped(unsettled)}',
                    // 2026-11-22：与左侧「已收 1 笔 ¥30.00」对称 —— 两个数都是
                    // 用户真正要扫的，字重必须一致地加重（原来只有颜色没有字重，
                    // 在同一行里显得比左边的金额弱）。
                    style: const TextStyle(
                      height: 1.6,
                      fontWeight: FontWeight.w700,
                      color: AppColors.warningOrange,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 单据列表·宽屏表格的一行（2026-12-03，提案 66 阶段 1）。
///
/// 与卡片版 `_DocumentRow` **取同一批字段**（同一份 `DocumentSummary`），
/// 差别只在版式 —— 不是两套口径。
class _DocumentTableRow extends StatelessWidget {
  const _DocumentTableRow({
    super.key,
    required this.entry,
    this.items = '',
    this.onTap,
  });

  final DocumentSummary entry;

  /// 商品摘要（`苹果 ×10、可乐 ×3 等 4 项`）—— 与卡片版**同一个来源**。
  final String items;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Document doc = entry.document;
    final String party = documentPartyLabel(entry.partyName, doc.docType);
    final int unsettled = entry.outstandingCents;
    final bool isReturnDoc =
        doc.docType == DocType.saleReturn ||
        doc.docType == DocType.purchaseReturn;
    final bool isMoneyDoc =
        doc.docType == DocType.receipt || doc.docType == DocType.payment;

    final TextStyle base = TextStyle(
      height: 1.6,
      fontSize: theme.textTheme.bodyMedium?.fontSize,
    );
    final TextStyle dim = TextStyle(
      height: 1.6,
      fontSize: theme.textTheme.bodySmall?.fontSize,
      color: theme.textTheme.bodySmall?.color,
    );

    // ⚠️ 单号列**必须** ellipsis（用户明确要求）：`XS20261101-012` 这类在 720 px
    // 临界点很容易顶到下一列；ellipsis + flex 4（21 份中的 4）是实测不挤的组合。
    Widget ellipsis(String text, TextStyle style, {int? flex}) =>
        Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);

    return WideTableRow(
      onTap: onTap,
      cells: <WideCell>[
        WideCell(
          // 720 px 下「2026-12-01」放不下会被截成 `2026-1…`（实测），
          // 而年份在单号里（`CG20261201-001`）和期间筛选里都有 ⇒ 表格只印 MM-DD。
          ellipsis(tableDateText(formatOccurredAt(doc.occurredAt)), dim),
          const WideCol(2),
        ),
        WideCell(ellipsis(doc.docNo, base), const WideCol(6)),
        WideCell(ellipsis(doc.docType.label, dim), const WideCol(3)),
        WideCell(ellipsis(party, base), const WideCol(3)),
        // 商品摘要（2026-12-03 用户：宽屏不许丢这条信息）。
        // 数据来自卡片用的同一份批量摘要，只做字符串归一，没有第二套 SQL。
        WideCell(ellipsis(tableItemsText(items), dim), const WideCol(5)),
        WideCell(
          // 2026-12-03（真机截图）：大额单（¥2,462,450.00）在窄列里被**裁成「¥ 」**，
          // 而 `TextOverflow.ellipsis` 对钱来说更糟（看不出少了多少）。
          // 用 FittedBox 等比缩小 —— 宁可小一号，也不能显示错。
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              '¥ ${Money.formatGrouped(doc.totalAmount)}',
              maxLines: 1,
              style: base.copyWith(
                fontWeight: FontWeight.w700,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          const WideCol(4, align: TextAlign.right),
        ),
        WideCell(
          // 已结 = `paid_amount` 缓存列（与卡片版右侧同一个来源）；同样禁裁字
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text(
              isReturnDoc || isMoneyDoc || doc.paidAmount == 0
                  ? '—'
                  : '¥${Money.formatGrouped(doc.paidAmount)}',
              maxLines: 1,
              style: dim.copyWith(
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          const WideCol(4, align: TextAlign.right),
        ),
        WideCell(
          Text(
            unsettled > 0 && !isReturnDoc && doc.status != DocStatus.cancelled
                ? '未结 ¥${Money.formatGrouped(unsettled)}'
                : docStatusLabel(
                    SettlementService.displayStatus(doc, unsettled),
                  ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: dim.copyWith(
              color: unsettled > 0 && !isReturnDoc
                  ? AppColors.warningOrange
                  : null,
            ),
          ),
          const WideCol(4),
        ),
      ],
    );
  }
}

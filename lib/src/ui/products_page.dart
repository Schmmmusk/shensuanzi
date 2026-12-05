/// 商品建档列表（`docs/reply.md` 第 2–3 天）。
///
/// ## 界面原则的落点
///
/// - **搜索框 + 「新增商品」常驻可见**：不用图标按钮，也不用悬浮
/// - 行操作是**文字按钮**「编辑」「停用」，不是只有图标的菜单
/// - 停用是**可撤销**的：SnackBar 上带「撤销」，比弹二次确认更友好
///   （`docs/ui_principles.md` §1.2「允许撤销，给『我错了也能补救』的信心」）
/// - 保存成功后明确告诉用户**发生了什么**（「已保存，编码 P0007」）
///
/// ## 判断都不在这里
///
/// 校验、取值、编码生成、事务全在 `shensuanzi_core`（`ProductDraft` /
/// `ProductService`，`dart test` 覆盖）。本文件只摆放与调用。
library;

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

import 'app_colors.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'scaled.dart';

import 'export_button.dart';
import 'list_scaffold.dart';
import 'page_width.dart';
import 'product_form_dialog.dart';
import 'notice.dart';

class ProductsPage extends StatefulWidget {
  const ProductsPage({
    super.key,
    required this.service,
    this.remoteVersion = 0,
    this.canWrite = true,
    this.exports,
    this.pendingMarks,
    this.showCostEstimate = true,
    this.costEstimateDays = 30,
  });

  /// 是否显示「进价参考值」（2026-12-04，提案 65）。关掉 ⇒ 未填进价只显示「未填」。
  final bool showCostEstimate;

  /// 参考值窗口（业务日，默认 30 天）
  final int costEstimateDays;

  /// `null` = 数据库没打开成功（启动时选的位置有问题）
  final ProductService? service;

  /// 主机落库版本号（手机推了主数据/单据 ⇒ 变了就重查，见 `app_shell.dart`）
  final int remoteVersion;

  /// 能不能写（2026-11-01，提案 57 批复 §三）。
  ///
  /// ⚠️ 商品页**不走** `shell.masterDataSink`（桌面一直是 `ServiceMasterSink` 直连主库），
  /// 所以「只读」不能靠 sink 为空来挡 —— 必须显式关掉三个写入口：
  /// 新增 / 编辑 / 停用恢复。
  final bool canWrite;

  /// 导出服务（`null` = 不显示导出按钮）
  final ExportSink? exports;

  /// **主机还没确认**的主数据行（D2b —— `data_model.md §4.4` 第 3 条）。
  /// `null` = 一律不显示「待同步」小字（桌面 / 测试默认）。
  final PendingMarks? pendingMarks;

  @override
  State<ProductsPage> createState() => _ProductsPageState();
}

class _ProductsPageState extends State<ProductsPage> {
  final TextEditingController _search = TextEditingController();

  /// 默认只看启用中的；勾上之后连已停用的一起显示
  bool _showInactive = false;

  /// 进价**参考值**（`productId -> 分`）。2026-12-04 提案 65：
  /// 从最近 N 个业务日的采购单算加权均价，**只用于显示，绝不回写档案**。
  Map<String, int> _estimates = const <String, int>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _loadEstimates();
  }

  /// 取一次参考值（拿不到就当没有 —— 绝不因为它是"参考"而让页面报错）
  void _loadEstimates() {
    final ProductService? service = widget.service;
    if (service == null || !widget.showCostEstimate) return;
    try {
      _estimates = service.costEstimates(days: widget.costEstimateDays);
    } catch (_) {
      _estimates = const <String, int>{};
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  ProductService get _service => widget.service!;

  /// 主数据提交出口。**本页是桌面专用**（`products` 不在手机 tab 里，
  /// `mobile_shell.dart` 的 tab 是 overview / stock / parties / billing / mine）
  /// ⇒ 出口恒为**主机落库** `ServiceMasterSink`（§CV·七 ① 乙）。
  /// 全部主数据写（建档 / 编辑 / 停用）都走它，与「一处出口」的纪律一致。
  MasterDataSink get _masterDataSink => ServiceMasterSink(_service);

  /// 搜索词（空 = 不筛）。列表与计数**共用**，避免两处口径漂移。
  String? get _queryText {
    final String q = _search.text.trim();
    return q.isEmpty ? null : q;
  }

  /// **查询结果缓存**（2026-10-28，与单据页同款）。
  ///
  /// 从前 `_rows` / `_total` 是 **getter**，`build()` 里每次取都现查库。
  /// 后果：只要有任何东西让页面重绘，就等于**重查一次库**。
  /// 真机实测（第五轮埋点）商品页出现 **110 帧 / 2.7 秒**的尾段 ——
  /// 每一帧都在重跑这两条查询，把一次几毫秒的查询放大成了 2.7 秒。
  ///
  /// ⚠️ 新增筛选条件时必须走 `_applyFilters`，否则界面显示旧数据。
  List<Product> _rows = const <Product>[];

  /// **真实总数**（同筛选口径，不受列表 `limit: 200` 截断）。
  ///
  /// 2026-10-27 现实用户暴雷：从前计数写 `rows.length`，商品过 200 个后
  /// 页面永远显示「共 200 种」—— 用户拿它对账，以为自己只有 200 个商品。
  int _total = 0;

  /// 查一次并写进缓存（**不** setState —— 由调用方决定要不要刷）。
  ///
  /// ⚠️ **库没就绪时直接返回**：`widget.service == null` 时页面显示「怎么办」
  /// （`_NotReady`），此时碰 `_service!` 会直接抛 —— 2026-10-28 实测把
  /// `widget_test.dart` 的三条壳层用例炸红（`initState` 里无条件查库导致）。
  void _loadInto() {
    if (widget.service == null) return;
    _rows = _service.list(
      query: _queryText,
      active: _showInactive ? null : true,
    );
    _total = _service.count(
      query: _queryText,
      active: _showInactive ? null : true,
    );
  }

  /// **改筛选 + 重查**（唯一入口）：一次 setState 里把状态和结果一起换掉。
  void _applyFilters(VoidCallback mutate) {
    setState(() {
      mutate();
      _loadInto();
    });
  }

  @override
  void initState() {
    super.initState();
    // 首屏：build 之前查一次（不在 build 里查）
    _loadInto();
  }

  @override
  void didUpdateWidget(ProductsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 主机落库了（手机推上来主数据 / 单据）⇒ 重查；不动筛选
    if (oldWidget.remoteVersion != widget.remoteVersion) {
      setState(_loadInto);
    }
  }

  Future<void> _create() async {
    if (!widget.canWrite) return; // 双保险：按钮已置灰，代码路径也拦住
    final Product? saved = await showProductFormDialog(
      context,
      service: _service,
      sink: _masterDataSink,
    );
    if (!mounted || saved == null) return;
    _announce('已保存，编码 ${saved.code}');
    _applyFilters(() {});
  }

  Future<void> _edit(Product product) async {
    if (!widget.canWrite) return;
    final Product? saved = await showProductFormDialog(
      context,
      service: _service,
      sink: _masterDataSink,
      existing: product,
    );
    if (!mounted || saved == null) return;
    _announce('已保存，编码 ${saved.code}');
    _applyFilters(() {});
  }

  /// 停用 / 恢复，并给一次**撤销**机会
  void _toggleActive(Product product) {
    if (!widget.canWrite) return;
    final bool wasActive = product.isActive;
    _masterDataSink.setProductActive(product.id, !wasActive);
    _applyFilters(() {});

    showSnack(
      context,
      SnackBar(
        content: Text(
          wasActive ? '已停用「${product.name}」' : '已恢复「${product.name}」',
        ),
        duration: const Duration(seconds: 6),
        // ⚠️ `persist: false` **必须显式写**（2026-10-28 用户实测 P2）：
        // Flutter 3.38+ 的 M3 规范里 `persist` 默认是 `action != null`
        // （SDK `snack_bar.dart:303`）—— 带按钮的 SnackBar **永远不退**，
        // 只能被下一条挤下去。用户原话：「弹出的消息不自动退下，容易以为软件坏了」。
        persist: false,
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            if (!mounted) return;
            _masterDataSink.setProductActive(product.id, wasActive);
            _applyFilters(() {});
          },
        ),
      ),
    );
  }

  void _announce(String message) {
    showSnack(context, SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.service == null) {
      return const _NotReady();
    }

    final ThemeData theme = Theme.of(context);
    final List<Product> rows = _rows;
    // ⚠️ 一次 build 取一次快照，再逐行 contains —— `ids` 每次访问都查库
    final Set<String> pending = widget.pendingMarks?.ids ?? const <String>{};

    // 2026-11-25（批 B·1 续）：宽屏内容上限 1080 —— 与概览 / 单据同款：
    // 滚动体（ListView）仍全宽，居中靠视口内的横向内边距。
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double inset = pageContentInset(constraints.maxWidth, base: 16);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: EdgeInsets.fromLTRB(inset, 16, inset, 8),
              // 2026-11-18 用户截图（343 px 窗口）：这一行原来是
              // `Row[Expanded(搜索框), 16, 导出, 新增商品]` —— 两个按钮**不参与收缩**，
              // 内容区 232 px 时它们的固有宽加起来就超了，右边那条被顶出去
              // （截图：新建商品被切掉 + 黄黑条纹）。
              // 现在按宽度分两排：窄了搜索框独占一行，两个按钮用 `Wrap` 跟着摆。
              child: LayoutBuilder(
                builder: (BuildContext context, BoxConstraints constraints) {
                  final Widget search = TextField(
                    controller: _search,
                    onChanged: (_) => _applyFilters(() {}),
                    decoration: InputDecoration(
                      labelText: '搜商品',
                      hintText: '商品名 / 编码 / 条码',
                      prefixIcon: const Icon(Icons.search),
                      // 2026-10-21：加「清空」—— 报告 §2.5「清空搜索全仓只有单据页有」
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              key: const Key('products-clear-search'),
                              tooltip: '清空',
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                _search.clear();
                                _applyFilters(() {});
                              },
                            ),
                      border: const OutlineInputBorder(),
                    ),
                  );
                  final List<Widget> actions = <Widget>[
                    if (widget.exports != null)
                      ExportButton(
                        key: const Key('export-products'),
                        // AF-2：按钮文案说清导的是**全部商品（含停用）**
                        // 刻意**不看搜索框**，否则用户以为导的是搜出来的那几条
                        label: '导出全部商品',
                        export: () => widget.exports!.write(
                          productExportTable(widget.service!.listForExport()),
                        ),
                      ),
                    // 常驻可见的文字按钮（不是图标按钮）
                    FilledButton.icon(
                      onPressed: widget.canWrite ? _create : null,
                      icon: const Icon(Icons.add),
                      label: const Text('新增商品'),
                    ),
                  ];
                  if (isNarrowOf(context, constraints.maxWidth, base: 420)) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        search,
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          children: actions,
                        ),
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(child: search),
                      const SizedBox(width: 16),
                      ...actions,
                    ],
                  );
                },
              ),
            ),
            // ⚠️ 2026-11-25（用户截图）：「显示已停用的商品」+「共 N 种」这一块
            // 原来自带 16 边距 ⇒ 宽屏上是**唯一还贴在左缘**的东西。
            // 它与工具条、列表同属内容列，必须用同一个 inset。
            Padding(
              padding: EdgeInsets.symmetric(horizontal: inset),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Checkbox(
                        value: _showInactive,
                        onChanged: (bool? value) =>
                            _applyFilters(() => _showInactive = value ?? false),
                      ),
                      // 文字标签必须在（中老年用户不看纯图标）。
                      // ⚠️ 必须 `Expanded`：`Row` 里非弹性子节点拿的是无界宽 ⇒
                      // 242 px 内容区时「显示已停用的商品」直接顶出去（2026-11-18 截图）。
                      // 包进 `Expanded` 才有有界宽，放不下就折成两行。
                      const Expanded(child: Text('显示已停用的商品')),
                    ],
                  ),
                  // 计数行：**真实总数**，且被 `limit: 200` 截断时说清「只展示了多少」
                  // 与「去哪儿看其余的」。
                  // ⚠️ 从前是 `共 ${rows.length} 种` 且塞在上一行的 `Row` 里：
                  // ① 数字错（`rows` 被 limit 截断）；② 长文案在 2.0 档会把 Row 撑溢出。
                  // 所以**单独一行**（`Expanded` 宽度、可换行）。
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      countWithLimitText(
                        shown: rows.length,
                        total: _total,
                        unit: '种',
                        searching: _queryText != null,
                      ),
                      style: TextStyle(
                        height: 1.6,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // 分隔线改用 `outline`（#73777F，对 #FAFAFA **4.30 : 1**）：
            // 默认的 `outlineVariant` 只有 1.63 : 1，弱视用户等于看不见（用户 2026-11-22 截图）。
            // 与导航分割线同一取色（`nav_divider.dart` 有同一张对比度表）。
            // 分割线也跟着内容列一起居中 —— 否则宽屏上会出现「线横贯整窗、
            // 行只占中间」的割裂感（2026-11-25 加宽屏上限时一并处理）
            Padding(
              padding: EdgeInsets.symmetric(horizontal: inset),
              child: Divider(height: 1, color: theme.colorScheme.outline),
            ),
            Expanded(
              child: rows.isEmpty
                  ? _Empty(query: _search.text.trim())
                  : ListView.separated(
                      padding: EdgeInsets.symmetric(horizontal: inset),
                      itemCount: rows.length,
                      separatorBuilder: (BuildContext context, int index) =>
                          Divider(
                            height: 1,
                            color: Theme.of(context).colorScheme.outline,
                          ),
                      itemBuilder: (BuildContext context, int index) =>
                          _ProductRow(
                            product: rows[index],
                            isPending: pending.contains(rows[index].id),
                            showCostEstimate: widget.showCostEstimate,
                            costEstimate: _estimates[rows[index].id],
                            onEdit: _edit,
                            onToggleActive: _toggleActive,
                          ),
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _ProductRow extends StatelessWidget {
  const _ProductRow({
    required this.product,
    required this.isPending,
    required this.onEdit,
    required this.onToggleActive,
    this.showCostEstimate = true,
    this.costEstimate,
  });

  final Product product;

  /// 主机还没确认（乐观行）⇒ 名下列一行浅灰「待同步」
  final bool isPending;

  final ValueChanged<Product> onEdit;
  final ValueChanged<Product> onToggleActive;

  /// 是否展示进价参考值（关掉 ⇒ 未填只显示「未填」）
  final bool showCostEstimate;

  /// 该商品的**参考进价**（分）。`null` = 窗口内没进过货 ⇒ 不显示参考
  final int? costEstimate;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String subtitle = <String>[
      product.code,
      if (product.barcode != null) '条码 ${product.barcode}',
      // 「单位：个」而不是裸「个」—— 裸单位容易让人以为是别的字段
      // （用户真机反馈 2026-09-28）；unit 理论上可空，判空兜底
      if (product.unit.trim().isNotEmpty) '单位：${product.unit.trim()}',
    ].join('  ·  ');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      // 2026-11-18 用户截图（343 px 窗口，内容区 232）：原来是**一行到底**
      // `[名字(Expanded), 售价列, 进价列, 编辑, 停用]`，后四者都不参与收缩，
      // 固有宽合计 ≈ 376 px ⇒ 溢出 144 px（截图里「售价」被挤到右边、名字只剩一个怪字符）。
      // 现在窄了改成两段：名字一段，金额与按钮用 `Wrap` 跟在下面（放不下第二行再折）。
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final Widget info = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      product.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (!product.isActive) ...<Widget>[
                    const SizedBox(width: 8),
                    Text(
                      '（已停用）',
                      style: TextStyle(
                        height: 1.6,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  height: 1.6,
                  color: theme.textTheme.bodySmall?.color,
                ),
              ),
              // 乐观行必须可分辨（`data_model.md §4.4` 第 3 条）：
              // 「我有的」与「主机确认的」一眼可分 —— 否则乐观写就是一句谎话
              if (isPending) ...<Widget>[
                const SizedBox(height: 2),
                Text(
                  '待同步',
                  key: Key('pending-product-${product.id}'),
                  style: TextStyle(height: 1.6, color: theme.hintColor),
                ),
              ],
            ],
          );
          final Widget sell = _priceColumn(
            context,
            theme,
            '售价',
            product.sellPrice,
          );
          final Widget cost = _costColumn(context, theme, product);
          final Widget edit = TextButton(
            onPressed: () => onEdit(product),
            child: const Text('编辑'),
          );
          final Widget toggle = TextButton(
            onPressed: () => onToggleActive(product),
            child: Text(product.isActive ? '停用' : '恢复'),
          );
          if (isNarrowOf(context, constraints.maxWidth, base: 560)) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                info,
                const SizedBox(height: 4),
                Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.end,
                  children: <Widget>[sell, cost, edit, toggle],
                ),
              ],
            );
          }
          return Row(
            children: <Widget>[
              Expanded(child: info),
              const SizedBox(width: 16),
              sell,
              const SizedBox(width: 16),
              cost,
              const SizedBox(width: 24),
              edit,
              toggle,
            ],
          );
        },
      ),
    );
  }

  /// 进价列三态（2026-12-04，提案 65）：
  ///
  /// | 情况 | 显示 |
  /// |---|---|
  /// | 档案有进价 | `¥12.34`（与原来一样） |
  /// | 没填 + 有参考值 + 开关开 | `¥10.80` + 小字 **估计** |
  /// | 其余 | **`未填`**（灰字，**不显示 ¥0.00**） |
  Widget _costColumn(BuildContext context, ThemeData theme, Product product) {
    final bool hasCost = product.costPrice > 0;
    final int? estimate = showCostEstimate ? costEstimate : null;
    final Widget body;
    if (hasCost) {
      body = Text(
        '¥${Money.format(product.costPrice)}',
        style: const TextStyle(height: 1.6),
      );
    } else if (estimate != null) {
      // 2026-12-05（用户）：**颜色 + 符号双重标记**，中老年用户一眼分得清
      // 「这是参考值」而不是真实进价 —— 只说小字不够，只说颜色对色觉弱的人也不够。
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Text(
            '≈ ¥${Money.format(estimate)}',
            key: Key('product-cost-estimate-${product.id}'),
            style: const TextStyle(
              height: 1.6,
              color: AppColors.warningOrange,
            ),
          ),
          Text(
            '估计',
            style: const TextStyle(
              height: 1.4,
              fontSize: 11,
              color: AppColors.warningOrange,
            ),
          ),
        ],
      );
    } else {
      body = Text(
        '未填',
        key: Key('product-cost-missing-${product.id}'),
        style: TextStyle(height: 1.6, color: theme.textTheme.bodySmall?.color),
      );
    }
    return SizedBox(
      width: scaledOf(context, amountColumnBase),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Text(
            '进价',
            style: TextStyle(
              height: 1.6,
              color: theme.textTheme.bodySmall?.color,
            ),
          ),
          body,
        ],
      ),
    );
  }

  Widget _priceColumn(
    BuildContext context,
    ThemeData theme,
    String label,
    int cents,
  ) => SizedBox(
    // 批 3 第 13 条：金额列宽随缩放派生，否则 2.0 下数字被挤到换行
    width: scaledOf(context, amountColumnBase),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Text(
          label,
          style: TextStyle(
            height: 1.6,
            color: theme.textTheme.bodySmall?.color,
          ),
        ),
        Text('¥${Money.format(cents)}', style: const TextStyle(height: 1.6)),
      ],
    ),
  );
}

/// 商品页空态 —— 换成共用 `ListEmptyState`（批 3 第 16 条）。
///
/// 「搜不到」与「空库」必须说两种话（§CV·八十，报告 §2.2 漂移 1）：
/// 店里 80 种商品、只是搜错了，却提示「还没有商品」会让用户去重复建档。
class _Empty extends StatelessWidget {
  const _Empty({this.query = ''});

  /// 搜索框里的词（空 = 真的一个商品都没有）
  final String query;

  @override
  Widget build(BuildContext context) {
    final bool searching = query.isNotEmpty;
    return ListEmptyState(
      icon: searching ? Icons.search_off : Icons.inventory_2_outlined,
      title: searching ? '没有找到「$query」' : '还没有商品',
      hint: searching ? '换个词试试，或点搜索框右边的 × 清空，看全部商品。' : '点上面的「新增商品」把店里卖的东西录进来。',
    );
  }
}

/// 数据库没打开成功时的兜底（与概览页同一套说法）
class _NotReady extends StatelessWidget {
  const _NotReady();

  @override
  Widget build(BuildContext context) => const Center(
    child: Text('数据文件还没就绪，请先到设置里选好存放位置。', textAlign: TextAlign.center),
  );
}

/// **单据行的编辑模型**（2026-11-26 抽离；原 `sale_page` / `purchase_page` /
/// `delivery_page` 各有一份 `_RowCtl`，逐字复制 —— 纪律 18 点名的同构高发区）。
///
/// ## 为什么是"模型"而不是"组件"
///
/// 三个页面的**行卡 UI** 差异是真实存在的（销售有让价、采购有进价、送货只有数量
/// + 签收提示），共用一份卡片会把差异挤成布尔开关；而**编辑状态**是同构的：
/// 选商品、换算上下文、切单位换价、录入原文 vs 最小单位、手改标记。
/// 所以先抽状态，UI 仍留在各自页面 —— 这一步不改变任何行为。
///
/// ## 这是**超集**
///
/// 三个原件的字段/方法在这里全部保留（含只有销售用的 `discountCents` /
/// `discountCentsForDisplay`）。采购 / 送货用不到的字段留在类里无害，
/// 好处是三个页面可以共用一个类型，不会再出现"改了这边漏了那边"。
///
/// ⚠️ **行为不变**：本文件是逐字搬家（原 `sale_page` 的 `_RowCtl`，它本身就是
/// 另外两份的超集，且共享方法体实测逐字相同）。改行为请单独一批。
library;

import 'package:flutter/material.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'entry_fields_row.dart';
import 'entry_unit_hints.dart';
import 'product_name_autocomplete.dart';

class LineRowModel {
  LineRowModel({
    String quantity = '',
    String unitPrice = '',
    String productName = '',
  }) : quantity = TextEditingController(text: quantity),
       unitPrice = TextEditingController(text: unitPrice),
       name = TextEditingController(text: productName);

  /// 商品名输入框的焦点（自动补全要用；**每行一个**，不能共用）。
  final FocusNode nameFocus = FocusNode();
  final FocusNode quantityFocus = FocusNode();
  final FocusNode priceFocus = FocusNode();
  final FocusNode unitFocus = FocusNode();

  /// 明细行上的**商品名**（② 无缝建档，2026-10-25，§CV·一百零五）。
  ///
  /// 这是**显示与提交的唯一来源**：`product` 非空时它等于商品名；
  /// 用户手打一个新名字时 [product] 会被解绑（`null`），保存时由服务层
  /// 「先精确匹配、匹配不到才建档」。
  final TextEditingController name;

  /// 名字被手改 ⇒ **解绑商品**（名字变了就不再是那个商品）。
  ///
  /// 换算上下文一并对齐清空：新名字可能是个新商品（单位「件」），
  /// 沿用旧商品的「箱 = 48 瓶」会算错数量。
  ///
  /// ⚠️ 用户只是误触（改成同名）⇒ 不解绑（`trim` 后相等就放过）。
  void setName(String text) {
    if (product == null) return;
    if (text.trim() == product!.name.trim()) return;
    product = null;
    baseUnit = null;
    packageUnit = null;
    packageSize = null;
    entryUnit = '';
    entryPriceKept = false;
  }

  /// 商品选择结果 —— 只能由「选商品」动作写入（`_pickProduct`）。
  Product? product;

  // ---- v3 换算上下文（选商品时由 [attachProduct] 写入）----
  String? baseUnit;
  String? packageUnit;
  int? packageSize;

  /// **录入单位**：'' = 最小单位（没切）；切到包装 = [packageUnit] 原文
  String entryUnit = '';

  /// 切单位时价格没换成（除不尽，保留原值）⇒ `true`：橙色告知，不拦提交
  /// （§BG 方案 A ②）—— 与采购 / 送货**逐字段同构**，改一边必须扫另两边
  bool entryPriceKept = false;

  /// 本行让价（分）—— 由整单让价分摊写入（`_syncSpread`），行卡只读展示
  int discountCents = 0;

  /// 成对启用 ⇒ 行卡显示单位切换（§BD·三 第 3 条）
  bool get canSwitchPackage =>
      packageUnit != null && packageUnit!.isNotEmpty && (packageSize ?? 0) > 0;

  /// 数量框 label 上显示的单位
  String get entryUnitDisplay =>
      entryUnit.isNotEmpty ? entryUnit : (baseUnit ?? '');

  /// 单价框 label（§BG 方案 A ②：标注「这个数现在按什么单位计」——
  /// 否则切到箱后，瓶价会被悄悄当成箱价，真机踩过）
  String get priceLabel {
    final String unit = entryUnitDisplay;
    return unit.isEmpty ? '单价（元）' : '单价（元/$unit）';
  }

  /// 选商品时写入换算上下文；**换商品重置单位**（不同商品上下文不同）
  void attachProduct(Product picked) {
    product = picked;
    name.text = picked.name;
    baseUnit = picked.unit;
    packageUnit = picked.packageUnit;
    packageSize = picked.packageSize;
    entryUnit = '';
    entryPriceKept = false;
    priceTouched = false;
  }

  /// 价格框被**用户手改过**（§BG 方案 A ①：裁定明令用**显式布尔**，
  /// 不靠「值变没变」猜）—— 预填 = false；用户编辑（非空）= true；
  /// 用户清空 = false；**程序换算不算手改**（换算后的价仍是「预填价」，
  /// 可继续跟随单位）。
  bool priceTouched = false;

  /// 切录入单位（§BG 方案 A）。**判断在 core**（`convertEntryPriceCents`），
  /// 这里只做状态变更：未被手改的价格跟着换到新单位；换算不出（除不尽）⇒
  /// 保留原值 + [entryPriceKept] 告知。与采购 / 送货**逐字段同构**。
  void switchEntryUnit(String toUnit) {
    final String fromUnit = entryUnit;
    final int? price = Money.tryParseYuan(unitPrice.text.trim());
    entryUnit = toUnit;
    entryPriceKept = false;
    if (priceTouched || price == null) return; // 手改过 / 空 ⇒ 数字是用户的，不动
    final int? converted = convertEntryPriceCents(
      priceCents: price,
      fromUnit: fromUnit,
      toUnit: toUnit,
      baseUnit: baseUnit ?? '',
      packageUnit: packageUnit,
      packageSize: packageSize,
    );
    if (converted == null) {
      entryPriceKept = true;
      return;
    }
    // 程序写入不触发 onChanged ⇒ priceTouched 保持 false（仍是「预填价」）
    unitPrice.text = Money.format(converted);
  }

  final TextEditingController quantity;
  final TextEditingController unitPrice;

  bool get isEmpty =>
      product == null &&
      name.text.trim().isEmpty &&
      quantity.text.trim().isEmpty &&
      unitPrice.text.trim().isEmpty;

  /// **录入原文数量**取值；非法时 `null`（调用方应先 `validate`）
  int? get quantityValue {
    final int? qty = int.tryParse(quantity.text.trim());
    return (qty == null || qty <= 0) ? null : qty;
  }

  /// 本行**折前**金额（分）= 录入原文数量 × 录入单位报价
  int? get grossCents {
    final int? qty = int.tryParse(quantity.text.trim());
    final int? price = Money.tryParseYuan(unitPrice.text.trim());
    if (qty == null || qty <= 0 || price == null || price < 0) return null;
    return qty * price;
  }

  /// 换算后的**最小单位数量**（`document_lines.quantity` 的值）。
  ///
  /// ⚠️ **数量没填 / 非法 ⇒ `null`**（**不换算、不兜底**）；换算失败也 `null`
  /// （validate 会带文案拦住）。
  ///
  /// #44（2026-10-14 裁定「甲」）：原来写 `entryQuantity: quantityValue ?? 0`
  /// —— 空框被 **0 兜底**，而 `toBaseQuantity` 对「没切单位」原样返回 `0`
  /// ⇒ 负库存判定退化成 `0 > estimated` ⇒ 快照为负时**空数量也报假告警**，
  /// 并挤掉「本地未同步」说明（M08 就是这么红的）。
  /// 判据：**「没有数量」是 `null`，不是 `0`** —— `null` 让调用方短路，
  /// `0` 会伪装成一个合法的比较值。
  int? get baseQuantityValue {
    final int? entry = quantityValue;
    if (entry == null) return null;
    return toBaseQuantity(
      entryQuantity: entry,
      entryUnit: entryUnit.isEmpty ? null : entryUnit,
      baseUnit: baseUnit ?? '',
      packageUnit: packageUnit,
      packageSize: packageSize,
    ).baseQuantityOrNull;
  }

  /// 本行小计（分）= 折前 − 让价（v3 真相口径）；字段没填全 ⇒ `null`
  int? get amountCents {
    final int? gross = grossCents;
    if (gross == null) return null;
    return gross - discountCents;
  }

  void dispose() {
    quantity.dispose();
    unitPrice.dispose();
    name.dispose();
    nameFocus.dispose();
    quantityFocus.dispose();
    priceFocus.dispose();
    unitFocus.dispose();
  }
}

// ============================================================ 卡片（2026-11-28 抽离）

/// 一行明细的错误文案（三页各自的枚举在这里**归一**成四个字段）。
///
/// 为什么不直接共用枚举：`SaleLineField` / `PurchaseLineField` /
/// `DeliveryLineField` 定义在 core，且与各页的提交错误映射绑定；
/// 把它们合并是一次 core 规格变更，不是本次抽离的范围。
class LineCardErrors {
  const LineCardErrors({this.product, this.quantity, this.price, this.unit});

  final String? product;
  final String? quantity;
  final String? price;

  /// 单位切换那一行的错误（`entryUnit`）
  final String? unit;
}

/// **明细行卡片**（销售 / 采购 / 送货共用；2026-11-28 从三份复制体抽出一份）。
///
/// ## 抽离的理由
///
/// 三页的 `_LineCard` 原本是 220–270 行的逐字复制体，差异只有三样：
/// **Key 前缀**（`sale-` / `purchase-` / `delivery-`）、**错误字段的枚举类型**、
/// 以及注释措辞。这正是纪律 18 说的"同构漏改高发区"——
/// 2026-10-14 的 #28① 就是只改了销售页、漏了送货页。
///
/// ## 参数化
///
/// - [keyPrefix]：测试靠 `sale-qty` / `delivery-qty` 这样的 Key 定位，
///   前缀是页面级的，必须保留；
/// - [errors]：见 [LineCardErrors]；
/// - [forPurchase]：自动补全的候选排序/建档语义（进货价 vs 售价）；
/// - [stockOfProduct] / [unsyncedOfProduct]：库存提示（**提示不是校验**）。
class LineCard extends StatelessWidget {
  const LineCard({
    super.key,
    required this.keyPrefix,
    required this.row,
    required this.index,
    required this.errors,
    this.stockOfProduct,
    this.unsyncedOfProduct,
    required this.enabled,
    required this.allowTypedName,
    this.forPurchase = false,
    this.showStockHint = true,
    required this.products,
    required this.onPickedProduct,
    required this.onPickProduct,
    required this.onCreateRequested,
    required this.onChanged,
    required this.onRemove,
  });

  final String keyPrefix;
  final LineRowModel row;
  final int index;
  final LineCardErrors errors;
  final int? stockOfProduct;
  final int? unsyncedOfProduct;
  final bool enabled;
  final bool allowTypedName;
  final bool forPurchase;

  /// 是否显示「当前库存 …」提示。
  ///
  /// 采购页**不显示**：入库前后库存都会变，摆一个"打开本页时"的快照只会误导
  /// （进 10 箱之后到底是多少？）。所以采购传 `false`，其余两页传 `true`。
  final bool showStockHint;
  final List<Product> products;
  final void Function(Product product, {required String typedBefore})
  onPickedProduct;
  final VoidCallback onPickProduct;
  final ValueChanged<String> onCreateRequested;
  final VoidCallback onChanged;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // ⚠️ 必须比「最小单位」：库存（snapshot / estimated）是最小单位口径，
    // 而 `quantityValue` 是录入单位的原始数（3 箱 = 3）⇒ 按箱录入必然漏报。
    final int? qty = row.baseQuantityValue;
    final int snapshot = stockOfProduct ?? 0;
    final int local = unsyncedOfProduct ?? 0;
    final int estimated = snapshot + local;
    final bool negativeStock =
        row.product != null && qty != null && qty > estimated;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  flex: 5,
                  child: LineProductCell(
                    keyPrefix: keyPrefix,
                    row: row,
                    enabled: enabled,
                    allowTypedName: allowTypedName,
                    forPurchase: forPurchase,
                    products: products,
                    errorText: errors.product,
                    onChangedText: (String text) {
                      row.setName(text);
                      onChanged();
                    },
                    onPicked: onPickedProduct,
                    onPickPressed: onPickProduct,
                    onCreateRequested: onCreateRequested,
                  ),
                ),
                const SizedBox(width: 8),
                if (onRemove != null)
                  IconButton(
                    tooltip: '删除这一行',
                    onPressed: onRemove,
                    icon: const Icon(Icons.delete_outline),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            EntryFieldsRow(
              quantityField: TextField(
                key: Key('$keyPrefix-qty'),
                controller: row.quantity,
                focusNode: row.quantityFocus,
                enabled: enabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                onChanged: (_) => onChanged(),
                decoration: InputDecoration(
                  labelText: row.entryUnitDisplay.isEmpty
                      ? '数量 *'
                      : '数量（${row.entryUnitDisplay}）*',
                  isDense: true,
                  errorText: errors.quantity,
                ),
              ),
              priceField: TextField(
                key: Key('$keyPrefix-price'),
                controller: row.unitPrice,
                focusNode: row.priceFocus,
                enabled: enabled,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textInputAction: TextInputAction.next,
                onSubmitted: (_) => FocusScope.of(context).nextFocus(),
                onChanged: (_) {
                  // 显式布尔记「手改过」：编辑（非空）= true，清空 = false
                  row.priceTouched = row.unitPrice.text.trim().isNotEmpty;
                  row.entryPriceKept = false;
                  onChanged();
                },
                decoration: InputDecoration(
                  labelText: '${row.priceLabel}*',
                  isDense: true,
                  errorText: errors.price,
                ),
              ),
              amount: Text(
                row.product == null
                    ? ''
                    : '¥ ${Money.formatGrouped(row.amountCents ?? 0)}',
                textAlign: TextAlign.right,
                style: TextStyle(
                  height: 1.6,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
            // 单位切换（只在**成对启用**时出现）；文字标签必须有，不用图标猜
            if (row.canSwitchPackage && enabled) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: <Widget>[
                  ChoiceChip(
                    label: Text(row.baseUnit ?? ''),
                    focusNode: row.unitFocus,
                    selected:
                        row.entryUnit.isEmpty || row.entryUnit == row.baseUnit,
                    onSelected: (_) {
                      row.switchEntryUnit('');
                      onChanged();
                    },
                  ),
                  ChoiceChip(
                    label: Text(row.packageUnit ?? ''),
                    selected:
                        row.entryUnit.isNotEmpty &&
                        row.entryUnit == row.packageUnit,
                    onSelected: (_) {
                      row.switchEntryUnit(row.packageUnit ?? '');
                      onChanged();
                    },
                  ),
                ],
              ),
            ],
            if (errors.unit != null) ...<Widget>[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  errors.unit!,
                  style: TextStyle(color: theme.colorScheme.error, height: 1.6),
                ),
              ),
            ],
            ...entryUnitHints(
              theme: theme,
              baseUnit: row.baseUnit,
              packageUnit: row.packageUnit,
              packageSize: row.packageSize,
              entryUnit: row.entryUnit,
              priceKept: row.entryPriceKept,
            ),
            // 库存快照：**提示不是校验** —— 负库存允许，保存必然放行。
            if (showStockHint && row.product != null) ...<Widget>[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  negativeStock
                      ? '当前库存 $estimated（打开本页时），本单会按负库存记账（成本按最近入库价）'
                      : local == 0
                      ? '当前库存 $snapshot（打开本页时）'
                      : '当前库存 $estimated（打开本页时；权威 $snapshot，'
                            '本地未同步 ${local > 0 ? '+' : ''}$local）',
                  style: TextStyle(
                    height: 1.6,
                    color: negativeStock
                        ? theme.colorScheme.error
                        : theme.textTheme.bodySmall?.color,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ============================================================ 表格版式（2026-11-29，§2.2）

/// 商品格（卡片与表格**共用**）。抽出来是为了让两种版式只维护一份
/// 「自动补全 / 点此选商品」的接线，不各写一遍。
class LineProductCell extends StatelessWidget {
  const LineProductCell({
    super.key,
    required this.keyPrefix,
    required this.row,
    required this.enabled,
    required this.allowTypedName,
    required this.forPurchase,
    required this.products,
    required this.errorText,
    required this.onChangedText,
    required this.onPicked,
    required this.onPickPressed,
    required this.onCreateRequested,
  });

  final String keyPrefix;
  final LineRowModel row;
  final bool enabled;
  final bool allowTypedName;
  final bool forPurchase;
  final List<Product> products;
  final String? errorText;
  final ValueChanged<String> onChangedText;
  final void Function(Product product, {required String typedBefore}) onPicked;
  final VoidCallback onPickPressed;
  final ValueChanged<String> onCreateRequested;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    if (allowTypedName) {
      return ProductNameAutocomplete(
        fieldKey: Key('$keyPrefix-product-name'),
        pickerKey: Key('$keyPrefix-pick-product'),
        controller: row.name,
        focusNode: row.nameFocus,
        enabled: enabled,
        products: products,
        forPurchase: forPurchase,
        errorText: errorText,
        onChangedText: onChangedText,
        onPicked: onPicked,
        onPickPressed: onPickPressed,
        onCreateRequested: onCreateRequested,
      );
    }
    // ⚠️ 2026-12-01 真机（Android）：这里原来是
    // `InputDecorator(isEmpty: true, labelText: '商品 *', child: Text('点此选商品'))`
    // —— `isEmpty` 为真时 label 会**内联**绘制，而 child 里也画了一行字，
    // 两者叠在一起，真机截图就是「商品」压着「点此选商品」（看不清）。
    //
    // 修法（Flutter 的标准写法）：**占位文字交给 `hintText`**，child 只放真实内容。
    // label 因此永远浮在边框上，与数量/单价格同款，不再与正文抢位置。
    return InkWell(
      onTap: enabled ? onPickPressed : null,
      focusNode: row.nameFocus,
      // `isEmpty` **必须为 false**：为 true 时 label 会内联绘制，与 child 的文字
      // 叠在一起（就是真机上「商品」压着「点此选商品」的那个 Bug）。
      // 现在 label 永远浮动、占位文字由 child 承担并染成 hint 色 —— 与数量/单价
      // 那两格（`labelText` 浮动）视觉一致。
      child: InputDecorator(
        isEmpty: false,
        decoration: InputDecoration(
          labelText: '商品 *',
          border: const OutlineInputBorder(),
          isDense: true,
          errorText: errorText,
        ),
        child: Text(
          row.product?.name ?? '点此选商品',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            height: 1.6,
            color: row.product == null
                ? theme.hintColor
                : theme.colorScheme.onSurface,
          ),
        ),
      ),
    );
  }
}

/// 表格版式的**列宽**（flex）。表头与数据行必须用同一份，否则列会错开。
class _TableCols {
  static const int product = 36;
  static const int unit = 8;
  static const int quantity = 14;
  static const int price = 14;
  static const int amount = 18;
  static const double actionWidth = 44;
  static const double gap = 8;
}

/// 表格表头（`商品 | 单位 | 数量 | 单价 | 金额 |`）。
///
/// 数字列右对齐、文字列左对齐 —— 财务表的标准读法（用户 2026-11-29 裁定）。
class LineTableHeader extends StatelessWidget {
  const LineTableHeader({super.key});

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle style = TextStyle(
      height: 1.6,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: theme.textTheme.bodySmall?.color,
    );
    Widget cell(String text, int flex, {TextAlign align = TextAlign.left}) =>
        Expanded(
          flex: flex,
          child: Text(text, textAlign: align, style: style),
        );

    return Padding(
      key: const Key('line-table-header'),
      padding: const EdgeInsets.only(left: 12, right: 12, bottom: 4),
      child: Row(
        children: <Widget>[
          cell('商品', _TableCols.product),
          const SizedBox(width: _TableCols.gap),
          cell('单位', _TableCols.unit),
          const SizedBox(width: _TableCols.gap),
          cell('数量', _TableCols.quantity, align: TextAlign.right),
          const SizedBox(width: _TableCols.gap),
          cell('单价', _TableCols.price, align: TextAlign.right),
          const SizedBox(width: _TableCols.gap),
          cell('金额', _TableCols.amount, align: TextAlign.right),
          const SizedBox(width: _TableCols.actionWidth),
        ],
      ),
    );
  }
}

/// 表格版式的一行（销售页先用；采购 / 送货验证后再切）。
///
/// 与 [LineCard] 的区别**只在排版**：同样的 Key（`$keyPrefix-qty` 等）、
/// 同样的控制器与回调 —— 所以行为测试不用改。
class LineTableRow extends StatelessWidget {
  const LineTableRow({
    super.key,
    required this.keyPrefix,
    required this.row,
    required this.index,
    required this.errors,
    this.stockOfProduct,
    this.unsyncedOfProduct,
    required this.enabled,
    required this.allowTypedName,
    this.forPurchase = false,
    this.showStockHint = true,
    required this.products,
    required this.onPickedProduct,
    required this.onPickProduct,
    required this.onCreateRequested,
    required this.onChanged,
    required this.onRemove,
  });

  final String keyPrefix;
  final LineRowModel row;
  final int index;
  final LineCardErrors errors;
  final int? stockOfProduct;
  final int? unsyncedOfProduct;
  final bool enabled;
  final bool allowTypedName;
  final bool forPurchase;
  final bool showStockHint;
  final List<Product> products;
  final void Function(Product product, {required String typedBefore})
  onPickedProduct;
  final VoidCallback onPickProduct;
  final ValueChanged<String> onCreateRequested;
  final VoidCallback onChanged;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final int? qty = row.baseQuantityValue;
    final int snapshot = stockOfProduct ?? 0;
    final int local = unsyncedOfProduct ?? 0;
    final int estimated = snapshot + local;
    final bool negativeStock =
        row.product != null && qty != null && qty > estimated;

    Widget numberField({
      required Key key,
      required TextEditingController controller,
      required FocusNode focus,
      required String label,
      required String? error,
      void Function(String)? onText,
    }) => TextField(
      key: key,
      controller: controller,
      focusNode: focus,
      enabled: enabled,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      textInputAction: TextInputAction.next,
      textAlign: TextAlign.right,
      onSubmitted: (_) => FocusScope.of(context).nextFocus(),
      onChanged: onText ?? (_) => onChanged(),
      style: const TextStyle(
        fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
      ),
      decoration: InputDecoration(
        // ⚠️ 用 `labelText` 而不是 `hintText`：三个页面的用例都在查
        // `decoration.labelText` 里有没有必填星号（「必填字段带 *」），
        // 而浮起的 label 也让"这一格是什么"在填完后仍然可见。
        labelText: '$label *',
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        border: const OutlineInputBorder(),
        errorText: error,
      ),
    );

    return Container(
      key: ValueKey<String>('line-table-row-$index'),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: theme.dividerColor, width: 0.6),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                flex: _TableCols.product,
                child: LineProductCell(
                  keyPrefix: keyPrefix,
                  row: row,
                  enabled: enabled,
                  allowTypedName: allowTypedName,
                  forPurchase: forPurchase,
                  products: products,
                  errorText: errors.product,
                  onChangedText: (String text) {
                    row.setName(text);
                    onChanged();
                  },
                  onPicked: onPickedProduct,
                  onPickPressed: onPickProduct,
                  onCreateRequested: onCreateRequested,
                ),
              ),
              const SizedBox(width: _TableCols.gap),
              Expanded(
                flex: _TableCols.unit,
                child: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    row.entryUnitDisplay,
                    style: const TextStyle(height: 1.4),
                  ),
                ),
              ),
              const SizedBox(width: _TableCols.gap),
              Expanded(
                flex: _TableCols.quantity,
                child: numberField(
                  key: Key('$keyPrefix-qty'),
                  controller: row.quantity,
                  focus: row.quantityFocus,
                  label: '数量',
                  error: errors.quantity,
                ),
              ),
              const SizedBox(width: _TableCols.gap),
              Expanded(
                flex: _TableCols.price,
                child: numberField(
                  key: Key('$keyPrefix-price'),
                  controller: row.unitPrice,
                  focus: row.priceFocus,
                  label: '单价',
                  error: errors.price,
                  onText: (_) {
                    row.priceTouched = row.unitPrice.text.trim().isNotEmpty;
                    row.entryPriceKept = false;
                    onChanged();
                  },
                ),
              ),
              const SizedBox(width: _TableCols.gap),
              Expanded(
                flex: _TableCols.amount,
                child: Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(
                    row.product == null
                        ? ''
                        : '¥${Money.formatGrouped(row.amountCents ?? 0)}',
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                      fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: _TableCols.actionWidth,
                child: onRemove == null
                    ? const SizedBox.shrink()
                    : IconButton(
                        tooltip: '删除这一行',
                        onPressed: onRemove,
                        icon: const Icon(Icons.delete_outline, size: 20),
                      ),
              ),
            ],
          ),
          // ---- 行的附属信息（不占横向列宽）----
          if (row.canSwitchPackage && enabled) ...<Widget>[
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              children: <Widget>[
                ChoiceChip(
                  label: Text(row.baseUnit ?? ''),
                  focusNode: row.unitFocus,
                  selected:
                      row.entryUnit.isEmpty || row.entryUnit == row.baseUnit,
                  onSelected: (_) {
                    row.switchEntryUnit('');
                    onChanged();
                  },
                ),
                ChoiceChip(
                  label: Text(row.packageUnit ?? ''),
                  selected:
                      row.entryUnit.isNotEmpty &&
                      row.entryUnit == row.packageUnit,
                  onSelected: (_) {
                    row.switchEntryUnit(row.packageUnit ?? '');
                    onChanged();
                  },
                ),
              ],
            ),
          ],
          if (errors.unit != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                errors.unit!,
                style: TextStyle(color: theme.colorScheme.error, height: 1.6),
              ),
            ),
          ...entryUnitHints(
            theme: theme,
            baseUnit: row.baseUnit,
            packageUnit: row.packageUnit,
            packageSize: row.packageSize,
            entryUnit: row.entryUnit,
            priceKept: row.entryPriceKept,
          ),
          if (showStockHint && row.product != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                negativeStock
                    ? '当前库存 $estimated（打开本页时），本单会按负库存记账（成本按最近入库价）'
                    : local == 0
                    ? '当前库存 $snapshot（打开本页时）'
                    : '当前库存 $estimated（打开本页时；权威 $snapshot，'
                          '本地未同步 ${local > 0 ? '+' : ''}$local）',
                style: TextStyle(
                  height: 1.6,
                  fontSize: 12,
                  color: negativeStock
                      ? theme.colorScheme.error
                      : theme.textTheme.bodySmall?.color,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

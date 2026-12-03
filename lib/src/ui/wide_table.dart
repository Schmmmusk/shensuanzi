/// **通用宽屏表格**（提案 66）：表头 + 数据行，列宽按 `flex` 分配。
///
/// ## 为什么抽出来
///
/// 提案 66 要改 5 个列表页（单据 / 库存 / 详情 / 账户 / 往来）。上一轮开单三页
/// 是「同构复制」，结果是同一处 bug 要改三遍（纪律 18 的高发区）。
/// 这一轮**只留一份实现**，各页只提供"每列放什么"。
///
/// ## 与开单页 `LineTableHeader` 的关系
///
/// 那份是**明细行专用**（列名与列宽写死在 `_TableCols`）。这里要的是**通用**版本，
/// 所以只抄"长什么样"，不抄"列是什么"——两处并存是刻意的：
/// 合并成一个反而会把明细行的常量泄漏到列表页。
library;

import 'package:flutter/material.dart';

/// 一列的宽度权重与对齐方式。
class WideCol {
  const WideCol(this.flex, {this.align = TextAlign.left});

  final int flex;
  final TextAlign align;
}

/// 表格的一格：[child] 由页面给，宽度按 [col] 分配。
///
/// ⚠️ 文本类 cell **必须自己带 `maxLines` + `overflow`**：表格不会帮你省略，
/// 这也是为什么"单号列必须 ellipsis"要写在页面侧（各列语义不同）。
class WideCell {
  const WideCell(this.child, this.col);

  final Widget child;
  final WideCol col;
}

/// 列间距（与 `LineTableHeader` 同值，两套表看起来是同一个表格家族）。
const double kWideTableGap = 8;

double _hPad(BuildContext context) => 12;

/// 表格头：浅灰小字，底部一条分隔线。
class WideTableHeader extends StatelessWidget {
  const WideTableHeader({super.key, required this.cells, this.keySuffix});

  final List<WideCell> cells;

  /// 给表头一个可寻址的后缀（测试用 `Key('wide-table-header-$suffix')`）。
  final String? keySuffix;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final TextStyle style = TextStyle(
      height: 1.6,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      color: theme.textTheme.bodySmall?.color,
    );
    return Container(
      key: Key('wide-table-header-${keySuffix ?? 'default'}'),
      padding: EdgeInsets.only(
        left: _hPad(context),
        right: _hPad(context),
        top: 6,
        bottom: 6,
      ),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(
          alpha: 0.35,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: <Widget>[
          for (int i = 0; i < cells.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: kWideTableGap),
            Expanded(
              flex: cells[i].col.flex,
              child: DefaultTextStyle.merge(
                style: style,
                textAlign: cells[i].col.align,
                child: Align(
                  alignment: cells[i].col.align == TextAlign.right
                      ? Alignment.centerRight
                      : Alignment.centerLeft,
                  child: cells[i].child,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 表格的一行：可选点击、可选高亮（负库存 / 未结用）。
class WideTableRow extends StatelessWidget {
  const WideTableRow({
    super.key,
    required this.cells,
    this.onTap,
    this.highlight,
  });

  final List<WideCell> cells;

  /// `null` = 不可点（与卡片版的判定同源，各页自己传）
  final VoidCallback? onTap;

  /// 行底色（例如负库存的浅红）
  final Color? highlight;

  @override
  Widget build(BuildContext context) {
    final Widget content = Padding(
      padding: EdgeInsets.symmetric(horizontal: _hPad(context), vertical: 10),
      child: Row(
        // 2026-12-03：某列文字变长（如商品摘要）时，行高由最高的那格决定 ——
        // **金额 / 状态必须竖直居中**，不能跟着顶部对齐往上跑。
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          for (int i = 0; i < cells.length; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: kWideTableGap),
            Expanded(
              flex: cells[i].col.flex,
              child: Align(
                alignment: cells[i].col.align == TextAlign.right
                    ? Alignment.centerRight
                    : Alignment.centerLeft,
                child: cells[i].child,
              ),
            ),
          ],
        ],
      ),
    );

    final Widget painted = highlight == null
        ? content
        : ColoredBox(color: highlight!, child: content);

    if (onTap == null) return painted;
    return InkWell(onTap: onTap, child: painted);
  }
}

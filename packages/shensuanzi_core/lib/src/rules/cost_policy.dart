import '../dao/ledger_dao.dart';
import '../models/document.dart';
import '../models/document_line.dart';
import '../reject_code.dart';
import '../util/money.dart';
import 'rule_rejection.dart';

/// 库存成本口径（`docs/data_model.md` §3.3 / §六）。
///
/// 核心结论：**`total_cost` 是真相，`unit_cost` 只是派生展示值。**
/// 这样出库成本精确、无累积误差，毛利 = `SUM(销售额) - SUM(出库 total_cost)` 可重放。
///
/// 提取为独立类的理由：RULE-002 / 003 / 007 / 008 / 009 都要用它，
/// 口径只允许有一处实现。
class CostPolicy {
  CostPolicy(this._stock);

  final StockLedgerDao _stock;

  /// **入库成本** = **该行的 [`DocumentLine.amount`]**
  /// （v3 口径：`amount` 是这一行真正发生多少钱的真相，让价已含在内；
  /// 见 `docs/data_model.md` §3.2 第 5/6 条）。
  ///
  /// ⚠️ **不再是 `quantity × unit_price`**（v2 口径）—— `unit_price` 自 v3 起
  /// 是派生展示值（= `round(amount / quantity)`），拿它重算会有舍入差、
  /// 且让价信息会丢失。收整个 [DocumentLine] 而不是裸数字，
  /// 就是让签名本身挡住「`qty × unit_price` 重算一遍」的旧写法回流。
  int inboundCost(DocumentLine line) => line.amount;

  /// **出库成本**（也用于盘亏）。[quantity] 为**负数**。
  ///
  /// - 账面数量 > 0：时点加权平均 →
  ///   `round_half_up(库存总成本 × 出库数量 / 库存数量)`
  /// - 账面数量 ≤ 0（负库存出库）：`最近一次入库 unit_cost × 出库数量`；
  ///   无入库历史时记 0
  int outboundCost({required String productId, required int quantity}) {
    if (quantity == 0) return 0;
    final StockCostSnapshot snapshot = _stock.costSnapshotOf(productId);
    if (snapshot.quantity > 0) {
      return Money.multiplyDivideRoundHalfUp(
        snapshot.totalCost,
        quantity,
        snapshot.quantity,
      );
    }
    return Money.multiplyDivideRoundHalfUp(
      _stock.lastInboundUnitCost(productId) ?? 0,
      quantity,
      1,
    );
  }

  /// **盘盈成本**（同入库口径，用当前加权均价）。[quantity] 为**正数**。
  ///
  /// ⚠️ 账面数量 ≤ 0 且无入库历史时，加权均价无定义，按 0 处理 ——
  /// 该边界已于 `docs/reply_review.md` R-8 裁定：**按加权均价实现**（现行为即裁定结果）。
  int surplusCost({required String productId, required int quantity}) {
    if (quantity == 0) return 0;
    final StockCostSnapshot snapshot = _stock.costSnapshotOf(productId);
    if (snapshot.quantity > 0) {
      final int unit = Money.divideRoundHalfUp(
        snapshot.totalCost,
        snapshot.quantity,
      );
      return Money.multiplyDivideRoundHalfUp(unit, quantity, 1);
    }
    return Money.multiplyDivideRoundHalfUp(
      _stock.lastInboundUnitCost(productId) ?? 0,
      quantity,
      1,
    );
  }

  /// **退货成本** —— 原单比例**精确回退**（R-11 裁定 · 方案 A）。
  ///
  /// 算法与约束见 `docs/data_model.md` §3.3「退货的成本分摊」。三个要点：
  ///
  /// 1. 分子分母都取自**原单**该商品的流水聚合，比值按**累计退货量**计算
  /// 2. 本次 = `累计分摊 − 已分摊`，**不是**「本次单独分摊」——
  ///    这样多次退货之和精确等于应分摊总额（余数由最后一次自动吸收）
  /// 3. 分子分母一律取**绝对值**，最后由 [returnType] 决定符号 ——
  ///    因为原单为 `sale` 时其流水为负、为 `purchase` 时为正，
  ///    取绝对值能让同一段代码对两者都成立（符号见 §3.3「符号约定」）
  ///
  /// [returnQuantity] 为本次退货量（**正数**）。返回值符号与 `stock_ledger.quantity`
  /// 一致：`sale_return` 为正（货回库），`purchase_return` 为负（货出库）。
  ///
  /// **累计退货量超过原单量**时抛 [RuleRejection]（码
  /// [RejectCode.returnExceedsOriginal]），由 `RuleEngine` 捕获后整单拒绝。
  ///
  /// ⚠️ 它是**业务拒绝**而不是内部 bug（#22 裁定的分流）：用户**能改**
  /// —— 少退一点。所以文案要说「怎么办」，不写「哪里错了」。
  /// 而且它是**状态相关**的：界面的前置拦截（`quotasFor`）只能尽力，
  /// 多端并发退货时仍会命中。
  int returnCost({
    required String refDocId,
    required String productId,
    required int returnQuantity,
    required DocType returnType,
  }) {
    if (returnQuantity <= 0) {
      throw StateError('退货量必须为正数，实际 $returnQuantity');
    }

    final StockCostSnapshot? original = _stock.documentProductFlow(
      documentId: refDocId,
      productId: productId,
    );
    if (original == null) {
      throw StateError('原单 $refDocId 没有商品 $productId 的库存流水，无法分摊退货成本');
    }
    final int originalQty = original.quantity.abs();
    final int originalCost = original.totalCost.abs();
    if (originalQty == 0) {
      throw StateError('原单 $refDocId 的商品 $productId 数量为 0，无法分摊退货成本');
    }

    final StockCostSnapshot prior = _stock.returnedFlow(
      refDocId: refDocId,
      productId: productId,
      returnType: returnType,
    );
    final int priorQty = prior.quantity.abs();
    final int priorCost = prior.totalCost.abs();

    if (returnQuantity > originalQty - priorQty) {
      final cumulativeQty = BigInt.from(priorQty) + BigInt.from(returnQuantity);
      throw RuleRejection(
        // 3c-16（2026-10-24）：**不写单位** —— 规则层不知道这件商品按瓶还是按箱
        // 录的；单位化文案统一走 `ReturnLineDraft.validate`（那里有 baseUnit）。
        '这次要退的数量超过了原单剩的（原单共 $originalQty、'
        '算上这次累计 $cumulativeQty）。请把数量改小后再退。',
        code: RejectCode.returnExceedsOriginal,
        detail:
            '累计退货量 $cumulativeQty 超过原单量 $originalQty'
            '（原单 $refDocId，商品 $productId）',
      );
    }

    final int cumulativeShare = Money.multiplyDivideRoundHalfUp(
      originalCost,
      priorQty + returnQuantity,
      originalQty,
    );
    final int magnitude = cumulativeShare - priorCost;
    return returnType == DocType.saleReturn ? magnitude : -magnitude;
  }
}

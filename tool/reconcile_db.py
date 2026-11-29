#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""**合并前对账**：在真实库副本上跑一遍账本不变式（2026-11-29）。

## 为什么需要它

`p0-p2-erp-fixes` 改的是**账本 / 库存 / 同步**（退货额度、在途库存回退、分页拉取）。
测试全绿只证明"新代码自己一致"，**不证明旧库里的历史数据没被旧 bug 污染**。

所以这个脚本干两件事：
1. **基线条目**：库存 / 资金 / 往来 / 核销 的汇总（合并前后应当**完全一致**）；
2. **违规扫描**：把 PR 声称修掉的几类问题，**在真实数据里找实例** ——
   找到 = bug 真实发生过（PR 该合）；找不到 ≠ bug 不存在（只是这份库没踩到）。

⚠️ **只读**。传进来的库会被复制到临时目录再查，原库一个字节都不碰。
⚠️ 不判断"哪边对"，只把事实列出来，由人裁。

用法：
    python tool/reconcile_db.py --db D:/shensuanzi/perfbench.db
    python tool/reconcile_db.py --db <库> --json out.json
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sqlite3
import sys
import tempfile

# ---------------------------------------------------------------- 不变式查询

# 每条 = (键, SQL, 说明)。SQL 一律返回单行单列（int）。
BASELINE = [
    (
        "stock_lines",
        "SELECT COUNT(*) FROM stock_ledger",
        "库存流水行数",
    ),
    (
        "stock_quantity_sum",
        "SELECT COALESCE(SUM(quantity), 0) FROM stock_ledger",
        "库存合计（件）",
    ),
    (
        "stock_cost_sum",
        "SELECT COALESCE(SUM(total_cost), 0) FROM stock_ledger",
        "库存成本合计（分）",
    ),
    (
        "money_ledger_sum",
        "SELECT COALESCE(SUM(amount), 0) FROM money_ledger",
        "资金流水合计（分）",
    ),
    (
        "account_balance_sum",
        "SELECT COALESCE(SUM(initial_balance), 0) FROM accounts",
        "账户期初合计（分）",
    ),
    (
        "party_ledger_sum",
        "SELECT COALESCE(SUM(amount), 0) FROM party_ledger",
        "往来流水合计（分）",
    ),
    (
        "settlement_sum",
        "SELECT COALESCE(SUM(amount), 0) FROM settlements",
        "核销合计（分）",
    ),
    (
        "documents",
        "SELECT COUNT(*) FROM documents",
        "单据数",
    ),
    (
        "document_lines",
        "SELECT COUNT(*) FROM document_lines",
        "明细行数",
    ),
    (
        "return_docs",
        "SELECT COUNT(*) FROM documents "
        "WHERE doc_type IN ('sale_return', 'purchase_return')",
        "退货单数（样本量：0 ⇒ 退货类扫描没有意义）",
    ),
]

# 每条 = (键, SQL, 说明)。SQL 返回违规行（最多取前 5 条样本 + 计数）。
VIOLATIONS = [
    (
        "return_over_amount",
        """
        SELECT d.id, d.doc_no, d.total_amount, SUM(rl.amount)
          FROM documents d
          JOIN document_lines rl ON rl.document_id IN (
                SELECT id FROM documents
                 WHERE ref_doc_id = d.id
                   AND doc_type IN ('sale_return', 'purchase_return')
          )
         GROUP BY d.id
        HAVING SUM(rl.amount) > d.total_amount
        """,
        "**退货金额超过原单**（PR 修的就是这条）",
    ),
    (
        "settlement_over_target",
        """
        SELECT s.target_doc_id, SUM(s.amount), d.total_amount
          FROM settlements s
          JOIN documents d ON d.id = s.target_doc_id
         GROUP BY s.target_doc_id
        HAVING SUM(s.amount) > d.total_amount
        """,
        "**核销超过目标单据金额**",
    ),
    (
        "paid_amount_mismatch",
        """
        SELECT d.id, d.paid_amount,
               COALESCE((SELECT SUM(amount) FROM settlements
                          WHERE target_doc_id = d.id), 0)
          FROM documents d
         WHERE d.doc_type IN ('sale', 'purchase', 'delivery')
           AND d.paid_amount <> COALESCE(
                 (SELECT SUM(amount) FROM settlements
                   WHERE target_doc_id = d.id), 0)
        """,
        "**缓存 `paid_amount` 与核销合计不一致**",
    ),
    (
        "orphan_ledger",
        """
        SELECT kind, cnt FROM (
          SELECT 'stock' AS kind, COUNT(*) AS cnt FROM stock_ledger l
           WHERE NOT EXISTS (SELECT 1 FROM documents d WHERE d.id = l.document_id)
          UNION ALL
          SELECT 'money', COUNT(*) FROM money_ledger l
           WHERE NOT EXISTS (SELECT 1 FROM documents d WHERE d.id = l.document_id)
          UNION ALL
          SELECT 'party', COUNT(*) FROM party_ledger l
           WHERE NOT EXISTS (SELECT 1 FROM documents d WHERE d.id = l.document_id)
        ) WHERE cnt > 0
        """,
        "**流水挂在不存在单据上**（悬空引用）",
    ),
    (
        "multi_line_return",
        """
        SELECT d.ref_doc_id, rl.product_id, COUNT(*) AS lines
          FROM document_lines rl
          JOIN documents d ON d.id = rl.document_id
         WHERE d.doc_type IN ('sale_return', 'purchase_return')
         GROUP BY d.ref_doc_id, rl.product_id
        HAVING COUNT(*) > 1
        """,
        "**同一退货单里同商品多行**（PR 的「额度按商品聚合」针对的就是这个场景）",
    ),

]


def _copy_db(src: str) -> str:
    """复制到临时目录 —— 原库只读，绝不在原库上跑查询。"""
    workdir = tempfile.mkdtemp(prefix="reconcile_")
    dst = os.path.join(workdir, os.path.basename(src))
    shutil.copy2(src, dst)
    # WAL / SHM 一起带走，否则可能读到不完整状态
    for suffix in ("-wal", "-shm"):
        if os.path.exists(src + suffix):
            shutil.copy2(src + suffix, dst + suffix)
    return dst


def run(db_path: str) -> dict:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    out: dict = {"db": os.path.basename(db_path), "baseline": {}, "violations": {}}
    try:
        for key, sql, note in BASELINE:
            try:
                row = conn.execute(sql).fetchone()
                out["baseline"][key] = {
                    "value": row[0] if row else None,
                    "note": note,
                }
            except sqlite3.Error as exc:
                out["baseline"][key] = {"error": str(exc), "note": note}

        for key, sql, note in VIOLATIONS:
            try:
                rows = conn.execute(sql).fetchall()
                sample = [list(r) for r in rows[:5]]
                out["violations"][key] = {
                    "count": len(rows),
                    "sample": sample,
                    "note": note,
                }
            except sqlite3.Error as exc:
                out["violations"][key] = {"error": str(exc), "note": note}
    finally:
        conn.close()
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="合并前对账（只读，自动复制库）")
    ap.add_argument("--db", required=True, help="真实库路径")
    ap.add_argument("--json", help="把结果写成 JSON（便于合并前后逐项 diff）")
    args = ap.parse_args()

    if not os.path.exists(args.db):
        print(f"库不存在：{args.db}")
        return 2

    copy = _copy_db(args.db)
    result = run(copy)

    print(f"# 对账报告：{result['db']}")
    print()
    print("## 一、基线（合并前后必须一致）")
    print()
    print("| 键 | 值 | 说明 |")
    print("|---|---|---|")
    for key, item in result["baseline"].items():
        val = item.get("value", f"ERR: {item.get('error')}")
        print(f"| `{key}` | {val} | {item['note']} |")

    print()
    print("## 二、违规扫描（找到 = 旧 bug 真实发生过）")
    print()
    print("| 检查 | 命中行数 | 说明 |")
    print("|---|---|---|")
    for key, item in result["violations"].items():
        cnt = item.get("count", f"ERR: {item.get('error')}")
        print(f"| `{key}` | {cnt} | {item['note']} |")
        for row in item.get("sample", [])[:3]:
            print(f"|  ↳ 样本 | `{row}` | |")

    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(result, fh, ensure_ascii=False, indent=2)
        print()
        print(f"JSON 已写入：{args.json}")

    # 清理临时副本
    shutil.rmtree(os.path.dirname(copy), ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())

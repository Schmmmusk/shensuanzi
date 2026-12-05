/// **期末对账**（提案 67 / 2026-12-04）。
///
/// ## 它是什么
///
/// 选一段时间，把四类真相（**库存 / 资金 / 往来 / 核销**）按期间切开，
/// 检查「期初 + 本期发生 = 期末」是否成立，并扫六类已知会把账搞坏的形态。
/// 产出是**一份体检报告**，不是自动修账。
///
/// ## 绝对只读（用户死命令）
///
/// 这个类只发 `SELECT`，**一行写都没有**：不写日志、不写标记、不建表。
/// 调用方（页面）另用 `Db.openReadOnly` 打开库（`PRAGMA query_only = ON`），
/// 双保险 —— 就算这里写错了，SQLite 也会拒绝。
/// 测试直接比对**库文件的字节**（`length` + 内容哈希）跑前跑后一致。
///
/// ## 为什么期初/期末能"对不上"
///
/// 四张流水表都按 `document_id` 归到某张单据，而期间是**单据的业务日**。
/// 若某条流水挂不上单据（孤儿行）或单据没有业务日，它既不属于期初也不属于本期，
/// 却仍然算进期末 ⇒ 等式破。**破得对**：那正是要报出来的账。
library;

import 'dart:convert';

import '../db/database.dart';
import '../db/schema.dart';
import '../models/document.dart' show businessDayOf;
import '../util/money.dart';

/// 四类真相（与 `Agents.md` §三 一一对应）
enum ReconcileCheck { stock, money, party, settlement }

/// 一节对账：期初 / 本期发生 / 期末。
class ReconcileSection {
  const ReconcileSection({
    required this.check,
    required this.title,
    required this.unit,
    required this.opening,
    required this.change,
    required this.closing,
    required this.diffCount,
    this.unattributed = 0,
  });

  final ReconcileCheck check;
  final String title;

  /// `件` 或 `元`（决定 UI 怎么格式化）
  final String unit;
  final int opening;
  final int change;
  final int closing;

  /// 这一节里被发现的问题条数（0 = 干净）
  final int diffCount;

  /// 归不进任何期间的流水行数（单据不存在 / 单据缺业务日）。
  /// 与「期初 + 本期 ≠ 期末」相比，这个数**能直接定位**问题。
  final int unattributed;

  /// 期间切分闭合：期初 + 本期 == 期末，**且没有归不进期间的流水**。
  bool get closed => opening + change == closing && unattributed == 0;
  bool get ok => closed && diffCount == 0;
}

/// 一条差异。`code` 是提案里约定的六种之一。
class ReconcileDiff {
  const ReconcileDiff({
    required this.code,
    required this.title,
    required this.detail,
    this.docNo,
    this.documentId,
  });

  /// `stock_mismatch` / `money_mismatch` / `party_mismatch` /
  /// `settlement_mismatch` / `orphan_ledger` / `over_settled`
  final String code;

  /// 人话标题（「某商品库存合计对不上」这类）
  final String title;

  /// **说差多少**，不说"数据错误"（用户 2026-12-03 裁定）
  final String detail;

  final String? docNo;

  /// 有值 ⇒ UI 给一个「查看单据」的入口
  final String? documentId;

  Map<String, Object?> toRow() => <String, Object?>{
    'code': code,
    'title': title,
    'detail': detail,
    'doc_no': docNo ?? '',
  };
}

/// 一份对账报告。
class ReconcileReport {
  const ReconcileReport({
    required this.startDay,
    required this.endDay,
    required this.sections,
    required this.diffs,
    required this.documentCount,
    required this.lineCount,
    this.zeroCostOutboundRows = 0,
  });

  /// 期间（业务日序号，见 `businessDayOf`）
  final int startDay;
  final int endDay;
  final List<ReconcileSection> sections;
  final List<ReconcileDiff> diffs;
  final int documentCount;
  final int lineCount;

  /// 区间内**零成本出库**的行数（卖出去了，但账上没货 / 没成本记录）。
  ///
  /// ⚠️ 它**不是差异**（2026-12-05 用户裁定「折中方案」）：
  /// 账本身没算错，只是成本没录 —— 所以只在页面上给一句提示，不进 [diffs]，
  /// 也不影响 [ok]。判据与概览页毛利提示同一个（`countZeroCostOutbound`）。
  final int zeroCostOutboundRows;

  bool get ok => diffs.isEmpty;

  /// 导出用的表：中文表头、一行一项（`ExportTable` 的 `rows` 形状）
  List<List<String>> get csvRows {
    final List<List<String>> rows = <List<String>>[
      <String>['期间', _dayLabel(startDay), _dayLabel(endDay)],
      <String>[],
      <String>['项目', '期初', '本期发生', '期末', '状态'],
    ];
    for (final ReconcileSection s in sections) {
      rows.add(<String>[
        s.title,
        _num(s.opening, s.unit),
        _num(s.change, s.unit),
        _num(s.closing, s.unit),
        s.ok ? '对得上' : '有差异',
      ]);
    }
    rows.add(<String>[]);
    rows.add(<String>['检查项', '问题', '说明', '单号']);
    if (diffs.isEmpty) {
      rows.add(<String>['—', '无', '账是对得上的', '']);
    } else {
      for (final ReconcileDiff d in diffs) {
        rows.add(<String>[d.code, d.title, d.detail, d.docNo ?? '']);
      }
    }
    return rows;
  }
}

String _dayLabel(int day) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(
    day * 86400000,
    isUtc: true,
  );
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}

String _num(int value, String unit) =>
    unit == '元' ? '¥${Money.format(value)}' : '$value';

/// 对账执行器。**只读**。
class ReconcileService {
  ReconcileService(this._db);

  final Db _db;

  /// 跑一次对账。
  ///
  /// [startDay] / [endDay] 是**业务日序号**（含两端），与营收/毛利同一口径。
  ReconcileReport run({required int startDay, required int endDay}) {
    final List<ReconcileDiff> diffs = <ReconcileDiff>[];

    // ---- 六类扫描（顺序稳定，便于测试与阅读）----
    final List<ReconcileDiff> orphan = _orphanLedger();
    final List<ReconcileDiff> moneyDocs = _moneyDocMismatch();
    final List<ReconcileDiff> settlement = _settlementMismatch();
    final List<ReconcileDiff> overSettled = _overSettled();
    final List<ReconcileDiff> party = _partyMismatch();
    diffs
      ..addAll(orphan)
      ..addAll(moneyDocs)
      ..addAll(settlement)
      ..addAll(overSettled)
      ..addAll(party);

    // ---- 四节汇总（期初 / 本期 / 期末）----
    final List<ReconcileSection> sections = <ReconcileSection>[
      _section(
        check: ReconcileCheck.stock,
        title: '库存',
        unit: '件',
        table: 'stock_ledger',
        column: 'quantity',
        addInitial: false,
        startDay: startDay,
        endDay: endDay,
      ),
      _section(
        check: ReconcileCheck.money,
        title: '资金',
        unit: '元',
        table: 'money_ledger',
        column: 'amount',
        addInitial: true,
        startDay: startDay,
        endDay: endDay,
      ),
      _section(
        check: ReconcileCheck.party,
        title: '往来',
        unit: '元',
        table: 'party_ledger',
        column: 'amount',
        addInitial: false,
        startDay: startDay,
        endDay: endDay,
      ),
      _section(
        check: ReconcileCheck.settlement,
        title: '核销',
        unit: '元',
        table: 'settlements',
        column: 'amount',
        // ⚠️ 核销表的单据列是 `receipt_doc_id`（不是 document_id）
        docColumn: 'receipt_doc_id',
        addInitial: false,
        startDay: startDay,
        endDay: endDay,
      ),
    ];

    // 期初+本期 ≠ 期末 ⇒ 有流水归不进任何期间（孤儿 / 缺业务日）
    final List<ReconcileSection> unclosed = sections
        .where((ReconcileSection s) => !s.closed)
        .toList(growable: false);
    for (final ReconcileSection s in unclosed) {
      diffs.add(
        ReconcileDiff(
          code: switch (s.check) {
            ReconcileCheck.stock => 'stock_mismatch',
            ReconcileCheck.money => 'money_mismatch',
            ReconcileCheck.party => 'party_mismatch',
            ReconcileCheck.settlement => 'settlement_mismatch',
          },
          title: '${s.title}的期间切分不闭合',
          detail:
              '期初 ${_num(s.opening, s.unit)} + 本期 ${_num(s.change, s.unit)} '
              '≠ 期末 ${_num(s.closing, s.unit)}，'
              '差 ${_num(s.closing - s.opening - s.change, s.unit)}'
              '（有 ${s.unattributed} 行流水挂不上单据，或单据缺业务日）',
        ),
      );
    }

    // 每节的差异数：统计 code 前缀匹配的那几类
    ReconcileSection withCount(ReconcileSection s) {
      final int count = diffs
          .where((ReconcileDiff d) => _codeMatchesSection(d.code, s.check))
          .length;
      return ReconcileSection(
        check: s.check,
        title: s.title,
        unit: s.unit,
        opening: s.opening,
        change: s.change,
        closing: s.closing,
        diffCount: count,
        unattributed: s.unattributed,
      );
    }

    final int zeroCostRows =
        _db.raw
                .select(
                  '''
          SELECT COUNT(*) AS n FROM ${Schema.stockLedger} l
          JOIN ${Schema.documents} d ON d.id = l.document_id
          WHERE d.doc_type IN ('sale', 'delivery')
            AND d.business_day BETWEEN ? AND ?
            AND l.quantity < 0
            AND l.total_cost = 0
          ''',
                  <Object?>[startDay, endDay],
                )
                .first['n']!
            as int;

    final int docs =
        _db.raw.select('SELECT COUNT(*) c FROM ${Schema.documents}').first['c']!
            as int;
    final int lines =
        _db.raw
                .select('SELECT COUNT(*) c FROM ${Schema.documentLines}')
                .first['c']!
            as int;

    return ReconcileReport(
      startDay: startDay,
      endDay: endDay,
      sections: sections.map(withCount).toList(growable: false),
      diffs: List<ReconcileDiff>.unmodifiable(diffs),
      documentCount: docs,
      lineCount: lines,
      zeroCostOutboundRows: zeroCostRows,
    );
  }

  static bool _codeMatchesSection(String code, ReconcileCheck check) =>
      switch (check) {
        ReconcileCheck.stock => code == 'stock_mismatch',
        ReconcileCheck.money =>
          code == 'money_mismatch' || code == 'over_settled',
        ReconcileCheck.party => code == 'party_mismatch',
        ReconcileCheck.settlement =>
          code == 'settlement_mismatch' || code == 'orphan_ledger',
      };

  /// 一节的三段合计。
  ///
  /// 用 `LEFT JOIN documents` 而不是 `JOIN`：**挂不上单据的流水必须留在期末里**，
  /// 否则"期初 + 本期 = 期末"永远成立，孤儿行就藏住了（这正是要抓的东西）。
  ReconcileSection _section({
    required ReconcileCheck check,
    required String title,
    required String unit,
    required String table,
    required String column,
    required bool addInitial,
    String docColumn = 'document_id',
    required int startDay,
    required int endDay,
  }) {
    final Map<String, Object?> row = _db.raw
        .select(
          '''
      SELECT
        COALESCE(SUM(CASE WHEN d.business_day < ? THEN t.$column ELSE 0 END), 0) AS opening,
        COALESCE(SUM(CASE WHEN d.business_day BETWEEN ? AND ?
                          THEN t.$column ELSE 0 END), 0) AS change,
        -- ⚠️ 2026-12-05 用户实测抓到的 bug：原先是 SUM(全部行)，
        -- 查 12 月时会把 1 月的出库也算进「12 月期末」（80 件的库存被当成
        -- 12 月末应有 100 件）⇒ 历史期间天天误报差异。**必须带上界。**
        COALESCE(SUM(CASE WHEN d.business_day <= ?
                          THEN t.$column ELSE 0 END), 0) AS closing,
        -- 「归不进任何期间」的行：单据不见了，或单据没有业务日。
        -- 这类行既进不了期初也进不了本期，**正是要对账抓出来的**。
        COALESCE(SUM(CASE WHEN d.id IS NULL OR d.business_day IS NULL
                           THEN 1 ELSE 0 END), 0) AS orphan_rows
      FROM $table t
      LEFT JOIN ${Schema.documents} d ON d.id = t.$docColumn
      ''',
          <Object?>[startDay, startDay, endDay, endDay],
        )
        .first;

    int opening = row['opening']! as int;
    if (addInitial) {
      opening +=
          _db.raw
                  .select(
                    'SELECT COALESCE(SUM(initial_balance), 0) v FROM ${Schema.accounts}',
                  )
                  .first['v']!
              as int;
    }
    return ReconcileSection(
      check: check,
      title: title,
      unit: unit,
      opening: opening,
      change: row['change']! as int,
      unattributed: (row['orphan_rows']! as int),
      closing:
          (row['closing']! as int) +
          (addInitial
              ? (_db.raw
                        .select(
                          'SELECT COALESCE(SUM(initial_balance), 0) v FROM ${Schema.accounts}',
                        )
                        .first['v']!
                    as int)
              : 0),
      diffCount: 0,
    );
  }

  /// ① 孤儿流水：挂在不存在单据上的行（四张表一起）。
  List<ReconcileDiff> _orphanLedger() {
    // ⚠️ 核销表的单据列叫 `receipt_doc_id`（还有点 `target_doc_id`）——
    // 按 `document_id` 查会 prepare 失败（第一版就栽在这里）。
    const List<(String, String, String)> tables = <(String, String, String)>[
      ('stock_ledger', 'document_id', '库存'),
      ('money_ledger', 'document_id', '资金'),
      ('party_ledger', 'document_id', '往来'),
      ('settlements', 'receipt_doc_id', '核销'),
    ];
    final List<ReconcileDiff> out = <ReconcileDiff>[];
    for (final (String table, String col, String label) in tables) {
      final List<Map<String, Object?>> rows = _db.raw.select('''
        SELECT t.$col AS doc_id, COUNT(*) n
        FROM $table t
        LEFT JOIN ${Schema.documents} d ON d.id = t.$col
        WHERE d.id IS NULL
        GROUP BY t.$col
        ''');
      for (final Map<String, Object?> r in rows) {
        out.add(
          ReconcileDiff(
            code: 'orphan_ledger',
            title: '$label流水挂在找不到的单据上',
            detail: '${r['n']} 行流水的单据 id 是 ${r['doc_id']}，单据表里没有这张单',
            documentId: r['doc_id'] as String?,
          ),
        );
      }
    }
    // 核销还有**第二个关联方向**（2026-12-05 用户指出）：
    // `target_doc_id` 指向被核销的那张单，可为 NULL（预收 / 预付）。
    // NULL 是合法的，**只在非空时**校验它指的单还在不在。
    final List<Map<String, Object?>> targets = _db.raw.select('''
      SELECT s.target_doc_id AS doc_id, COUNT(*) n
      FROM ${Schema.settlements} s
      LEFT JOIN ${Schema.documents} d ON d.id = s.target_doc_id
      WHERE s.target_doc_id IS NOT NULL AND d.id IS NULL
      GROUP BY s.target_doc_id
      ''');
    for (final Map<String, Object?> r in targets) {
      out.add(
        ReconcileDiff(
          code: 'orphan_ledger',
          title: '核销指向的单据找不到了',
          detail: '${r['n']} 条核销记录的目标单据 id 是 ${r['doc_id']}，单据表里没有这张单',
          documentId: r['doc_id'] as String?,
        ),
      );
    }
    return out;
  }

  /// ② 收付款单金额 ≠ 它自己的资金流水合计。
  List<ReconcileDiff> _moneyDocMismatch() {
    final List<Map<String, Object?>> rows = _db.raw.select('''
      SELECT d.id, d.doc_no, d.doc_type, d.total_amount,
             COALESCE(SUM(m.amount), 0) flow
      FROM ${Schema.documents} d
      LEFT JOIN ${Schema.moneyLedger} m ON m.document_id = d.id
      WHERE d.doc_type IN ('receipt', 'payment')
      GROUP BY d.id
      HAVING flow != CASE WHEN d.doc_type = 'receipt'
                          THEN d.total_amount ELSE -d.total_amount END
      ''');
    return <ReconcileDiff>[
      for (final Map<String, Object?> r in rows)
        ReconcileDiff(
          code: 'money_mismatch',
          title: '收付款单与资金流水对不上',
          detail:
              '单据写 ${_num(r['total_amount']! as int, '元')}，'
              '流水合计 ${_num(r['flow']! as int, '元')}，'
              '差 ${_num((r['flow']! as int).abs() - (r['total_amount']! as int), '元')}',
          docNo: r['doc_no'] as String?,
          documentId: r['id'] as String?,
        ),
    ];
  }

  /// ③ 单据「已收付」缓存 ≠ 核销合计。
  List<ReconcileDiff> _settlementMismatch() {
    final List<Map<String, Object?>> rows = _db.raw.select('''
      SELECT d.id, d.doc_no, d.paid_amount, COALESCE(SUM(s.amount), 0) settled
      FROM ${Schema.documents} d
      LEFT JOIN ${Schema.settlements} s ON s.target_doc_id = d.id
      WHERE d.doc_type IN ('sale', 'purchase', 'delivery',
                           'sale_return', 'purchase_return')
      GROUP BY d.id
      HAVING settled != d.paid_amount
      ''');
    return <ReconcileDiff>[
      for (final Map<String, Object?> r in rows)
        ReconcileDiff(
          code: 'settlement_mismatch',
          title: '单据已收付与核销合计对不上',
          detail:
              '已记 ${_num(r['paid_amount']! as int, '元')}，'
              '核销 ${_num(r['settled']! as int, '元')}，'
              '差 ${_num((r['settled']! as int) - (r['paid_amount']! as int), '元')}',
          docNo: r['doc_no'] as String?,
          documentId: r['id'] as String?,
        ),
    ];
  }

  /// ④ 某张单被核销的金额超过它自己的金额。
  List<ReconcileDiff> _overSettled() {
    final List<Map<String, Object?>> rows = _db.raw.select('''
      SELECT d.id, d.doc_no, d.total_amount, COALESCE(SUM(s.amount), 0) settled
      FROM ${Schema.documents} d
      JOIN ${Schema.settlements} s ON s.target_doc_id = d.id
      GROUP BY d.id
      HAVING settled > d.total_amount
      ''');
    return <ReconcileDiff>[
      for (final Map<String, Object?> r in rows)
        ReconcileDiff(
          code: 'over_settled',
          title: '这张单被核销的金额超过它的金额',
          detail:
              '单据 ${_num(r['total_amount']! as int, '元')}，'
              '核销 ${_num(r['settled']! as int, '元')}，'
              '多出 ${_num((r['settled']! as int) - (r['total_amount']! as int), '元')}',
          docNo: r['doc_no'] as String?,
          documentId: r['id'] as String?,
        ),
    ];
  }

  /// ⑤ 往来方：台账余额 ≠ （未结应收 − 未结应付）。
  ///
  /// 这条与 `QueryDao.partyOpenAmounts()` 的恒等式同源（台账 §一百六十二 验过）。
  List<ReconcileDiff> _partyMismatch() {
    final List<Map<String, Object?>> rows = _db.raw.select('''
      SELECT p.id, p.name,
        (SELECT COALESCE(SUM(l.amount), 0) FROM ${Schema.partyLedger} l
          WHERE l.party_id = p.id) AS ledger,
        (SELECT COALESCE(SUM(CASE
            WHEN d.doc_type IN ('sale', 'delivery') THEN d.total_amount - d.paid_amount
            WHEN d.doc_type = 'sale_return' THEN -(d.total_amount - d.paid_amount)
            ELSE 0 END), 0)
          FROM ${Schema.documents} d WHERE d.party_id = p.id) -
        (SELECT COALESCE(SUM(CASE
            WHEN d.doc_type = 'purchase' THEN d.total_amount - d.paid_amount
            WHEN d.doc_type = 'purchase_return' THEN -(d.total_amount - d.paid_amount)
            ELSE 0 END), 0)
          FROM ${Schema.documents} d WHERE d.party_id = p.id) AS open_net
      FROM ${Schema.parties} p
      ''');
    return <ReconcileDiff>[
      for (final Map<String, Object?> r in rows)
        if (r['ledger'] != r['open_net'])
          ReconcileDiff(
            code: 'party_mismatch',
            title: '「${r['name']}」的往来余额与单据对不上',
            detail:
                '台账 ${_num(r['ledger']! as int, '元')}，'
                '按单据算 ${_num(r['open_net']! as int, '元')}，'
                '差 ${_num((r['ledger']! as int) - (r['open_net']! as int), '元')}',
          ),
    ];
  }
}

/// 供 UI 直接展示/导出：把报告拼成 CSV（中文表头）。
String reconcileCsv(ReconcileReport report) {
  final StringBuffer out = StringBuffer();
  for (final List<String> row in report.csvRows) {
    out.writeln(
      row
          .map((String cell) {
            if (cell.contains(',') ||
                cell.contains('"') ||
                cell.contains('\n')) {
              return '"${cell.replaceAll('"', '""')}"';
            }
            return cell;
          })
          .join(','),
    );
  }
  return out.toString();
}

/// 期间的三种预设（提案 67：默认「本月至今」）。
enum ReconcileRange { monthToDate, lastMonth, custom }

/// 把预设换算成业务日区间（含两端）。`now` 注入便于测试。
({int startDay, int endDay}) resolveRange(
  ReconcileRange range,
  DateTime now, {
  DateTime? customStart,
  DateTime? customEnd,
}) {
  int dayOf(DateTime d) =>
      businessDayOf(DateTime(d.year, d.month, d.day).millisecondsSinceEpoch);
  switch (range) {
    case ReconcileRange.monthToDate:
      return (
        startDay: dayOf(DateTime(now.year, now.month, 1)),
        endDay: dayOf(now),
      );
    case ReconcileRange.lastMonth:
      final DateTime first = DateTime(now.year, now.month - 1, 1);
      final DateTime last = DateTime(now.year, now.month, 0);
      return (startDay: dayOf(first), endDay: dayOf(last));
    case ReconcileRange.custom:
      final DateTime s = customStart ?? now;
      final DateTime e = customEnd ?? now;
      return (startDay: dayOf(s), endDay: dayOf(e));
  }
}

/// 期间名的中文标签（导出与页面标题共用）
String rangeLabel(ReconcileRange range) => switch (range) {
  ReconcileRange.monthToDate => '本月至今',
  ReconcileRange.lastMonth => '上月',
  ReconcileRange.custom => '自定义',
};

/// 便捷：把 CSV 转成字节（带 UTF-8 BOM，Excel 打开不乱码）。
List<int> reconcileCsvBytes(ReconcileReport report) => <int>[
  0xEF,
  0xBB,
  0xBF,
  ...utf8.encode(reconcileCsv(report)),
];

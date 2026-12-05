/// **期末对账**页（提案 67 / 2026-12-04）。
///
/// ## 只读是怎么保证的
///
/// 页面**不碰应用的主连接**：它用 `Db.openReadOnly(dbPath)` 单开一条
/// 只读连接（`PRAGMA query_only = ON`），跑完立刻关掉。
/// 就算 core 里哪天手滑写了 INSERT，SQLite 也会直接拒绝 —— 双保险。
///
/// ## 判据在哪
///
/// 全部在 `ReconcileService`（core）。这个文件只做三件事：
/// 选期间、把报告画出来、导出 CSV。**没有一行 SQL。**
library;

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'app_colors.dart';

class ReconcilePage extends StatefulWidget {
  const ReconcilePage({
    super.key,
    required this.dbPath,
    this.exports,
    this.onOpenDocument,
    this.now,
  });

  final String dbPath;

  /// 导出入口（`null` = 不显示导出按钮，测试里常用）
  final ExportSink? exports;

  /// 点差异行进单据详情；`null` = 不可点
  final Future<void> Function(BuildContext context, String documentId)?
  onOpenDocument;

  /// 注入时钟（测试用）
  final DateTime Function()? now;

  @override
  State<ReconcilePage> createState() => _ReconcilePageState();
}

class _ReconcilePageState extends State<ReconcilePage> {
  ReconcileRange _range = ReconcileRange.monthToDate; // 默认「本月至今」
  DateTime? _customStart;
  DateTime? _customEnd;
  ReconcileReport? _report;
  Object? _failure;
  bool _running = false;
  bool _exporting = false;

  DateTime get _now => (widget.now ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _failure = null;
    });
    final ({int startDay, int endDay}) r = resolveRange(
      _range,
      _now,
      customStart: _customStart,
      customEnd: _customEnd,
    );
    try {
      final ReconcileReport report = await runReconcile(
        dbPath: widget.dbPath,
        startDay: r.startDay,
        endDay: r.endDay,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _running = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _failure = error;
        _running = false;
      });
    }
  }

  Future<void> _export() async {
    final ReconcileReport? report = _report;
    final ExportSink? sink = widget.exports;
    if (report == null || sink == null || _exporting) return;
    setState(() => _exporting = true);
    try {
      final ExportOutcome outcome = await sink.write(
        ExportTable(
          label: '期末对账',
          header: const <String>['项目', '期初', '本期发生', '期末', '状态'],
          rows: report.csvRows
              .map((List<String> r) => r.map((String c) => c).toList())
              .toList(),
        ),
      );
      if (!mounted) return;
      // `ExportOutcome` 是 sealed：成功 / 空 / 失败三种，逐一说人话
      final String msg = switch (outcome) {
        ExportSuccess(:final String path, :final int rowCount) =>
          '已导出 $rowCount 行到：$path',
        ExportEmpty() => '这段时间没有可导出的内容',
        ExportFailed(:final String reason) => '导出失败：$reason',
      };
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('期末对账'),
        actions: <Widget>[
          if (widget.exports != null)
            TextButton.icon(
              key: const Key('reconcile-export'),
              onPressed: _report == null || _exporting ? null : _export,
              icon: const Icon(Icons.ios_share, size: 18),
              label: Text(_exporting ? '导出中…' : '导出'),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: <Widget>[
          _rangeChips(theme),
          const SizedBox(height: 12),
          if (_running)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else if (_failure != null)
            _failureCard(theme)
          else if (_report != null) ...<Widget>[
            _verdictCard(theme, _report!),
            // 2026-12-05（用户裁定的折中方案）：**提示，不是差异**。
            // 账本身没算错，只是「卖出去的货没有成本记录」—— 这么说比报一条
            // 差异更准，也不会稀释真正的账实不符。
            if (_report!.zeroCostOutboundRows > 0)
              Padding(
                padding: const EdgeInsets.only(left: 4, right: 4, top: 8),
                child: Text(
                  '有商品没填进价、账上也没有库存就卖出去了'
                  '（本期间 ${_report!.zeroCostOutboundRows} 行），'
                  '请到库存页看看。',
                  key: const Key('reconcile-zero-cost-note'),
                  style: const TextStyle(
                    height: 1.6,
                    fontSize: 12,
                    color: AppColors.warningOrange,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            for (final ReconcileSection s in _report!.sections) ...<Widget>[
              _sectionCard(theme, s),
              const SizedBox(height: 8),
            ],
            if (_report!.diffs.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text('差异明细', style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              for (final ReconcileDiff d in _report!.diffs) _diffTile(theme, d),
            ],
            const SizedBox(height: 12),
            Text(
              '本页只读：跑对账不会改动任何数据（不写日志、不写标记）。'
              '口径：期间按单据业务日切分，'
              '库存 = 库存流水合计，资金 = 期初 + 资金流水，'
              '往来 = 往来台账，核销 = 核销合计。',
              style: TextStyle(
                height: 1.7,
                fontSize: 12,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 期间

  Widget _rangeChips(ThemeData theme) {
    Widget chip(ReconcileRange r, String label) => Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        key: Key('reconcile-range-${r.name}'),
        label: Text(label),
        selected: _range == r,
        onSelected: (_) {
          setState(() {
            _range = r;
            if (r == ReconcileRange.custom) {
              _customStart ??= DateTime(_now.year, _now.month, 1);
              _customEnd ??= _now;
            }
          });
          _run();
        },
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Wrap(
          children: <Widget>[
            chip(ReconcileRange.monthToDate, '本月至今'),
            chip(ReconcileRange.lastMonth, '上月'),
            chip(ReconcileRange.custom, '自定义'),
          ],
        ),
        if (_range == ReconcileRange.custom) ...<Widget>[
          const SizedBox(height: 4),
          Row(
            children: <Widget>[
              TextButton(
                key: const Key('reconcile-custom-start'),
                onPressed: () => _pickDate(isStart: true),
                child: Text(_dayText(_customStart)),
              ),
              const Text('→'),
              TextButton(
                key: const Key('reconcile-custom-end'),
                onPressed: () => _pickDate(isStart: false),
                child: Text(_dayText(_customEnd)),
              ),
            ],
          ),
        ],
      ],
    );
  }

  String _dayText(DateTime? d) =>
      d == null ? '选择日期' : '${d.year}-${_two(d.month)}-${_two(d.day)}';

  static String _two(int v) => v.toString().padLeft(2, '0');

  Future<void> _pickDate({required bool isStart}) async {
    final DateTime base = (isStart ? _customStart : _customEnd) ?? _now;
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: base,
      firstDate: DateTime(2000),
      lastDate: DateTime(_now.year + 1, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (isStart) {
        _customStart = picked;
      } else {
        _customEnd = picked;
      }
    });
    _run();
  }

  // ---------------------------------------------------------------- 结论

  Widget _verdictCard(ThemeData theme, ReconcileReport report) {
    final bool ok = report.ok;
    final Color color = ok ? const Color(0xFF2E7D32) : AppColors.warningOrange;
    return Card(
      color: color.withValues(alpha: 0.08),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              ok ? Icons.check_circle : Icons.error_outline,
              key: Key(ok ? 'reconcile-ok-icon' : 'reconcile-warn-icon'),
              size: ok ? 44 : 32,
              color: color,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    ok ? '账是对得上的' : '发现 ${report.diffs.length} 处差异',
                    key: const Key('reconcile-verdict'),
                    style: TextStyle(
                      height: 1.5,
                      fontSize: ok ? 20 : 16,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '期间 ${_periodText(report)} · '
                    '核查 ${report.documentCount} 张单据 / ${report.lineCount} 条明细',
                    style: TextStyle(
                      height: 1.6,
                      fontSize: 12,
                      color: theme.textTheme.bodySmall?.color,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _periodText(ReconcileReport r) =>
      '${_dayText(DateTime.fromMillisecondsSinceEpoch(r.startDay * 86400000))}'
      ' ~ '
      '${_dayText(DateTime.fromMillisecondsSinceEpoch(r.endDay * 86400000))}';

  Widget _sectionCard(ThemeData theme, ReconcileSection s) {
    final bool ok = s.ok;
    final Color color = ok ? const Color(0xFF2E7D32) : AppColors.warningOrange;
    String fmt(int v) => s.unit == '元' ? '¥${Money.format(v)}' : '$v ${s.unit}';
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Text(
                  s.title,
                  style: const TextStyle(
                    height: 1.6,
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                  ),
                ),
                const Spacer(),
                Icon(
                  ok ? Icons.check : Icons.warning_amber_rounded,
                  size: 18,
                  color: color,
                ),
                const SizedBox(width: 4),
                Text(
                  ok ? '对得上' : '${s.diffCount} 处差异',
                  key: Key('reconcile-section-${s.check.name}'),
                  style: TextStyle(height: 1.6, color: color, fontSize: 12),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '期初 ${fmt(s.opening)}  ＋  本期 ${fmt(s.change)}  ＝  '
              '期末 ${fmt(s.closing)}',
              style: TextStyle(
                height: 1.7,
                fontSize: 13,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _diffTile(ThemeData theme, ReconcileDiff d) {
    final bool canOpen = widget.onOpenDocument != null && d.documentId != null;
    return Card(
      key: Key('reconcile-diff-${d.code}'),
      child: ListTile(
        leading: const Icon(
          Icons.report_problem_outlined,
          color: AppColors.warningOrange,
        ),
        title: Text(d.title, style: const TextStyle(height: 1.5)),
        subtitle: Text(
          d.detail,
          style: const TextStyle(height: 1.6, fontSize: 12),
        ),
        trailing: canOpen
            ? TextButton(
                key: Key('reconcile-open-${d.code}'),
                onPressed: () => widget.onOpenDocument!(context, d.documentId!),
                child: const Text('查看单据'),
              )
            : null,
      ),
    );
  }

  Widget _failureCard(ThemeData theme) => Card(
    color: theme.colorScheme.errorContainer,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '对账没能跑完',
            style: TextStyle(height: 1.6, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text("$_failure", style: const TextStyle(height: 1.6, fontSize: 12)),
          const SizedBox(height: 8),
          TextButton(
            key: const Key('reconcile-retry'),
            onPressed: _run,
            child: const Text('再试一次'),
          ),
        ],
      ),
    ),
  );
}

/// 在**只读连接**上跑一次对账（2026-12-04）。
///
/// 单独开 `Db.openReadOnly` 而不是复用应用主连接：`PRAGMA query_only = ON`
/// 让"写"在 SQLite 层就被拒 —— 比"我们保证不写"这种口头承诺硬。
Future<ReconcileReport> runReconcile({
  required String dbPath,
  required int startDay,
  required int endDay,
}) async {
  final Db db = Db.openReadOnly(dbPath);
  try {
    return ReconcileService(db).run(startDay: startDay, endDay: endDay);
  } finally {
    db.close();
  }
}

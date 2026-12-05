/// 概览页 —— 回答三个问题：**我的数据在哪**、**现在能不能用**、**数据安全吗**。
///
/// 这是落地页（左侧导航第一项）。刻意不塞业务数字：等核心闭环做完，
/// 这里才放「今日销售 / 库存告急 / 欠款」这类聚合（RULE-006 的查询已就绪）。
///
/// ## 裁定落点（`docs/reply_review.md` §AE-3 / §AE-5）
///
/// - **橙卡**（AE-3 的「两层机制」上层）：单次备份失败**静默**，但
///   「超过 3 天没成功备份」必须在**用户不会主动打开设置页**的地方说出来 ——
///   概览页原本就是启动落地页，它有这个位置优势。
/// - **文案与判定都来自纯 Dart**（`backupReminderText`）：这里只负责摆，
///   不造句、不算天数（`docs/ui_principles.md` §二）。
/// - **按钮防抖**（遗漏 11）：点下去立刻禁用 +「备份中…」—— 用户要确信
///   「我的操作被接受了」；服务侧的单飞是兜底，不是替代。
library;

import 'dart:async' show unawaited;
import 'dart:io' show Process;
import 'dart:isolate' show Isolate;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'balance_bars.dart';
import 'gross_margin_chart.dart';
import 'low_stock_card.dart';
import 'month_compare.dart';
import 'notice.dart';
import 'revenue_chart.dart';
import 'scaled.dart';
import 'page_width.dart';
import 'snapshot_cache.dart';
import 'shortage.dart';
import 'stock_top.dart';
import 'paint_first.dart';

/// 概览页一次算好的全部数字（`_OverviewPageState._load` 产出、缓存复用）。
class OverviewData {
  const OverviewData({
    required this.today,
    required this.receivables,
    required this.payables,
    required this.stockTop,
    required this.revenueRows,
    required this.marginRows,
    required this.hasZeroCostOutbound,
    required this.monthCompare,
    required this.fromDay,
    required this.toDay,
  });

  final OverviewSummary today;
  final ReceivablesSummary receivables;
  final PayablesSummary payables;
  final StockTopSummary stockTop;

  /// 按日营收（**可能含 30 天窗口外的天** —— 月度对比要上月同期；
  /// 营收卡自己按窗口裁）
  final List<RevenueDay> revenueRows;

  /// 按日毛利分项（N-a）。**只查 30 天窗口**，不像营收那样查宽 ——
  /// 毛利没有「月度对比」的需求，多查是白扫表。
  final List<GrossMarginDay> marginRows;

  /// 这段区间里**有没有出库成本为 0 的行**（2026-12-05）。
  /// `true` ⇒ 毛利卡下方补一句「毛利偏高」的弱提示；`false` ⇒ 不显示（不制造噪音）。
  final bool hasZeroCostOutbound;

  /// 本月至今 vs 上月同期
  final MonthCompare monthCompare;

  final int fromDay;
  final int toDay;
}

/// 提醒橙 —— **不用错误红**（可以不拦人的提醒一律橙色，
/// `docs/ui_principles.md` §1.3；与 `product_form_dialog.dart` 的内联提示同色）
const Color _noticeColor = Color(0xFFB45309);
const Color _noticeBackground = Color(0xFFFFF7ED);

/// 工作 isolate 的返回值：**只含纯数据**（core 的模型 + [OverviewData]）。
typedef OverviewSnapshot = ({OverviewData? data, ShortageSummary lowStock});

/// 在**工作 isolate** 里算概览的全部数字（2026-11-20，乙）。
///
/// ## 三条硬要求（评审 2026-11-20 §1，全部落在这里）
///
/// 1. **只读连接**（`Db.openReadOnly`）：不设 WAL、不跑迁移、`query_only = ON`
///    —— 一个「读」把库改了是最坏的事故；
/// 2. **单只读事务**：五张卡读同一个快照，否则「今日营收」与「应收」可能差一单；
/// 3. **用完即关**：连接不跨 isolate 传，也不留在工作 isolate 里。
///
/// ## 为什么收 `dbPath` 而不是 `QueryDao`
///
/// 连接（`Database`）不能跨 isolate。所以只能**按路径在新 isolate 里另开一条只读连接**
/// —— 这也是 `Db.openReadOnly` 存在的原因。
///
/// ⚠️ 前提：库已由主连接打开过（WAL 的 `-shm` 在），见 `Db.openReadOnly` 的注释。
Future<OverviewSnapshot> loadOverviewSnapshot({
  required String dbPath,
  required int chartDays,
  required bool wantLowStock,
  required bool wantDelta,
  int? nowMs,
}) => Isolate.run(
  () => _loadOverviewSync(
    dbPath: dbPath,
    chartDays: chartDays,
    wantLowStock: wantLowStock,
    wantDelta: wantDelta,
    nowMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
  ),
);

/// [loadOverviewSnapshot] 的同步实体（只在工作 isolate 里跑）。
OverviewSnapshot _loadOverviewSync({
  required String dbPath,
  required int chartDays,
  required bool wantLowStock,
  required bool wantDelta,
  required int nowMs,
}) {
  final Db db = Db.openReadOnly(dbPath);
  try {
    final QueryDao queries = QueryDao(db);
    final ProductService? products = wantLowStock ? ProductService(db) : null;
    // 手机的「未同步」影响与库存页同源（`StockDelta` 读 `sync_queue`，只读没问题）
    final StockDelta? delta = wantDelta
        ? StockDelta(db: db, queue: SyncQueueDao(db))
        : null;
    return db.readTransaction(() {
      // 两榜共用这一次扫描（裁定甲-a）
      final StockOverview stocks = queries.stockOverview();
      return (
        data: _buildOverview(
          q: queries,
          stocks: stocks,
          chartDays: chartDays,
          nowMs: nowMs,
        ),
        lowStock: _buildLowStock(
          q: queries,
          stocks: stocks,
          products: products,
          unsynced: delta?.unsyncedDelta() ?? const <String, int>{},
        ),
      );
    });
  } finally {
    db.close();
  }
}

/// 经营区要的数字。**空库 ⇒ `null`**（整块经营区不显示）。
///
/// 抽成顶层纯函数是为了「同步兜底」与「isolate」**用同一份实现** ——
/// 两处各写一遍，迟早一处改了另一处没改（纪律 18 的老坑）。
OverviewData? _buildOverview({
  required QueryDao q,
  required StockOverview stocks,
  required int chartDays,
  required int nowMs,
}) {
  if (!q.hasAnyDocument()) return null;

  // 业务日按**本地日**算 —— 与 `documents.business_day` 同一口径。
  // `nowMs` 由调用方给：isolate 与 UI 各算一次 `DateTime.now()` 会跨秒。
  final int toDay = businessDayOf(nowMs);
  final int fromDay = toDay - (chartDays - 1);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final DateTime dayStart = DateTime(now.year, now.month, now.day);

  // 月度对比的「上月同期」可能比 30 天更早（今天 31 日 ⇒ 要回到上月初），
  // 所以**一次查够两个窗口**，比查两次省一趟扫表。
  final MonthCompareWindow window = monthCompareWindow(toDay);
  final List<RevenueDay> wide = q.dailyRevenue(
    fromDay: window.priorFrom < fromDay ? window.priorFrom : fromDay,
    toDay: toDay,
  );

  return OverviewData(
    today: q.todaySummary(dayStart),
    receivables: q.receivablesSummary(),
    payables: q.payablesSummary(),
    stockTop: stocks.top,
    revenueRows: wide,
    marginRows: q.dailyGrossMargin(fromDay: fromDay, toDay: toDay),
    hasZeroCostOutbound: q
        .countZeroCostOutbound(fromDay: fromDay, toDay: toDay)
        .any,
    monthCompare: buildMonthCompare(rows: wide, window: window),
    fromDay: fromDay,
    toDay: toDay,
  );
}

/// 缺货榜（提案 61）。最贵的 `stockAggregates` 已由 [StockOverview] 一并算出，
/// 这里只补「在途」与「未同步」。
ShortageSummary _buildLowStock({
  required QueryDao q,
  required StockOverview stocks,
  required ProductService? products,
  required Map<String, int> unsynced,
}) {
  if (products == null) return ShortageSummary.none;
  // ⚠️ `listForExport`（不分页）而不是 `findAll()`（默认 limit 200）
  return computeShortage(
    products: products.listForExport(active: true),
    agg: stocks.agg,
    inTransit: q.inTransitByProduct(),
    unsynced: unsynced,
  );
}

class OverviewPage extends StatefulWidget {
  const OverviewPage({
    super.key,
    required this.dataDirectory,
    this.remoteVersion = 0,
    required this.backupDirectory,
    required this.schemaVersion,
    required this.databaseReady,
    this.shopName,
    this.backupReminder,
    this.onBackupNow,
    this.locationNote,
    this.mobileShell = false,
    this.queries,
    this.products,
    this.stockDelta,
    this.pendingMarks,
    this.onNavigate,
    this.onPriceLookup,
    this.monthComparePercent = false,
    this.dbPath,
    this.hasAccounts = true,
  });

  /// 有没有资金账户（`false` ⇒ 顶部给一张指路卡，点一下去「账户」页）。
  ///
  /// 默认 `true` = 不显示（老装配、测试不会突然多出一张卡）；
  /// 宿主（`AppShell`）按 `accounts.list()` 的真实结果传。
  final bool hasAccounts;

  /// 数据目录（用户选的，数据库就放在这里）
  final String dataDirectory;

  /// **库文件路径**（2026-11-20，乙）：给了它 ⇒ 查询进**工作 isolate**，
  /// 用只读连接 + 单只读事务算完再回来；`null` ⇒ 退回同步查询
  /// （内存库 / 测试单跑 / 库没开）。
  ///
  /// 为什么用路径而不是直接传 `Db`：连接不能跨 isolate。判据与
  /// `Db.openReadOnly` 的注释同源。
  final String? dbPath;

  /// 备份目录（数据目录的**兄弟目录**，见 `docs/data_directory.md` §八）
  final String backupDirectory;

  final int schemaVersion;

  /// 数据库是否已成功打开
  final bool databaseReady;

  /// 主机落库版本号（手机推上来单据 ⇒ 变了就重算，见 `app_shell.dart`）
  final int remoteVersion;

  /// 店名（设置页采集；空则显示「概览」，SC-2）
  final String? shopName;

  /// 月度对比用百分数（`+595%`）而不是倍数（`6.9 倍`）——
  /// 设置页可切，默认倍数
  final bool monthComparePercent;

  /// 备份提醒文案（`null` = 不需要提醒 → 不显示橙卡）。
  /// 由 `shensuanzi_app` 的 `backupReminderText` 给出 —— 与设置页红字同源
  final String? backupReminder;

  /// 「立即备份」；`null` = 备份不可用（库还没打开）→ 不显示按钮
  final Future<BackupOutcome> Function()? onBackupNow;

  /// **#32（2026-10-17 裁定甲）**：聚合查询（手机壳 = 镜像实例化，与
  /// stock_page 同源 —— app.dart 装配）。`null` = 不显示经营卡（库未开）。
  final QueryDao? queries;

  /// **提案 61**：缺货榜的商品全集（`listForExport(active: true)`）。
  ///
  /// ⚠️ 必须**不分页**：概览页要算出「第 201 个商品也缺货」，
  /// `findAll()` 默认 `limit: 200` 会让它静默消失（2026-10-27 同源事故）。
  /// `null` = 不显示缺货榜（库未开 / 测试不传）。
  final ProductService? products;

  /// **提案 61 决策 61-⑥**：本地未同步影响（手机壳才有；桌面 `null`）。
  ///
  /// 库存页早就在用它（「在店可售」），概览页从前没有 ⇒ 同一台手机上
  /// 「库存页说缺货、概览页说不缺」，同一个指标两套公式。
  final StockDelta? stockDelta;

  /// **#32（裁定④）**：手机壳「有 N 条未同步」的数据源（诚实口径 ——
  /// 镜像算不出未同步的金额，只如实报条数）。`null` = 不显示该行。
  final PendingMarks? pendingMarks;

  /// **#32（裁定③：快捷入口 = 高频动作）**：跳转回调（销售开单 / 采购入库 /
  /// 送货）。`null` = 不显示入口卡（测试/独立预览）。
  final void Function(String destinationId)? onNavigate;

  /// **查价**入口（真实诉求批 ③，2026-10-24，§CV·一百零四）。
  ///
  /// 家人（和替班看店的人）只需要「输入名字/扫码 → 看到大字售价」，
  /// 而库存页是为盘点对账设计的（四列信息）。所以单开一页，入口放这里。
  ///
  /// `null` = 不显示按钮（测试不传 ⇒ 既有用例逐字不变）。
  final VoidCallback? onPriceLookup;

  /// 「你的数据在」的显示文案（§BH·五 B1b 裁定 2：Android 私有目录用户
  /// 打不开，显示友好文案而非具体路径；路径挪到帮助页「关于」小字）。
  /// `null` = 显示真实路径（桌面行为，零变化）。
  final String? locationNote;

  /// 手机壳（底部导航）—— 只影响「从这里开始」那句指路文案
  /// （M05：手机上不能写「左边的功能列表」）。默认 `false` = 桌面。
  final bool mobileShell;

  @override
  State<OverviewPage> createState() => _OverviewPageState();
}

class _OverviewPageState extends State<OverviewPage> {
  bool _busy = false;

  /// 图表窗口：近 30 天（提案 54）
  static const int _chartDays = 30;

  /// **整页查询结果算一次就缓存**（用户审查 2026-10-30）。
  ///
  /// 从前这些查询直接写在 `build()` 里 —— 点一下「立即备份」会 `setState`
  /// 改 `_busy`、页面重建、于是**全历史聚合又跑一遍**（`stockTop` 是对整个
  /// `stock_ledger` 按商品分组再排序，`receivables/payables` 也是全历史）。
  ///
  /// 现在的时机：进入概览（`initState`）算一次；`queries` 换了（换库/重连）
  /// 重算。离开再回来会重建 State ⇒ 自动刷新 —— 壳用的是「按 destination
  /// 现建页面」，不是 `IndexedStack`（`app_shell.dart` 的 `appShellPage`）。
  OverviewData? _data;

  /// 缺货榜（提案 61）。**不进 `_load()`**：那张榜不依赖任何单据
  /// （判据是商品档案 + 库存流水 + 安全库存），而 `_load()` 在
  /// `hasAnyDocument() == false` 时整块返回 `null` —— 缺货榜若挂在里面，
  /// 「刚装上软件、建了商品、设了安全库存」的店就永远看不到它
  /// （那恰好是决策 4 引导卡要照顾的人）。
  ShortageSummary _lowStock = ShortageSummary.none;

  /// 载入中（乙，2026-11-20）：只有「进了 isolate 还没回来」这一种情况为真。
  ///
  /// 它是**三态之一**，另两态是「算完但空库」（`_data == null && !_pending` ⇒ 引导卡）
  /// 与「失败」（`_loadError != null`）。三态必须分开画 —— 混在一起就会
  /// 「查挂了」和「还在算」长得一样（比不加载更糟）。
  bool _pending = false;
  bool _locationExpanded = false;

  /// isolate 里抛出来的错误；`null` = 没出错。
  Object? _loadError;

  /// **正在刷新**（甲，2026-11-21）：命中了上次的快照、正在后台重算。
  ///
  /// 与 [_pending] 互斥：有快照 ⇒ 出数字 + 这一行小字；没快照 ⇒ 出载入态。
  /// 必须显示（评审要求）：否则用户看到的是「旧数字」，却不知道它还会变。
  bool _refreshing = false;

  /// **过期结果守卫**：每次发起 `++`，回写前比对。
  ///
  /// 换库 / 重连 / 镜像切换会让 `queries` 变，旧那一趟可能还在跑 ——
  /// 它回来时版本号已经对不上，直接丢弃（否则新库的数字被旧库的覆盖）。
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _restoreSnapshot();
    // `notify: false` —— initState 里不需要 setState（还没有可重建的帧）
    _reload(notify: false);
  }

  /// 甲（2026-11-21）：先把上次算好的画面画出来，**但仍然会重算**。
  ///
  /// 边界与理由见 `snapshot_cache.dart` 头注释（评审三条：仍重算 / 提示刷新 /
  /// 单据页按筛选同键）。
  void _restoreSnapshot() {
    final String? path = widget.dbPath;
    if (path == null) return;
    final OverviewSnapshot? cached = snapshotOf<OverviewSnapshot>(
      'overview:$path',
    );
    if (cached == null) return;
    _data = cached.data;
    _lowStock = cached.lowStock;
  }

  /// 一次把「经营区」与「缺货榜」都算好。
  ///
  /// ## 为什么要合成一个入口
  ///
  /// 2026-11-14 实测（498.9 MB / 26.3 万单）：缺货榜给概览页加了 **249.6 ms**
  /// （`stockAggregates` 110.7 + `inTransitByProduct` 136.1 + 商品读 2.8），
  /// 而压货榜本来就要跑 `stockTop`（84.2）—— 两条各把 `stock_ledger` 全表扫一遍。
  /// 裁定「甲-a」：**一次扫描喂两榜**（`QueryDao.stockOverview()`），实测 99.7 ms，
  /// 比分开跑省 83 ms。所以两者必须**共享同一次调用**，不能各自调各自的方法。
  ///
  /// ## 为什么缺货榜不挂进 `_load()`
  ///
  /// `_load()` 在 `hasAnyDocument() == false` 时整块返回 `null`，而缺货榜不依赖任何单据
  /// （判据是商品档案 + 库存流水 + 安全库存）。挂进去的话，「刚装上软件、建了商品、
  /// 设了安全库存」的店永远看不到它 —— 那恰好是决策 4 引导卡要照顾的人。
  ///
  /// ## 乙（2026-11-20）：有库路径就进**工作 isolate**
  ///
  /// 冷盘实测：这一页一次碰 **157.92 MB**，慢盘上首帧 **7,077 ms**（提案 §7.7）。
  /// 同步跑在 UI isolate 上，那 7 秒里鼠标点不动、切页也不响应。
  /// 所以：`widget.dbPath != null` ⇒ 丢进 isolate（只读连接 + 单只读事务），
  /// 本帧只置「载入中」；`null`（内存库 / 测试单跑）⇒ 保持原来的同步路径。
  void _reload({bool notify = true}) {
    final QueryDao? q = widget.queries;
    // 每次发起都 ++ —— 回写前比对，换库 / 重连之后**旧结果不许覆盖新状态**
    final int generation = ++_generation;

    void apply(VoidCallback body) {
      if (notify && mounted) {
        setState(body);
      } else {
        body();
      }
    }

    if (q == null) {
      apply(() {
        _data = null;
        _lowStock = ShortageSummary.none;
        _pending = false;
        _loadError = null;
      });
      return;
    }

    final String? path = widget.dbPath;
    if (path == null) {
      // 同步兜底（与乙之前逐字同形）：内存库没有文件，只读连接无从谈起
      final StockOverview stocks = q.stockOverview();
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      apply(() {
        _data = _buildOverview(
          q: q,
          stocks: stocks,
          chartDays: _chartDays,
          nowMs: nowMs,
        );
        _lowStock = _buildLowStock(
          q: q,
          stocks: stocks,
          products: widget.products,
          unsynced: widget.stockDelta?.unsyncedDelta() ?? const <String, int>{},
        );
        _pending = false;
        _refreshing = false;
        _loadError = null;
      });
      return;
    }

    // 有上次的快照 ⇒ 不出载入态（数字已经在屏幕上了），只出一行「正在刷新…」
    final bool hasSnapshot = _data != null;
    apply(() {
      _pending = !hasSnapshot;
      _refreshing = hasSnapshot;
      _loadError = null;
    });
    // 不 await：算完自己 setState；异常在内部转成错误态
    unawaited(_loadInIsolate(generation, path));
  }

  /// 工作 isolate 那一趟的收尾：**先比版本号，再回写**。
  Future<void> _loadInIsolate(int generation, String dbPath) async {
    try {
      final OverviewSnapshot snapshot = await loadOverviewSnapshot(
        dbPath: dbPath,
        chartDays: _chartDays,
        wantLowStock: widget.products != null,
        wantDelta: widget.stockDelta != null,
      );
      if (!mounted || generation != _generation) return; // 过期结果：丢掉
      // 记下这次的结果，供下一次切回来时先画（甲）
      rememberSnapshot('overview:$dbPath', snapshot);
      setState(() {
        _data = snapshot.data;
        _lowStock = snapshot.lowStock;
        _pending = false;
        _refreshing = false;
      });
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _pending = false;
        _refreshing = false;
        _loadError = error;
      });
    }
  }

  @override
  void didUpdateWidget(OverviewPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 换库（桌面 ↔ 手机镜像、重连）必须重算；其余重建复用缓存。
    // 2026-11-01：主机**落库了**手机推上来的数据也要重算 —— 否则「今日 / 应收 / 应付」
    // 停在旧数字，用户会以为没同步（真机报的就是这个）。
    if (oldWidget.queries != widget.queries ||
        oldWidget.remoteVersion != widget.remoteVersion ||
        oldWidget.products != widget.products ||
        oldWidget.stockDelta != widget.stockDelta ||
        // 乙：换库时路径也会变 —— 不跟着重算就会拿旧库的数字冒充新库
        oldWidget.dbPath != widget.dbPath) {
      _reload();
    }
  }

  /// 遗漏 11：**视觉反馈优先于逻辑防护** —— 先禁用按钮，再谈并发。
  /// 结果文案（含完整路径）由领域层给（`backupOutcomeMessage`，遗漏 5）。
  Future<void> _backupNow() async {
    final Future<BackupOutcome> Function()? run = widget.onBackupNow;
    if (run == null || _busy) return;
    setState(() => _busy = true);
    // 同上：`wal_checkpoint` 与 `quick_check` 都在主线程上同步跑，
    // 不先画一帧的话「备份中…」永远看不到（2026-11-09）。
    await letBusyStatePaint();
    final BackupOutcome outcome = await run();
    // ⚠️ 同 `settings_page._backupNow`（2026-11-10 真机 P1）：这里**不许**用
    // `if (!mounted) return;` 掐掉通知 —— 切页后「备份成功」就永远看不到了。
    if (mounted) setState(() => _busy = false);
    showAppSnack(
      SnackBar(
        content: Text(backupOutcomeMessage(outcome)),
        duration: const Duration(seconds: 4),
      ),
      fallback: mounted ? context : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String? reminder = widget.backupReminder;

    // 数据在 `_load()` 里算过一次并缓存 —— 这里**不再查库**
    final OverviewData? data = _data;

    // 2026-11-24（批 B·1）：宽屏内容上限 1080，**居中靠视口内的内边距**。
    // 滚动体仍是全宽 ⇒ 鼠标滚轮在左右留白上也有效（壳层 `ConstrainedBox`
    // 那一版就是死在这里，见 `page_width.dart` 头注释）。
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double inset = pageContentInset(constraints.maxWidth, base: 16);
        return ListView(
          padding: EdgeInsets.fromLTRB(inset, 16, inset, 16),
          children: <Widget>[
            // ---- 数据安全橙卡（AE-3：用户不会主动查，所以要主动呈现）----
            if (reminder != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Card(
                  margin: EdgeInsets.zero,
                  color: _noticeBackground,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Icon(
                          Icons.warning_amber_rounded,
                          size: 22,
                          color: _noticeColor,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                reminder,
                                style: const TextStyle(height: 1.6),
                              ),
                              const SizedBox(height: 10),
                              if (widget.onBackupNow != null)
                                FilledButton.icon(
                                  key: const Key('overview-backup-now'),
                                  onPressed: _busy ? null : _backupNow,
                                  icon: const Icon(Icons.save_alt, size: 18),
                                  label: Text(_busy ? '备份中…' : '立即备份'),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            if (widget.shopName != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  widget.shopName!,
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            if (widget.databaseReady)
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    color: theme.colorScheme.primary,
                    size: 20,
                  ),
                  const Text('账本已就绪'),
                  TextButton(
                    onPressed: () =>
                        setState(() => _locationExpanded = !_locationExpanded),
                    child: Text(_locationExpanded ? '收起位置' : '查看位置'),
                  ),
                ],
              ),
            if (!widget.databaseReady || _locationExpanded)
              _locationDetails(theme),
            const SizedBox(height: 24),
            Text('从这里开始', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              // M05（2026-10-08）：措辞随壳走 —— 桌面左侧列表 / 手机底部导航。
              // 文案在 `shensuanzi_app` 的 `overviewNavHint`（纯 Dart，`dart test` 钉得住）
              overviewNavHint(mobileShell: widget.mobileShell),
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
            // ---- #32 经营速览（空库 = hasAnyDocument()==false ⇒ 整块不显示，
            //      不干扰首次开张引导；裁定⑤空库判据 = documents 为空）----
            //
            // 2026-10-20（用户建议）：**从页首挪到「从这里开始」下方** ——
            // 概览页先回答「数据在哪、能不能用、从哪开始」，经营数字是**第二眼**的东西。
            // ⚠️ 必须带顶部间距：手机壳这里是 `Column` 竖排三卡，
            // 紧贴上一段文字会看起来「卡片边缘叠在一起」（用户 2026-10-20 报的现象）。
            // ---- 载入中 / 失败（乙，2026-11-20）----
            //
            // 三态必须分开画：**载入中**（一行字，不做 shimmer —— 中老年用户会把
            // 灰格子当成「加载失败的空格子」）、**失败**（错误条 + 重试）、
            // **算完但是空库**（走下面的引导卡）。
            if (_refreshing) ...<Widget>[
              const SizedBox(height: 20),
              Row(
                children: <Widget>[
                  Icon(
                    Icons.sync,
                    size: 16,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '正在刷新…（先显示上次的数字，算完会更新）',
                    key: const Key('overview-refreshing'),
                    style: TextStyle(
                      height: 1.6,
                      color: theme.textTheme.bodySmall?.color,
                    ),
                  ),
                ],
              ),
            ],
            if (_pending) ...<Widget>[
              const SizedBox(height: 20),
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: <Widget>[
                      // ⚠️ **不能用 `CircularProgressIndicator`**（2026-11-20）：
                      // 它是无限动画 ⇒ `pumpAndSettle` 永远等不到静止，整包测试里
                      // 凡是走到概览页的用例全部超时（实测 16 条）。裁定也是「一行字」，
                      // 静态图标 + 文字既能表达「在等」，又不会让界面看起来在抽搐。
                      Icon(
                        Icons.hourglass_empty,
                        size: 18,
                        color: theme.textTheme.bodySmall?.color,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '正在统计…（这台电脑读盘慢的话会等几秒，界面不用管它）',
                          key: const Key('overview-loading'),
                          style: const TextStyle(height: 1.6),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            if (_loadError != null && !_pending) ...<Widget>[
              const SizedBox(height: 20),
              Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Icon(
                            Icons.error_outline,
                            size: 20,
                            color: theme.colorScheme.error,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '统计失败：${_loadError.toString().split('\n').first}',
                              key: const Key('overview-load-error'),
                              style: const TextStyle(height: 1.6),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          key: const Key('overview-reload'),
                          onPressed: _reload,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('重试'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            // 经营卡只在**算完且非空库**时出现（载入中不摆，避免数字闪一下又变）
            if (data != null) ...<Widget>[
              const SizedBox(height: 20),
              _businessCards(theme, data),
              // 图表放在经营卡**下面**（用户 2026-10-30：中老年看不出营收，
              // 「真相在流水」里翻不出来）。间距必须显式给 —— `_bizCard` 是
              // `margin: EdgeInsets.zero`，紧贴会看起来像「两张卡叠在一起」
              // （用户 2026-10-20 报过的那个现象）。
              const SizedBox(height: 12),
              _charts(theme, data),
            ],
            // 2026-12-02：没有任何资金账户 ⇒ 先指路（空库/非空库都要出现）
            if (!widget.hasAccounts) ...<Widget>[
              const SizedBox(height: 12),
              _noAccountCard(theme),
            ],
            // 2026-10-22（§CV·八十三 批 2 第 12 条）：**空库也要有入口**
            if (widget.onNavigate != null &&
                data == null &&
                !_pending) ...<Widget>[
              const SizedBox(height: 12),
              _entriesCard(theme, hasDocuments: false),
            ],
            // 提案 61 决策 4：**空库也要能看见缺货榜 / 引导卡**。
            // 这一条不依赖任何单据 —— 刚建了商品、设了安全库存还没开过单的店，
            // 正是「该补货」和「去设安全库存」这两句话最该出现的时候。
            if (data == null && !_pending && _lowStock.isVisible) ...<Widget>[
              const SizedBox(height: 12),
              _lowStockCard(),
            ],
          ],
        );
      },
    );
  }

  /// 「要开工？」入口卡（§CV·八十三 批 2 第 12 条）。
  ///
  /// **空库也要显示** —— 它原来长在 `_businessCards` 里，被
  /// `hasAnyDocument()` 那道门一起关掉；而空库恰恰是最需要指路的时候。
  /// 用系统文件管理器打开数据文件夹（Windows；失败静默 —— 不打断用户）。
  /// 与 `settings_page` 同款实现。
  Future<void> _openFolder(String path) async {
    try {
      await Process.run('explorer', <String>[path]);
    } catch (_) {
      // explorer 打不开（路径失效等）不影响页面
    }
  }

  /// 「第一次开店？照着做」三步引导（2026-12-01 用户反馈）。
  ///
  /// 原来是「要开工？」+ 四个并排按钮（销售/采购/送货/查价）—— 对一个**刚装好、
  /// 库里是空**的店主来说，第一步根本不是「开单」：没商品、没库存，开单页里
  /// 连商品都选不出来。真实用户的第一句反馈就是「点了不知道先干什么」。
  ///
  /// 现在按**先后顺序**给三步，每步都能直达：
  /// ① 新建商品 → ② 录入现有货物（期初库存）→ ③ 销售开单。
  /// **还没有资金账户**时的指路卡（2026-12-02 用户裁定：只跳转，不做内联建账户）。
  ///
  /// 为什么要摆在最上面：没有账户 ⇒ 开单页的「收款账户」是空的、「全款」点是灰的，
  /// 用户会以为软件坏了。先带他去建一个，比在开单页里报错便宜得多。
  Widget _noAccountCard(ThemeData theme) {
    if (widget.hasAccounts) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        color: AppColors.warningOrange.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: const Key('overview-no-account'),
          borderRadius: BorderRadius.circular(12),
          onTap: widget.onNavigate == null
              ? null
              : () => widget.onNavigate!('accounts'),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              children: <Widget>[
                const Icon(
                  Icons.account_balance_wallet_outlined,
                  color: AppColors.warningOrange,
                ),
                const SizedBox(width: 10),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '还没有资金账户',
                        style: TextStyle(
                          height: 1.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '开单收款要用它。点这里去「账户」页建一个（现金即可）。',
                        style: TextStyle(height: 1.5, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, size: 18),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// **两张入口卡的分发点**（2026-12-02 用户裁定：按库里有没有东西动态切换）。
  ///
  /// | 条件 | 显示 |
  /// |---|---|
  /// | 商品数 = 0 **且** 单据数 = 0 | 「第一次开店？照着做这三步」 |
  /// | 只要有任何商品或单据 | 「要开工？」快捷入口（销售/采购/送货/查价） |
  ///
  /// ⚠️ 两边都要看：只判单据会让"刚建完商品还没开单"的店又被教一遍"先建商品"；
  /// 只判商品会让"只做过期初盘点"的店看不到开工入口。
  Widget _entriesCard(ThemeData theme, {required bool hasDocuments}) {
    if (widget.onNavigate == null) return const SizedBox.shrink();
    final int productCount = widget.products?.listForExport().length ?? 0;
    if (productCount == 0 && !hasDocuments) return _firstRunCard(theme);
    return _quickStartCard(theme);
  }

  /// **已经开张**：「要开工？」快捷入口（2026-10-22 那版四按钮，原样保留）。
  Widget _quickStartCard(ThemeData theme) => _bizCard(
    theme,
    key: 'overview-card-entries',
    title: '要开工？',
    lines: <Widget>[
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          OutlinedButton.icon(
            key: const Key('overview-go-sale'),
            onPressed: () => widget.onNavigate!('sale'),
            icon: const Icon(Icons.point_of_sale_outlined, size: 18),
            label: const Text('销售开单'),
          ),
          OutlinedButton.icon(
            key: const Key('overview-go-purchase'),
            onPressed: () => widget.onNavigate!('purchase'),
            icon: const Icon(Icons.inventory_outlined, size: 18),
            label: const Text('采购入库'),
          ),
          OutlinedButton.icon(
            key: const Key('overview-go-delivery'),
            onPressed: () => widget.onNavigate!('delivery'),
            icon: const Icon(Icons.local_shipping_outlined, size: 18),
            label: const Text('送货'),
          ),
          if (widget.onPriceLookup != null)
            OutlinedButton.icon(
              key: const Key('overview-go-price'),
              onPressed: widget.onPriceLookup,
              icon: const Icon(Icons.price_check_outlined, size: 18),
              label: const Text('查价'),
            ),
        ],
      ),
    ],
  );

  /// 空店：三步引导（原 `_entriesCard` 的主体，逐字未改）
  Widget _firstRunCard(ThemeData theme) {
    Widget step(int n, String title, String hint, String destination, Key key) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: InkWell(
          key: key,
          onTap: () => widget.onNavigate!(destination),
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                // 步骤号：做成圆形徽标，扫一眼就是"第几步"
                Container(
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary,
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '$n',
                    style: TextStyle(
                      color: theme.colorScheme.onPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        style: const TextStyle(
                          height: 1.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        hint,
                        style: TextStyle(
                          height: 1.5,
                          fontSize: 12,
                          color: theme.textTheme.bodySmall?.color,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right, size: 18),
              ],
            ),
          ),
        ),
      );
    }

    return _bizCard(
      theme,
      key: 'overview-card-entries',
      title: '第一次开店？照着做这三步',
      lines: <Widget>[
        step(
          1,
          '先建商品',
          '把要卖的东西录进去（名称、单位、售价）',
          'products',
          const Key('overview-step-product'),
        ),
        step(
          2,
          '录入现有货物',
          '现在库房里有多少？录一次，之后自动算',
          'stock',
          const Key('overview-step-stock'),
        ),
        step(
          3,
          '开第一单',
          '卖货 / 进货 / 送货都在这里',
          'sale',
          const Key('overview-step-sale'),
        ),
        // 查价不属于"开店三步"，但确实是高频动作 —— 收成一行文字按钮挂在末尾，
        // 不占步骤位置（原来它和三个开单按钮并排，反而干扰了先后顺序）。
        if (widget.onPriceLookup != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('overview-go-price'),
              onPressed: widget.onPriceLookup,
              icon: const Icon(Icons.price_check_outlined, size: 18),
              label: const Text('查价'),
            ),
          ),
      ],
    );
  }

  /// 「想看细节？」跳转卡（N-c 裁定乙：概览页补「近期单据 / 欠款」入口）。
  ///
  /// 为什么放在图表区末尾：概览页的阅读顺序是「今天干什么 → 卖得怎么样 →
  /// 赚了多少」，看完数字才想查明细。放在最前面等于挡路。
  ///
  /// ⚠️ 按钮**只导航、不带筛选**（裁定⑦同款判断：带筛选跳转超范围）。
  Widget _jumpCard(ThemeData theme) => _bizCard(
    theme,
    key: 'overview-card-jumps',
    title: '想看细节？',
    lines: <Widget>[
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          OutlinedButton.icon(
            key: const Key('overview-go-documents'),
            onPressed: () => widget.onNavigate!('documents'),
            icon: const Icon(Icons.receipt_long_outlined, size: 18),
            label: const Text('近期单据'),
          ),
          OutlinedButton.icon(
            key: const Key('overview-go-parties'),
            onPressed: () => widget.onNavigate!('parties'),
            icon: const Icon(Icons.people_outline, size: 18),
            label: const Text('谁还欠着钱'),
          ),
        ],
      ),
    ],
  );

  /// **#32**：经营速览三卡。桌面横排（各 1/3，裁定⑥）；手机紧凑竖排
  ///（padding 收窄 + 入口一行图标）。卡片**不可点**（裁定⑦：先做静态，
  /// 带筛选跳转超范围）。金额 `formatGrouped`（界面带千分位，裁定⑧）。
  Widget _businessCards(ThemeData theme, OverviewData data) {
    // F13（2026-10-25 复跑）：从前「要留心」只看应收 —— 欠着供应商的钱一个字都不说，
    // 边界上还会显示「目前没有要留心的事」。应付（我欠人）与应收同权重，且**排在前面**：
    // 要还出去的钱比要收进来的更急。
    final ReceivablesSummary receivables = data.receivables;
    final PayablesSummary payables = data.payables;
    final OverviewSummary today = data.today;
    final QueryDao queries = widget.queries!;
    final int transitCount = queries.deliveryInTransitCount();
    final int negativeStock = queries
        .stockByProduct()
        .values
        .where((int q) => q < 0)
        .length;
    final int unsynced = widget.pendingMarks?.unconfirmedCount() ?? 0;

    final Widget todayCard = _bizCard(
      theme,
      key: 'overview-card-today',
      title: '今日销售（按单据日期）',
      lines: <Widget>[
        _todayAmount(theme, '店内销售', '${today.saleCount} 笔', today.saleCents),
        const SizedBox(height: 12),
        _todayAmount(
          theme,
          '送货',
          '${today.deliveryCount} 笔${transitCount > 0 ? ' · 未签收 $transitCount 张' : ''}',
          today.deliveryCents,
        ),
        // 裁定④：镜像可能滞后 —— 诚实口径（不假装算得出来，只报条数）
        if (widget.mobileShell && unsynced > 0)
          Text(
            '仅已同步 · 有 $unsynced 条未同步',
            style: const TextStyle(
              height: 1.6,
              fontSize: 12,
              color: _noticeColor,
            ),
          ),
      ],
    );

    final Widget careCard = _bizCard(
      theme,
      key: 'overview-card-care',
      title: '要留心',
      lines: <Widget>[
        if (payables.totalCents > 0) ...<Widget>[
          Text(
            '应付合计 ¥${Money.formatGrouped(payables.totalCents)}'
            '（${payables.partyCount} 家未结）',
            style: const TextStyle(height: 1.7, fontSize: 15),
          ),
          if (payables.topName != null)
            Text(
              '其中 ${payables.topName} ¥${Money.formatGrouped(payables.topCents)}'
              '${payables.topActive ? '' : '（已停用）'}',
              style: TextStyle(
                height: 1.6,
                fontSize: 13,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
        ],
        if (receivables.totalCents > 0) ...<Widget>[
          Text(
            '应收合计 ¥${Money.formatGrouped(receivables.totalCents)}'
            '（${receivables.partyCount} 家未结）',
            style: const TextStyle(height: 1.7, fontSize: 15),
          ),
          if (receivables.topName != null)
            Text(
              // 裁定⑨：停用的也显示（OBS-05「账未结清要能查到」），标注状态
              '其中 ${receivables.topName} ¥${Money.formatGrouped(receivables.topCents)}'
              '${receivables.topActive ? '' : '（已停用）'}',
              style: TextStyle(
                height: 1.6,
                fontSize: 13,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
        ],
        if (negativeStock > 0)
          Text(
            '负库存 $negativeStock 种 —— 可能是没录期初或超卖，点「库存」看看',
            // Q5 对比度（用户裁定 ①甲）：主题错误色，不再是写死的 Colors.red。
            // 实测（Flutter 3.11 探针）：colorScheme.error = #BA1A1A，对
            // scaffold 背景 #FAFAFA ≈ 6.19:1；Colors.red（#F44336）只有 ≈3.53:1，
            // 低于 `ui_principles.md` §二「次要文字 ≥ 4.5:1」。
            // 值不写死 —— SDK 基线色将来若变，这里跟着变，不会漂。
            style: TextStyle(
              height: 1.7,
              fontSize: 15,
              color: theme.colorScheme.error,
            ),
          ),
        if (receivables.totalCents <= 0 &&
            payables.totalCents <= 0 &&
            negativeStock == 0)
          const Text('目前没有要留心的事。', style: TextStyle(height: 1.7)),
      ],
    );

    if (widget.mobileShell) {
      // 手机：竖排紧凑（裁定⑥）
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          todayCard,
          const SizedBox(height: 10),
          careCard,
          if (widget.onNavigate != null) ...<Widget>[
            const SizedBox(height: 10),
            _entriesCard(theme, hasDocuments: true),
          ],
        ],
      );
    }
    // 桌面：**宽就三卡横排，窄就竖排**（2026-11-14 裁定「小项 1」）。
    //
    // 判据随缩放派生（`businessRowBase`）：系统 200% + 应用超大时，
    // 三卡横排会把「今日销售（按单据日期）」折成两行、金额挤成三行
    //（用户截图）。竖排更窄、更好读，代价是页面变长 —— 大字用户本来就在滚动。
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        if (isNarrowOf(context, constraints.maxWidth, base: businessRowBase)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              todayCard,
              const SizedBox(height: 10),
              careCard,
              if (widget.onNavigate != null) ...<Widget>[
                const SizedBox(height: 10),
                _entriesCard(theme, hasDocuments: true),
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(child: todayCard),
            const SizedBox(width: 12),
            Expanded(child: careCard),
            const SizedBox(width: 12),
            Expanded(child: _entriesCard(theme, hasDocuments: true)),
          ],
        );
      },
    );
  }

  /// 图表区（提案 54 第二批）：近 30 天柱状图 + 欠款横条。
  ///
  /// 两张卡之间**必须显式留间距**：两边的 `Card` 都是 `margin: EdgeInsets.zero`，
  /// 紧贴会看起来像「叠在一起」（用户 2026-10-20 报过）。
  Widget _charts(ThemeData theme, OverviewData data) {
    final bool hasBalance =
        data.receivables.totalCents > 0 || data.payables.totalCents > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        RevenueChartCard(
          rows: data.revenueRows,
          fromDay: data.fromDay,
          toDay: data.toDay,
          mobileShell: widget.mobileShell,
        ),
        // 月度对比紧跟营收图：两张都在说「卖得怎么样」，放在一起好对照。
        // 间距显式给 —— 两张卡都是 `margin: EdgeInsets.zero`。
        if (!data.monthCompare.isEmpty) ...<Widget>[
          const SizedBox(height: 12),
          MonthCompareCard(
            compare: data.monthCompare,
            mobileShell: widget.mobileShell,
            usePercent: widget.monthComparePercent,
          ),
        ],
        // 毛利卡（N-a，2026-11-06）。排在月度对比**之后**：前两张回答
        // 「卖得怎么样」，这张回答「赚了多少」—— 是不同的问题，插进那两张
        // 中间会把同一类信息劈开。
        const SizedBox(height: 12),
        GrossMarginChartCard(
          rows: data.marginRows,
          fromDay: data.fromDay,
          toDay: data.toDay,
          mobileShell: widget.mobileShell,
        ),
        // 2026-12-05（用户裁定）：**条件提示**，不无条件显示。
        // 只有这段区间真发生过「出库成本 = 0」才说 —— 成本齐的店不该天天顶一句。
        if (data.hasZeroCostOutbound)
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 4, top: 6),
            child: Text(
              '注：有商品没填进价，这段毛利算得偏高（仅供参考）。',
              key: const Key('overview-margin-estimate-note'),
              style: TextStyle(
                height: 1.6,
                // 小字 + 橙黄，不喧宾夺主
                fontSize: 12,
                color: AppColors.warningOrange,
              ),
            ),
          ),
        // N-c（裁定乙「顺带补近期单据 / 欠款两个入口」）：毛利明细里看到
        // 「哪天退货多了」之后，下一步就是去单据页查 —— 入口得在同一屏给。
        if (widget.onNavigate != null) ...<Widget>[
          const SizedBox(height: 12),
          _jumpCard(theme),
        ],
        if (hasBalance) ...<Widget>[
          const SizedBox(height: 12),
          BalanceBarsCard(
            receivables: data.receivables,
            payables: data.payables,
            mobileShell: widget.mobileShell,
          ),
        ],
        // 提案 61 决策 3 甲：**缺货榜在压货榜上面** —— 缺货要行动（补货），
        // 压货只是知晓（钱压着），中老年店主的注意力在上面。
        // 两张**独立**的卡（否决「合成一张卡」的丙案：一张卡两套颜色两套口径，
        // 读起来要来回切上下文）。概览这里只截前 3 行、不加收起按钮 ——
        // 收起省不了多少，而「查看全部」已经把出口给足了。
        if (_lowStock.isVisible) ...<Widget>[
          const SizedBox(height: 12),
          _lowStockCard(),
        ],
        // 2026-11-01（用户裁定 A1）：完整压货榜**搬到库存页**，概览只留前三名。
        //
        // 概览回答「今天要干什么」，压货榜回答「去库存看看」—— 后者本来就
        // 属于库存页。真机上这一屏要滚两三屏，砍掉 Top10 是最直接的减负。
        // 但前三名必须留：全撤掉的话用户根本不知道「有货压着」。
        if (!data.stockTop.isEmpty) ...<Widget>[
          const SizedBox(height: 12),
          // 复用**同一个** `StockTopCard`，只截前 3 行 + 给一个出口。
          // 不另写一份「精简版」渲染逻辑：两份渲染必然漂移
          // （数量/单位/待校准底注/横条 key 都要各维护一遍）。
          StockTopCard(
            summary: StockTopSummary(
              rows: data.stockTop.rows.take(3).toList(growable: false),
              uncalibratedCount: data.stockTop.uncalibratedCount,
              negativeCostCount: data.stockTop.negativeCostCount,
            ),
            mobileShell: widget.mobileShell,
            totalCount: data.stockTop.rows.length,
            // 压货榜就在库存页顶部 ⇒ 「跳到库存页」= 「定位到压货榜」，
            // 不需要额外的滚动锚点（用户裁定要求「直接定位到压货榜」）。
            onOpenAll: widget.onNavigate == null
                ? null
                : () => widget.onNavigate!('stock'),
          ),
        ],
      ],
    );
  }

  /// 概览页的缺货榜：**只显示前 3 行**（与压货榜同款），出口是库存页。
  ///
  /// 不另写「精简版」渲染 —— `LowStockCard` 只有一份实现，这里只截行
  /// （[ShortageSummary.limitTo] **只截行、不动计数**，按钮上要写真实的
  /// 「查看全部 N 个」）。
  Widget _lowStockCard() => LowStockCard(
    summary: _lowStock.limitTo(3),
    mobileShell: widget.mobileShell,
    onOpenAll: widget.onNavigate == null
        ? null
        : () => widget.onNavigate!('stock'),
  );

  Widget _locationDetails(ThemeData theme) => Card(
    margin: EdgeInsets.zero,
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.databaseReady)
            Text(
              '数据文件打不开，请到设置里换一个位置',
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          Text('你的数据在', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          if (widget.locationNote != null)
            Text(widget.locationNote!, style: const TextStyle(height: 1.6))
          else ...<Widget>[
            SelectableText(
              widget.dataDirectory,
              style: const TextStyle(height: 1.6),
            ),
            const SizedBox(height: 4),
            // 2026-10-22（§CV·八十三 批 2 第 12 条）：**把「打开文件夹」
            // 搬到概览**。设置页早就有（`settings_page`），概览只给一条
            // 只读路径 —— 用户想看数据在哪，还得跑去设置里翻。
            // 手机端不显示（没有「文件管理器打开这个路径」的概念）。
            if (!widget.mobileShell)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('overview-open-folder'),
                  onPressed: () => _openFolder(widget.dataDirectory),
                  icon: const Icon(Icons.folder_open_outlined, size: 18),
                  label: const Text('打开文件夹'),
                ),
              ),
            const SizedBox(height: 8),
            Text(
              '备份会放在旁边：${widget.backupDirectory}',
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
            const SizedBox(height: 4),
            // `ui_principles.md` 要求的那句核心承诺 —— 页面上原先没有
            Text(
              '数据只在这台电脑上，不会上传到任何地方。',
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
          ],

          if (widget.databaseReady)
            Text(
              '数据文件版本 ${widget.schemaVersion}',
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
    ),
  );

  Widget _todayAmount(ThemeData theme, String label, String count, int cents) =>
      MergeSemantics(
        child: OverflowBar(
          alignment: MainAxisAlignment.spaceBetween,
          overflowAlignment: OverflowBarAlignment.end,
          spacing: 12,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: theme.textTheme.bodyMedium),
                Text(
                  count,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            Text(
              '¥${Money.formatGrouped(cents)}',
              textAlign: TextAlign.right,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      );

  Widget _bizCard(
    ThemeData theme, {
    required String key,
    required String title,
    required List<Widget> lines,
  }) => Card(
    key: Key(key),
    margin: EdgeInsets.zero,
    child: Padding(
      // 手机紧凑（裁定⑥）：14 vs 桌面 16
      padding: EdgeInsets.all(widget.mobileShell ? 14 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          ...lines,
        ],
      ),
    ),
  );
}

/// 应用外壳：**左侧常驻导航 + 右侧内容区**（`docs/ui_principles.md` §八）。
///
/// ## 为什么是左侧常驻导航
///
/// 核心页面全是**表格**（商品、库存、单据、往来方）—— 表格要的是**高度**。
/// 顶部标签页会吃掉最贵的垂直空间，而且一旦超过 6 项就折叠成「更多」菜单，
/// 等于**隐藏入口** —— 恰好踩中中老年用户最大的使用障碍。
///
/// ## 判断都在 `shensuanzi_app`
///
/// 有哪些入口、分几组、顺序如何、哪个是沉浸模式、导航多宽 ——
/// 全在 `AppNavigation`（纯 Dart，`dart test` 覆盖）。
/// **本文件只做两件事**：把 `iconKey` 换成 `IconData`、把控件摆出来。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_host/shensuanzi_host.dart';
import 'scaled.dart';
import 'traced_page.dart';
import 'nav_divider.dart';

import 'nav_icons.dart';
import 'overview_page.dart';
import 'price_lookup_page.dart';
import 'products_page.dart';
import 'account_page.dart';
import 'documents_page.dart';
import 'help_page.dart';
import 'read_failure_banner.dart';
import 'document_detail_page.dart';
import 'settings_page.dart';
import 'parties_page.dart';
import 'purchase_page.dart';
import 'sale_page.dart';
import 'delivery_page.dart';
import 'stock_page.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.dataDirectory,
    this.databasePath,
    required this.backupDirectory,
    required this.schemaVersion,
    required this.databaseReady,
    this.products,
    this.purchases,
    this.sales,
    this.deliveries,
    this.documentSink,
    this.onDocumentSubmitted,
    this.onStorageFailure,
    this.onConfigSaveFailure,
    this.stockDelta,
    this.pendingMarks,
    this.stockFlow,
    this.readFailures,
    required this.masterDataPolicy,
    this.masterDataSink,
    // 2026-10-20（§CV·七十七）：往来方的手机队列出口（桌面 = null，走 PartyService）
    this.partySink,
    this.mobileShell = false,
    this.returns,
    this.onMigrateData,
    this.mobileSync,
    this.onScanPair,
    this.onSyncNow,
    this.accounts,
    this.parties,
    this.queries,
    this.documents,
    this.settlements,
    this.engine,
    this.uiScale = UiScale.standard,
    this.monthComparePercent = false,
    this.shopName,
    this.dataLocationNote,
    this.dataPathsNote,
    this.hostSyncNote,
    this.onExportBackup,
    this.backupStatusLine,
    this.backupNeedsAttention = false,
    this.backupReminder,
    this.onBackupNow,
    this.exports,
    this.hostService,
    required this.configStore,
    required this.onConfigChanged,
    this.onChangeBackupLocation,
    this.initialDestinationId,
    this.localDbNotice,
    this.onLocalDbAdvice,
    this.readOnlyReason,
  });

  final String dataDirectory;
  final String backupDirectory;
  final int schemaVersion;

  /// **库文件完整路径**（2026-11-20，乙）：给了它，概览 / 库存 / 单据三页的
  /// 查询进**工作 isolate**（只读连接 + 单只读事务），首帧不再被冷读卡住。
  /// `null` = 不给（手机壳 / 测试）⇒ 各页退回同步查询，行为与从前一致。
  final String? databasePath;

  /// 「这套壳正在读的那张库」是否可用。
  ///
  /// ⚠️ 判据**跟壳走**（`app.dart` 装配处）：桌面 = 主库开成功；手机 = **镜像**
  /// 开成功。手机的主库是空壳（见 `allowBackup` 那段注释），拿它当判据会让
  /// 「镜像明明好好的、只是本地账本坏了」显示成「数据文件打不开」
  /// （2026-10-31 联调 #0）。
  final bool databaseReady;

  /// 手机端**本机账本打不开**时的常驻说明（`null` = 正常，不显示）。
  ///
  /// 只在 `MobileShell` 里渲染：桌面没有「本地库坏了但镜像还能用」这种状态
  /// （桌面只有一张库，坏了就是真的打不开，走启动错误页）。
  /// 文案由 `app.dart` 给（UI 只取值、不造句）。
  final String? localDbNotice;

  /// 「怎么办」= 把恢复路径摆出来（重试 / 导出 / 重装前要做什么）。
  /// `null` = 不给出口（只说明）。
  final VoidCallback? onLocalDbAdvice;

  /// **写入为什么被关**（降级只读时非空；`null` = 正常可写）。
  ///
  /// 2026-10-31 用户裁定 A 第一阶段（`docs/reply.md` §三）：本机账本打不开时
  /// 暂时禁用开单 / 主数据修改。判据在 `app.dart` 装配处（sink 全为 `null`），
  /// 这里只负责**把原因说给用户听** —— 否则开单 tab 上三个按钮点了没反应，
  /// 看起来像坏了。
  final String? readOnlyReason;

  /// 商品建档服务（数据库打开成功才有；为 `null` 时商品页显示「数据文件还没就绪」）
  final ProductService? products;

  /// 采购开单服务（同一数据库；为 `null` 时采购页显示占位）
  final PurchaseService? purchases;

  /// 店内销售开单服务（同一数据库；为 `null` 时销售页显示占位）
  final SaleService? sales;

  /// 送货服务（同一数据库；为 `null` 时送货页显示占位）。
  /// 批次 1b —— 规则早就在 core 里（RULE-003），本批次只补入口。
  final DeliveryService? deliveries;

  /// 开单**提交出口**（B3b·§CA）：三个开单页只对它编程，
  /// **不出现「是不是客户端」的分支**。桌面 = `ServiceSink`（落库+规则，
  /// 与直连逐字同行为）；手机 = `QueueSink`（校验 → 入队）。
  /// `null` 时开单页显示占位（库未就绪）。
  final DocumentSink? documentSink;

  /// 提交成功回调（B3b）。手机端注入 = 刷新三态条 + 触发自动推送
  /// （裁定 ③，app.dart 实现）；桌面不注入 —— `ServiceSink` 恒
  /// `isQueued=false`，没有队列这回事。
  final void Function(DocumentSubmitResult result)? onDocumentSubmitted;

  /// 开单保存失败时把**原始异常**交给宿主记日志（M15，2026-10-08）。
  /// 界面只显示 `storageFailureNote` 的分类文案；`null` = 不记（测试）。
  final void Function(Object error, StackTrace stack)? onStorageFailure;

  /// **配置写盘失败**的日志出口（N-f 站点 9，2026-11-05 裁定甲）。
  ///
  /// 为什么不复用 [onStorageFailure]：那条走 `storageFailureLogLine`，
  /// 语义是「开单保存失败（库层）」；配置写失败是文件层，混在一起
  /// 日志里就分不出是哪一类了。`null` = 不记（测试）—— 设置页据此
  /// **决定要不要提「日志」**（裁定 ③：没出口就不许指路）。
  final void Function(Object error, StackTrace stack)? onConfigSaveFailure;

  /// 库存叠加（C2·§CC 裁定七：权威 + 未同步 + 拆解）。
  /// 手机端注入（镜像队列）；桌面 `null` = 现状零变化。
  final StockDelta? stockDelta;

  /// **镜像主数据行的「待同步」标记**（D2b —— `data_model.md §4.4` 第 3 条）。
  ///
  /// 与 [stockDelta] 同构：手机端注入（镜像 + 队列）、桌面 `null`。
  /// 有它，主数据列表才能对**乐观行**加一行浅灰小字「待同步」——
  /// 「我有的」与「主机确认的」一眼可分。
  final PendingMarks? pendingMarks;

  /// **#27 批 2**：商品流水查询（手机壳 = 镜像实例化；桌面 = 主库）。
  /// `null` = 库没打开（相关入口降级）。
  final StockLedgerDao? stockFlow;

  /// **读路径坏数据的计数**（#42 甲 · L4，2026-10-14 裁定 §二·接线 1/2 = A）。
  ///
  /// 来源 = `Db.readFailures`（**桌面**读的是主库、**手机**读的是镜像库 ⇒
  /// `app.dart` 传 `(mirror ?? _db)?.readFailures`）。
  /// 桌面与手机都接线；`null` = 不显示提示条（**测试零变化**）。
  ///
  /// ⚠️ 这只是**显示**层：真正的「不静默」保证在 core —— 读路径跳过坏行时
  /// **必须**计数（`decodeRows`），否则这里永远读到 0。
  final ReadFailureLog? readFailures;

  /// **主数据门控**（§CV·七 ① 乙，2026-10-09）：三族各自能不能在**本机**建档。
  /// 桌面 = `MasterDataPolicy.desktop()`；手机 v1 = `MasterDataPolicy.mobile()`
  /// （只开商品）。
  ///
  /// ⚠️ **required** —— 旧版 `readOnlyMasterData` 带默认 `false`，默默漏装就是
  /// 「手机上一切都能建」；手机端的 `PartyService` / `ProductService` 建在**镜像**上，
  /// 写进去永远到不了电脑（静默丢数据）。宁可编不过。
  final MasterDataPolicy masterDataPolicy;

  /// 主数据提交**出口**（§CV·七 ① 乙）。
  ///
  /// 桌面 `ServiceMasterSink`（落库）/ 手机 `QueueMasterSink`（乐观写镜像 + 入队）。
  /// `null` = 装配没给（摆放层测试）⇒ 相关页面退回 `_PendingPage`（与
  /// [documentSink] **同一惯用法**：宁可显示「数据未就绪」，也不给一条写不通的路径）。
  final MasterDataSink? masterDataSink;

  /// **往来方**的提交出口（2026-10-20 放开手机往来方建档，§CV·七十七）。
  ///
  /// 手机 = `QueuePartySink`（乐观写镜像 + 入队 `parties`）；桌面 = `null`
  /// ⇒ 往来方页照旧走 `PartyService`（直连主库，**零变化**）。
  final QueuePartySink? partySink;

  /// **是不是手机壳**（M05 / M07，2026-10-08）。
  ///
  /// 与 [masterDataPolicy] **不同源**（M05 当年与旧的「禁建」flag 同源，§CV·七 ①
  /// 拆分后彻底分开）：这个说的是「界面形态」（顶部三态条 / 底部导航 / 没有单据详情页），
  /// 那个说的是「能不能在本机建**主数据**」。两者取值当前仍一致（都跟 `ShellKind`），
  /// 但**语义无关** —— 将来手机放开主数据建档，本 flag 一个字都不用改。
  ///
  /// 用途：同一份页面代码里，**按壳给不同的指引文案** ——
  /// 例如送货页原来叫用户「到「单据」详情页点收款」，而手机**没有**那个页面。
  final bool mobileShell;

  /// 退货服务（§BI R2：单据详情页的退货 / 拒收入口；`null` = 入口不可用）
  final ReturnService? returns;

  /// 「更改数据位置」完整流程（§BK·三，宿主 app.dart 实现）；`null` = 不显示按钮
  final Future<void> Function()? onMigrateData;

  /// 手机端同步服务（§BL·三；`null` = 桌面 —— 桌面是主机，用 hostService 面板）
  final MobileSyncService? mobileSync;

  /// 「扫码连接主机」（app.dart：推扫码页 + 完成后重建页面）
  final Future<void> Function()? onScanPair;

  /// 「立即同步」（app.dart：遮罩 + syncNow + 完成后重建页面 —— 裁定 ⑦）
  final Future<void> Function()? onSyncNow;

  /// 账户建档服务（同一数据库；为 `null` 时账户页显示「数据文件还没就绪」）
  final AccountService? accounts;

  /// 往来方最小建档服务（销售页客户「新建」用）
  final PartyService? parties;

  /// 聚合查询（RULE-006；库存页用）
  final QueryDao? queries;

  /// 单据 DAO（单据列表页用）
  final DocumentDao? documents;

  /// 主机同步服务（§AH · AH-A；库打开成功才有）。
  /// `null` 时设置页那一段显示「暂时用不了」，而不是装作能用。
  final HostServiceController? hostService;

  /// 核销服务（单据详情页的收款 / 付款；`null` = 列表行不可点）
  final SettlementService? settlements;

  /// 规则引擎（库存页的期初录入「重新清点」入口用；`null` = 入口不可用，
  /// 库存页显示占位）
  final RuleEngine? engine;

  /// 界面缩放档位（设置页可改）。
  ///
  /// ⚠️ 2026-11-14（裁定甲）：导航列宽改按**生效缩放**（`uiScaleOf(context)`
  /// = max(系统, 应用)）计算，本档位**只作兜底** —— 独立预览 / 测试里没有
  /// `app.dart` 那层 MediaQuery 包装，这时生效缩放只剩系统值，
  /// 用本档位兜一下，否则「超大档」在这些场景等于没设。
  final UiScale uiScale;

  /// 月度对比用百分数还是倍数（设置页可切；默认倍数）
  final bool monthComparePercent;

  /// 店名（概览页顶部显示；可空）
  final String? shopName;

  /// 概览页「你的数据在」的显示文案（§BH·五 B1b 裁定 2：Android 私有目录
  /// 用户打不开，显示友好文案而非具体路径；路径挪到帮助页「关于」小字）。
  /// `null` = 显示真实路径（桌面行为，零变化）。
  final String? dataLocationNote;

  /// 设置页数据区的替代文案（§BH·六 B1c：Android 隐藏两行路径与无效的
  /// 「打开」按钮）。`null` = 桌面（零变化）。
  final String? dataPathsNote;

  /// 设置页多设备同步区的替代文案（§BH·六 B1c：Android 是客户端，不做
  /// 主机 —— 真机反馈 2026-10-04）。`null` = 桌面（hostService 面板）。
  final String? hostSyncNote;

  /// 设置页「导出本机数据文件」（原「导出备份到手机文件」；**2026-10-07 按
  /// `docs/reply.md` §4 的 B 方案改口径** —— 手机端**不叫备份**：权威数据在
  /// 主机上，叫备份会让用户以为「电脑坏了也没事」。仅移动端注入）。
  /// `null` = 不显示入口（桌面零变化）。
  final Future<String> Function()? onExportBackup;

  /// 「上次备份：时间（来源）」文案（§AE-5）。
  ///
  /// ⚠️ **文案在 `shensuanzi_app` 里造句**（`backupStatusLine`），
  /// 这里只是搬运 —— 概览橙卡与设置页红字必须**同一个判定**，不许各算一遍。
  final String? backupStatusLine;

  /// 超 3 天没备份（AE-5：设置页红字）
  final bool backupNeedsAttention;

  /// 概览页橙卡文案（AE-3；`null` = 不用提醒）
  final String? backupReminder;

  /// 「立即备份」（设置页按钮 / 概览橙卡**共用同一条路径**）
  final Future<BackupOutcome> Function()? onBackupNow;

  /// 导出服务（§AF）。`null` = 不显示导出按钮（库没打开时）
  final ExportSink? exports;

  /// 配置读写入口（设置页用）。
  ///
  /// ⚠️ **必传**（2026-09-29 台账 §AI-1）：曾经「可选 + 为 null 就显示占位页」，
  /// 而生产入口 `runApp(const ShensuanziApp())` 恰好不注入 → AppShell 拿到
  /// null → 真机上设置页**永远停在「正在开发」占位页**；且所有测试都注入了
  /// 沙箱 store，这条生产路径零覆盖、门禁全绿照过。改成 required 后
  /// 「忘了接」直接编译不过 —— 让这个 bug 不可表示。
  final AppConfigStore configStore;

  /// 设置页修改配置后的回调（宿主热应用缩放/店名）
  final void Function(AppConfig config) onConfigChanged;

  /// **更改备份位置**（2026-10-22）；`null` = 不显示（手机端）
  final VoidCallback? onChangeBackupLocation;

  /// 从哪个入口开始（不传 = 概览）
  final String? initialDestinationId;

  @override
  State<AppShell> createState() => _AppShellState();
}

/// 按 destination 构建页面 —— **AppShell 与 MobileShell 共用的唯一装配**
/// （§BH B1a：两套壳各写一份必然漂移；摆放差异 —— 面包屑 / 底部导航 ——
/// 留在各自的壳里，这里只管「id → 页面」）。服务的可空兜底（`_PendingPage`）
/// 也在这里：调用方不必重复判空。
Widget appShellPage(
  AppShell shell,
  NavDestination destination, {
  // 2026-11-01 真机：主机落库了手机推上来的数据 ⇒ 会缓存的页面要重查。
  // 由壳（`_AppShellState`）递增后传下来；默认 0 = 不触发。
  int remoteVersion = 0,
  // #32：概览页「要开工？」快捷入口的跳转回调（两壳各给各的导航方式：
  // 桌面切 destination / 手机推整屏）。`null` = 概览不显示入口卡。
  void Function(String destinationId)? onNavigate,
  // ③ 查价（2026-10-24，§CV·一百零四）：两壳各给各的「打开方式」
  //（桌面/手机都是 push 一个整屏路由，但 context 在各自的壳里）。
  VoidCallback? onPriceLookup,
  // #40 余项（2026-11-19）：设置页「立即刷新数据」。`null` = 这个壳没有该能力
  //（手机壳不传）⇒ 设置页整块不显示，而不是给一个点了没反应的按钮。
  VoidCallback? onRefreshNow,
}) {
  final Widget page;
  // #46（2026-10-14 外测 M01）：**手机不给「立即备份」** —— 执行既有裁定
  // （`docs/reply.md` §4 B 方案，`app.dart` 的 `_exportBackupMobile` 文件头
  // 引了原文；台账「Android 导出改口径」）：手机是移动开单终端、权威数据在
  // Windows 主机，**主库在手机上是空壳** ⇒「立即备份」备份的是空库却报成功
  // （外测实测：镜像里有 1 商品 1 待传，备份文件里 0 商品 0 队列）。
  // 手机的数据安全出口 = 设置页「导出本机数据文件」（镜像库 + 主库 +
  // 未同步单据清单）。判据放在**唯一装配点**（§BH B1a），两套壳不会漂移；
  // 页面层本来的「`null` = 不显示」守卫直接复用，不新增 widget。
  final bool allowBackup = !shell.mobileShell;
  if (destination.id == 'overview') {
    page = OverviewPage(
      remoteVersion: remoteVersion,
      // 2026-12-02（用户裁定 ①）：没有资金账户 ⇒ 概览顶部给指路卡，点了跳「账户」页
      hasAccounts: shell.accounts == null || shell.accounts!.list().isNotEmpty,
      // 乙：有路径就进工作 isolate
      dbPath: shell.databasePath,
      shopName: shell.shopName,
      monthComparePercent: shell.monthComparePercent,
      dataDirectory: shell.dataDirectory,
      backupDirectory: shell.backupDirectory,
      schemaVersion: shell.schemaVersion,
      databaseReady: shell.databaseReady,
      backupReminder: allowBackup ? shell.backupReminder : null,
      onBackupNow: allowBackup ? shell.onBackupNow : null,
      locationNote: shell.dataLocationNote,
      // M05：指路文案随壳走（桌面「左边」/ 手机「底部」）
      mobileShell: shell.mobileShell,
      // #32（裁定甲）：经营速览三卡 —— queries 手机壳 = 镜像（同源先例）
      queries: shell.queries,
      // 提案 61（2026-11-13）：缺货榜。products 必须传**服务**（不是 DAO）——
      // 它带 `listForExport`（不分页），缺货榜不能漏掉第 201 个商品。
      // stockDelta 与库存页同源：桌面 null ⇒ 未同步 ≡ 0 ⇒ 零回归。
      products: shell.products,
      stockDelta: shell.stockDelta,
      pendingMarks: shell.pendingMarks,
      onNavigate: onNavigate,
      // ③ 查价：只读页（商品 + 账面库存），不动库存页
      onPriceLookup: onPriceLookup,
    );
  } else if (destination.id == 'products') {
    // 商品是核心闭环的第一块 —— 已实现，不再是占位页
    page = ProductsPage(
      remoteVersion: remoteVersion,
      // 2026-12-04（提案 65）：进价参考值只影响显示
      showCostEstimate: shell.configStore.load().showCostEstimate,
      costEstimateDays: shell.configStore.load().costEstimateDays,
      // 只读（低权限 / 本机账本打不开）⇒ 商品页三个写入口一并关掉
      canWrite: shell.readOnlyReason == null,
      service: shell.products,
      exports: shell.exports,
      pendingMarks: shell.pendingMarks,
    );
  } else if (destination.id == 'sale') {
    // 店内销售是核心闭环的第三块（RULE-002）；客户「新建」共用 PartyService
    page =
        shell.sales == null ||
            shell.products == null ||
            shell.parties == null ||
            shell.documentSink == null ||
            shell.masterDataSink == null
        // 2026-11-01：只读时**别说「正在开发」** —— 那是在撒谎，会让人以为
        // 功能没做完。真原因是写入被关（低权限 / 本机账本打不开）。
        ? _UnavailablePage(
            destination: destination,
            reason: shell.readOnlyReason,
          )
        : SalePage(
            service: shell.sales!,
            productService: shell.products!,
            partyService: shell.parties!,
            // B3b：提交走 Sink（桌面/手机同一份页面代码，无分支）
            sink: shell.documentSink!,
            onSubmitted: shell.onDocumentSubmitted,
            onStorageFailure: shell.onStorageFailure,
            // M08：本地未同步影响（手机端才有；桌面 null）
            stockDelta: shell.stockDelta,
            // §CV·七 ① 乙：主数据门控按**能力**走（商品 v1 可建 / 往来仍引导）
            masterDataPolicy: shell.masterDataPolicy,
            partySink: shell.partySink,
            masterDataSink: shell.masterDataSink!,
            // #37①：手机壳不显示快捷键后缀（判据与送货页同一处）
            mobileShell: shell.mobileShell,
            // ① 草稿自动保存（2026-10-24，§CV·一百零二）：
            // `<数据目录>/drafts/` —— 跟数据走、不进主库、不进备份。
            // 手机壳同样启用（家人反馈的丢失风险两边都有；路径由
            // `path_provider` 给的可写目录，见 `AppEnvironment`）。
            drafts: DraftsStore(dataDirectory: shell.dataDirectory),
          );
  } else if (destination.id == 'delivery') {
    // 送货（批次 1b / RULE-003）：创建即扣库存、状态强制 in_transit，
    // 客户必选。**不能从销售单转** —— 转了会双扣（§AP）。
    page =
        shell.deliveries == null ||
            shell.products == null ||
            shell.parties == null ||
            shell.documentSink == null ||
            shell.masterDataSink == null
        ? _UnavailablePage(
            destination: destination,
            reason: shell.readOnlyReason,
          )
        : DeliveryPage(
            service: shell.deliveries!,
            productService: shell.products!,
            partyService: shell.parties!,
            sink: shell.documentSink!,
            onSubmitted: shell.onDocumentSubmitted,
            onStorageFailure: shell.onStorageFailure,
            // M08：本地未同步影响（手机端才有；桌面 null）
            stockDelta: shell.stockDelta,
            masterDataPolicy: shell.masterDataPolicy,
            partySink: shell.partySink,
            masterDataSink: shell.masterDataSink!,
            mobileShell: shell.mobileShell,
            drafts: DraftsStore(dataDirectory: shell.dataDirectory),
          );
  } else if (destination.id == 'stock') {
    // 库存查询是 RULE-006 的纯聚合读；期初录入入口（§AD）还要引擎
    page =
        shell.engine == null || shell.products == null || shell.queries == null
        ? _PendingPage(destination: destination)
        : StockPage(
            // 乙：库存页的聚合（账面 + 在途）进工作 isolate
            dbPath: shell.databasePath,
            engine: shell.engine!,
            products: shell.products!,
            queries: shell.queries!,
            exports: shell.exports,
            stockDelta: shell.stockDelta,
            // #31（裁定②）：「期初 N 件待同步」提示（手机只读镜像队列）
            pendingMarks: shell.pendingMarks,
            // #43：期初保存失败的原始异常出口
            onStorageFailure: shell.onStorageFailure,
            // #27 批 2：商品流水 + 新建商品补充入口
            stockFlow: shell.stockFlow,
            settlements: shell.settlements,
            // 2026-11-11（第六次真机）：流水 → 单据详情 → 签收要用它。
            // 漏传的后果是「签收入口暂时用不了」的灰字（截图见 testResult）。
            deliveries: shell.deliveries,
            masterDataSink: shell.masterDataSink,
            // 2026-10-20（§CV·七十八）：手机「重新清点」走单据队列
            documentSink: shell.documentSink,
            // 2026-11-01：只读降级时不给清点入口（桌面也要挡）
            canWrite: shell.readOnlyReason == null,
            canCreateProducts: shell.masterDataPolicy.canCreateProducts,
            // 期初入口 + 镜像空态按**壳**走（不是主数据权限 —— 盘点 delta
            // 客户端算不出，见 `stock_page.dart`）
            mobileShell: shell.mobileShell,
          );
  } else if (destination.id == 'parties') {
    page = shell.parties == null
        ? _PendingPage(destination: destination)
        : PartiesPage(
            service: shell.parties!,
            exports: shell.exports,
            masterDataPolicy: shell.masterDataPolicy,
            pendingMarks: shell.pendingMarks,
            // 2026-10-20（§CV·七十七）：手机 = 队列出口（新建 / 编辑 / 停用
            // 都入队并推给电脑）；桌面 = null ⇒ 走 PartyService，零变化
            partySink: shell.partySink,
            mobileShell: shell.mobileShell,
          );
  } else if (destination.id == 'documents') {
    page = shell.documents == null
        ? _PendingPage(destination: destination)
        : DocumentsPage(
            remoteVersion: remoteVersion,
            // 乙：首屏查询（列表 + 计数）进工作 isolate
            dbPath: shell.databasePath,
            dao: shell.documents!,
            exports: shell.exports,
            settlements: shell.settlements,
            deliveries: shell.deliveries,
            products: shell.products,
            returnService: shell.returns,
            onStorageFailure: shell.onStorageFailure,
          );
  } else if (destination.id == 'settings') {
    // §AI-1：configStore / onConfigChanged 已是 required —— 设置页是常驻
    // 入口（ui_principles），「占位页」分支整体删除（它曾把生产真机挡在外面）
    page = SettingsPage(
      config: shell.configStore.load(),
      configStore: shell.configStore,
      onConfigSaveFailure: shell.onConfigSaveFailure,
      // #46：手机不给备份区（上面的 allowBackup 注释）；「导出本机数据文件」
      // 的条件**独立**于这几项 ⇒ 手机照常显示
      backupDirectory: allowBackup ? shell.backupDirectory : null,
      backupStatusLine: allowBackup ? shell.backupStatusLine : null,
      backupNeedsAttention: allowBackup && shell.backupNeedsAttention,
      onBackupNow: allowBackup ? shell.onBackupNow : null,
      hostService: shell.hostService,
      dataPathsNote: shell.dataPathsNote,
      hostSyncNote: shell.hostSyncNote,
      onExportBackup: shell.onExportBackup,
      onChanged: shell.onConfigChanged,
      onMigrateData: shell.onMigrateData,
      onChangeBackupLocation: shell.onChangeBackupLocation,
      mobileSync: shell.mobileSync,
      onScanPair: shell.onScanPair,
      onSyncNow: shell.onSyncNow,
      // #40 余项：手动刷新（手机壳不传 ⇒ 不显示）
      onRefreshNow: onRefreshNow,
      // 2026-12-04（提案 67）：期末对账 —— 需要库路径（单开只读连接）、
      // 导出入口，以及"差异行 → 单据详情"的跳转。
      // ⚠️ **手机端不给**（2026-12-05 修）：手机只有**镜像库**，拿它跑对账
      // 等于用副本检查账本 —— 结论既不可信、又会误导用户。对账是桌面功能。
      dbPath: allowBackup ? shell.databasePath : null,
      exports: shell.exports,
      onOpenDocument: shell.settlements == null
          ? null
          : (BuildContext context, String documentId) async {
              await Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (BuildContext context) => DocumentDetailPage(
                    documentId: documentId,
                    settlements: shell.settlements!,
                    deliveries: shell.deliveries,
                    products: shell.products,
                  ),
                ),
              );
            },
    );
  } else if (destination.id == 'help') {
    // AE-6：恢复步骤要带**用户真实的两个文件夹**，否则他照做不下去
    page = HelpPage(
      dataDirectory: shell.dataDirectory,
      backupDirectory: shell.backupDirectory,
    );
  } else if (destination.id == 'accounts') {
    page = shell.accounts == null
        ? _PendingPage(destination: destination)
        : AccountsPage(
            service: shell.accounts!,
            masterDataPolicy: shell.masterDataPolicy,
            pendingMarks: shell.pendingMarks,
            // #27 批 1：流水页的导出与「跳单据详情」所需服务
            exports: shell.exports,
            settlements: shell.settlements,
            deliveries: shell.deliveries,
            products: shell.products,
          );
  } else if (destination.id == 'purchase') {
    // 采购入库是核心闭环的第二块 —— 库存与规则早就在 core 里（RULE-001）
    page =
        shell.purchases == null ||
            shell.products == null ||
            shell.documentSink == null ||
            shell.masterDataSink == null
        ? _UnavailablePage(
            destination: destination,
            reason: shell.readOnlyReason,
          )
        : PurchasePage(
            service: shell.purchases!,
            productService: shell.products!,
            sink: shell.documentSink!,
            onSubmitted: shell.onDocumentSubmitted,
            onStorageFailure: shell.onStorageFailure,
            masterDataPolicy: shell.masterDataPolicy,
            partySink: shell.partySink,
            masterDataSink: shell.masterDataSink!,
            // #37①：手机壳不显示快捷键后缀（判据与送货页同一处）
            mobileShell: shell.mobileShell,
            drafts: DraftsStore(dataDirectory: shell.dataDirectory),
          );
  } else {
    page = _PendingPage(destination: destination);
  }
  // T5：切页计时（2026-10-28）。**只在埋点包里套这一层** ——
  // `kStartupTrace` 是编译期常量，正式包里这句折叠成 `page`，
  // widget 树与从前逐字相同（多一层 StatefulWidget 会改变 rebuild 行为，不能留）。
  // ⚠️ `key` 必须带上 destination.id：同类型 widget 在同一位置会**复用 State**，
  // `initState` 不重跑 ⇒ 只记得到第一页（2026-10-28 第一次跑就只记到 overview）。
  return kStartupTrace
      ? TracedPage(
          key: ValueKey<String>(destination.id),
          name: destination.id,
          child: page,
        )
      : page;
}

class _AppShellState extends State<AppShell> {
  late NavDestination _current;

  @override
  void initState() {
    super.initState();
    // 用 initState 而不是 late 字段初始化表达式：后者读 `widget` 是合法但
    // 容易看错，显式写出来读代码的人不用再确认一次时序
    _current = AppNavigation.initial(widget.initialDestinationId);
    // #40⑤：主机**真的落库**时才回调（纯 pull 不触发）
    widget.hostService?.addDataListener(_onHostDataApplied);
  }

  @override
  void dispose() {
    widget.hostService?.removeDataListener(_onHostDataApplied);
    super.dispose();
  }

  /// 主机**真的落库**了手机推上来的数据 ⇒ 递增，喂给**会缓存**的页面。
  ///
  /// ## 为什么光 `setState` 不够（2026-11-01 真机）
  ///
  /// 用户报：「手机上推了单、显示已同步，主机单据页却没变化，切到别的页再切回来才对。」
  /// 根因：`单据 / 商品 / 概览` 这三页把查询结果**缓存在 State 里**
  /// （性能裁定：26 万单上每次 build 重查 ≈227 ms），只在 `initState` 与
  /// 「改筛选」时重查。父级 `setState` 只重建 `build()`，State 不重建 ⇒ 缓存不动。
  ///
  /// ⇒ 把版本号传下去，由各页在 `didUpdateWidget` 里**只重查、不动筛选/滚动**。
  /// （库存页与往来页是「每次 build 现查」，本来就会刷新，不需要这个。）
  int _remoteVersion = 0;

  void _onHostDataApplied() {
    if (!mounted) return;
    // `immersive` = 开单页（销售 / 送货 / 采购，`navigation.dart`）
    //
    // 开单页上**什么都不做**：用户正在低头算账，界面突然重绘会打断他
    // （`docs/reply.md` 2026-10-18）。不需要「攒一个标志位」—— 切页本身就会
    // `setState` 重建，那一刻自然读到新数据。
    if (_current.immersive) return;
    setState(() => _remoteVersion++);
  }

  /// **手动刷新**（#40 余项，2026-11-19）：用户在设置页点了「立即刷新数据」。
  ///
  /// 与 [_onHostDataApplied] 的差别只有一条 —— **不看 `immersive`**：
  /// 那条是自动回调，落在开单页不动是为了不打断算账；这条是用户主动要的，
  /// 拒绝他明确要求的刷新没有道理（他既然点，就是发现了不对）。
  void _refreshNow() {
    if (!mounted) return;
    setState(() => _remoteVersion++);
  }

  void _select(NavDestination destination) {
    if (destination.id == _current.id) return;
    setState(() => _current = destination);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 2026-10-19（用户实测：分屏 + 系统 200% + 应用超大 ⇒ 导航吃掉 92%）：
      // 导航宽度**必须**按可用宽度设上限，否则工作区只剩一条缝。
      body: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          // 2026-11-14（用户裁定「仅图标可以实现」）：列宽与「要不要退成仅图标」
          // 一起算 —— 判据在纯 Dart 里（`AppNavigation.navLayout`），Flutter 只照着摆。
          final ({double width, bool iconOnly}) nav = AppNavigation.navLayout(
            // ⚠️ 2026-11-14（裁定甲）：传**生效缩放**（max(系统, 应用)），
            // 不是应用档位 —— 否则「系统 200% + 应用 标准」时字是 2 倍、
            // 列宽按 1.25 倍算（§CV·八十五：尺寸从环境取）。
            // 再与 `widget.uiScale` 取大：生产路径上后者已含在前者里，
            // 兜的是没有 MediaQuery 包装的测试/独立预览（见字段注释）。
            scale: math.max(uiScaleOf(context), widget.uiScale.factor),
            availableWidth: constraints.maxWidth,
          );
          // 仅图标态把分割线**加深 + 加粗**（2026-11-18 用户第二次反馈）。
          // 粗细/颜色/`width` 三件事都由 `NavDivider` 一起给 —— 判据写在
          // `nav_divider.dart` 头注释（含两次实测的像素与对比度）。
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _NavColumn(
                current: _current,
                onSelect: _select,
                width: nav.width,
                iconOnly: nav.iconOnly,
              ),
              NavDivider(iconOnly: nav.iconOnly),
              Expanded(
                // ⚠️ 2026-11-22（用户超宽屏实测后**撤回壳层方案**）：
                // 壳层套 `ConstrainedBox` 会同时缩窄**滚动视口** ⇒
                // ① 鼠标滚轮在左右留白上完全不响应；② 页面标题被一起缩到中间。
                // 这不是"参数调大一点"能修的，是**层次选错了** ——
                // 宽度上限必须落在**页面内部**（标题全宽 + 内容居中 + 滚动视口全宽）。
                // 设计与分批见 `docs/proposals/界面精修-0.8.x-调研与分批方案.md` §七。
                child: _content(),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _content() {
    final NavDestination current = _current;

    // 页面装配在 [appShellPage] —— 与 MobileShell **共用同一份**（§BH B1a），
    // 两套壳各写一份必然漂移；本方法只管「面包屑 / 工具栏」这层桌面摆设。
    final Widget page = appShellPage(
      widget,
      current,
      // 主机落库了就变 ⇒ 会缓存的页面（单据/商品/概览）自己重查
      remoteVersion: _remoteVersion,
      // #40 余项：设置页的「立即刷新数据」
      onRefreshNow: _refreshNow,
      // #32：桌面 = 切左侧导航
      onNavigate: (String id) {
        final NavDestination? d = AppNavigation.byId(id);
        if (d != null) _select(d);
      },
      // ③ 查价：推一个整屏只读页（不进左侧导航 —— 它是「顺手查一下」，
      // 不是长期停留的地方；家人明确说别动库存页）
      onPriceLookup: widget.products == null || widget.queries == null
          ? null
          : () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (BuildContext _) => PriceLookupPage(
                  products: widget.products!,
                  stockSnapshot: widget.queries!.stockByProduct,
                ),
              ),
            ),
    );
    // #42 甲 · L4：坏数据提示条挂内容区顶部 —— **库级**状况，两套壳共用同一个
    // widget（`read_failure_banner.dart`）；计数为 0 时它自己收成 `SizedBox.shrink()`
    // ⇒ 现状零变化。
    final Widget banner = ReadFailureBanner(log: widget.readFailures);
    // 沉浸模式：开单是**连续的动作流程**，不显示面包屑与工具栏
    // （`docs/reply.md` §三）。左侧导航仍在 —— 用户可以随时跳去建商品。
    // ⚠️ 提示条**照给**：开单页读的也是同一张库，坏数据一样会少显示东西。
    if (current.immersive) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          banner,
          Expanded(child: page),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        banner,
        _Breadcrumb(current: current),
        const Divider(height: 1),
        Expanded(child: page),
      ],
    );
  }
}

/// 左侧导航列
class _NavColumn extends StatelessWidget {
  const _NavColumn({
    required this.current,
    required this.onSelect,
    required this.width,
    this.iconOnly = false,
  });

  final NavDestination current;
  final ValueChanged<NavDestination> onSelect;

  /// 导航列宽度 —— **由外壳按「可用宽度」算好传进来**（`AppNavigation.navLayout`），
  /// 本类不再自己乘缩放系数（那正是 2026-10-19 那次的病根：只有下限没有上限）。
  final double width;

  /// 只画图标（2026-11-14 用户裁定可做）。
  ///
  /// 触发条件是**可计算的**：`40% 上限 < 内容需求`，即窗口窄到连一个标签都装不下
  /// （`AppNavigation.navLayout` 的 `iconOnly`）。此时每一项**必须带 `Tooltip`** ——
  /// 否则「入口还在、但认不出是什么」，对中老年用户等于没有。
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final List<Widget> children = <Widget>[];

    for (final NavSection section in NavSection.values) {
      // 用**分隔线 + 间距**分组，不做嵌套折叠（中老年用户不会展开）
      if (children.isNotEmpty) {
        children.add(const Divider(height: 1, indent: 12, endIndent: 12));
      }
      for (final NavDestination destination in AppNavigation.of(section)) {
        children.add(
          _NavItem(
            key: ValueKey<String>('nav-${destination.id}'),
            destination: destination,
            selected: destination.id == current.id,
            onTap: () => onSelect(destination),
            iconOnly: iconOnly,
          ),
        );
      }
    }

    // 滚动兜底：窗口很矮时也能看到全部入口（入口**不能藏**）
    return SizedBox(
      width: width,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

/// 一个导航项。选中时给**三重信号**：背景变色 + 左侧竖条 + 文字加粗。
///
/// 只变颜色不够 —— 色觉异常的比例不低，而中老年用户对「我在哪里」感知弱。
class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.destination,
    required this.selected,
    required this.onTap,
    this.iconOnly = false,
  });

  final NavDestination destination;
  final bool selected;
  final VoidCallback onTap;

  /// 只画图标（窗口窄到装不下标签时的兜底，见 `AppNavigation.navLayout`）。
  ///
  /// 此时**必须**有 `Tooltip`：图标本身说明不了「采购入库」和「销售开单」的区别，
  /// 而「认不出的入口」对中老年用户等于不存在（`docs/ui_principles.md` §1.1）。
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Color background = selected
        ? theme.colorScheme.primaryContainer
        : Colors.transparent;
    final Color foreground = selected
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurface;

    return InkWell(
      onTap: onTap,
      child: Container(
        // 批 3 第 13 条：高度随缩放派生（字大了，点击区也得跟着大）
        height: scaledOf(context, AppNavigation.itemHeight),
        color: background,
        child: Row(
          children: <Widget>[
            // 信号之二：左侧竖条
            Container(
              width: AppNavigation.indicatorWidth,
              height: double.infinity,
              color: selected ? theme.colorScheme.primary : Colors.transparent,
            ),
            if (iconOnly)
              // 仅图标：**居中**摆放（左边一律留 13 的间距会显得偏左）
              Expanded(
                child: Tooltip(
                  message: destination.label,
                  child: Center(child: _icon(context, foreground)),
                ),
              )
            else ...<Widget>[
              const SizedBox(width: 13),
              // 图标 + 文字**成对**才是常态（只有图标的入口对中老年用户等于不存在）；
              // 图标随缩放派生（2026-11-14 裁定甲的配套项）：从前固定 20，
              // 2 倍字号下图标偏小，与「尺寸随缩放」自相矛盾。
              _icon(context, foreground),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  destination.label,
                  maxLines: 1,
                  softWrap: false,
                  // 宽度被夹紧后（40% 上限）标签仍可能不够 —— 省略号而不是硬切
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: foreground,
                    height: 1.6,
                    // 信号之三：文字加粗
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _icon(BuildContext context, Color foreground) => Icon(
    navIcon(destination.iconKey),
    size: scaledOf(context, AppNavigation.iconBase),
    color: foreground,
  );
}

/// 面包屑：告诉用户「我在哪」。
///
/// 现在只有一层（页面名）。开单页保存后会变成 `销售开单 > 已保存` 这类两段。
class _Breadcrumb extends StatelessWidget {
  const _Breadcrumb({required this.current});

  final NavDestination current;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
    child: Text(
      current.label,
      style: TextStyle(
        height: 1.6,
        color: Theme.of(context).textTheme.bodySmall?.color,
      ),
    ),
  );
}

/// 尚未实现的功能页占位。
///
/// 刻意**把功能名写出来**（而不是一片空白）：用户点进来要能确认
/// 「我点对了，只是还没做」，而不是以为软件坏了。
/// 「这个入口现在用不了」—— 有**具体原因**时说原因，没有才说「正在开发」。
///
/// 2026-11-01：只读降级（低权限启动 / 本机账本打不开）时，开单页原本会掉进
/// `_PendingPage` 显示「销售开单：正在开发」。那是在撒谎 —— 功能做完了，
/// 是**写入被关**。用户看到真原因才知道下一步该干什么（复制到别的位置 / 重装）。
class _UnavailablePage extends StatelessWidget {
  const _UnavailablePage({required this.destination, required this.reason});

  final NavDestination destination;

  /// `null` = 没有特殊原因（真·没做完）
  final String? reason;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final String? why = reason;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              why == null ? navIcon(destination.iconKey) : Icons.lock_outline,
              size: 40,
              color: theme.textTheme.bodySmall?.color,
            ),
            const SizedBox(height: 12),
            Text(
              why == null
                  ? '${destination.label}：正在开发'
                  : '${destination.label}：暂时不能开',
              style: const TextStyle(height: 1.6),
            ),
            const SizedBox(height: 8),
            Text(
              why ?? '这个功能还没做完，先用左边的其他功能。',
              textAlign: TextAlign.center,
              style: TextStyle(
                height: 1.6,
                color: theme.textTheme.bodySmall?.color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PendingPage extends StatelessWidget {
  const _PendingPage({required this.destination});

  final NavDestination destination;

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(
          navIcon(destination.iconKey),
          size: 40,
          color: Theme.of(context).textTheme.bodySmall?.color,
        ),
        const SizedBox(height: 12),
        Text('${destination.label}：正在开发', style: const TextStyle(height: 1.6)),
        const SizedBox(height: 8),
        Text(
          '这个功能还没做完，先用左边的其他功能。',
          style: TextStyle(
            height: 1.6,
            color: Theme.of(context).textTheme.bodySmall?.color,
          ),
        ),
      ],
    ),
  );
}

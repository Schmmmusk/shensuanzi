// 期末对账页（提案 67，2026-12-04）。
//
// 覆盖：默认期间「本月至今」/ 全平给绿勾与一句话 / 有差异时逐条渲染并可跳单据 /
// 导出给人话表 / **跑完库文件字节不变**（页面层再验一次只读）。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shensuanzi/src/ui/reconcile_page.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';

import 'support/fake_export.dart';

void main() {
  useLocalSqlite();

  late Directory box;
  late String dbPath;
  late Db db;

  setUp(() {
    box = Directory.systemTemp.createTempSync('shensuanzi_reconcile_page_');
    dbPath = p.join(box.path, 'shensuanzi.db');
    db = Db.open(dbPath);
    final int t = 1700000000000;
    ProductDao(db).insert(
      Product(id: 'p1', code: 'P0001', name: '可乐', createdAt: t, updatedAt: t),
    );
    PartyDao(db).insert(
      Party(
        id: 'pt1',
        name: '李姐',
        roles: const <PartyRole>[PartyRole.customer],
        createdAt: t,
        updatedAt: t,
      ),
    );
    AccountDao(db).insert(
      Account(
        id: 'a1',
        name: '现金',
        type: AccountType.cash,
        createdAt: t,
        updatedAt: t,
      ),
    );
  });

  tearDown(() {
    db.close();
    try {
      box.deleteSync(recursive: true);
    } catch (_) {}
  });

  void seedSale({bool paid = true}) {
    PurchaseService(engine: RuleEngine(db), queries: QueryDao(db)).create(
      PurchaseDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <PurchaseLineDraft>[
          const PurchaseLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '10',
            unitPrice: '2.00',
          ),
        ],
      ),
    );
    SaleService(engine: RuleEngine(db), queries: QueryDao(db)).create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '2',
            unitPrice: '5.00',
          ),
        ],
        payments: paid
            ? <SalePaymentDraft>[
                const SalePaymentDraft(accountId: 'a1', amount: '10.00'),
              ]
            : const <SalePaymentDraft>[],
      ),
    );
  }

  /// 页面比 600 px 高（结论卡 + 四节 + 差异列表）⇒ 给一块高画布，
  /// 否则 ListView 懒加载不 build 靠下的差异行，`find` 会扑空。
  Future<void> pump(WidgetTester tester, Widget widget) async {
    await tester.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(widget);
    await tester.pumpAndSettle();
  }

  Widget page({
    ExportSink? exports,
    Future<void> Function(BuildContext, String)? onOpenDocument,
    DateTime? now,
  }) => MaterialApp(
    home: ReconcilePage(
      dbPath: dbPath,
      exports: exports,
      onOpenDocument: onOpenDocument,
      now: now == null ? null : () => now,
    ),
  );

  testWidgets('默认选中「本月至今」；干净库给绿勾 + 「账是对得上的」', (WidgetTester tester) async {
    seedSale();
    await pump(tester, page(now: DateTime(2026, 12, 4)));
    await tester.pumpAndSettle();

    final ChoiceChip chip = tester.widget<ChoiceChip>(
      find.byKey(const Key('reconcile-range-monthToDate')),
    );
    expect(chip.selected, isTrue, reason: '默认档必须是「本月至今」');

    expect(find.byKey(const Key('reconcile-ok-icon')), findsOneWidget);
    expect(find.text('账是对得上的'), findsOneWidget);
    expect(find.textContaining('核查'), findsOneWidget);
    // 四节都在
    for (final String k in <String>['stock', 'money', 'party', 'settlement']) {
      expect(
        find.byKey(Key('reconcile-section-$k')),
        findsOneWidget,
        reason: '四类真相都要有一节',
      );
    }
  });

  testWidgets('有差异：说差多少 + 可跳单据', (WidgetTester tester) async {
    seedSale();
    db.raw.execute(
      "UPDATE documents SET paid_amount = paid_amount + 500 WHERE doc_type = 'sale'",
    );
    String? opened;
    await tester.pumpWidget(
      page(
        now: DateTime(2026, 12, 4),
        onOpenDocument: (BuildContext context, String id) async {
          opened = id;
        },
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('reconcile-warn-icon')), findsOneWidget);
    expect(find.textContaining('发现'), findsOneWidget);
    // 差异列表在结论卡 + 四节卡片下面，ListView 外的部分默认算 offstage
    expect(
      find.byKey(
        const Key('reconcile-diff-settlement_mismatch'),
        skipOffstage: false,
      ),
      findsWidgets,
      reason: '要有这条差异',
    );
    await tester.scrollUntilVisible(
      find.byKey(const Key('reconcile-open-settlement_mismatch')),
      160,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('差'), findsWidgets, reason: '必须说差多少');

    await tester.tap(
      find.byKey(const Key('reconcile-open-settlement_mismatch')),
    );
    await tester.pumpAndSettle();
    expect(opened, isNotNull, reason: '点「查看单据」要能跳到那张单');
  });

  testWidgets('导出：中文表头 + 一行一项', (WidgetTester tester) async {
    seedSale();
    final FakeExport fake = FakeExport();
    await pump(tester, page(exports: fake, now: DateTime(2026, 12, 4)));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('reconcile-export')));
    await tester.pumpAndSettle();

    expect(fake.calls, 1);
    expect(fake.last.label, '期末对账');
    expect(fake.last.header, <String>['项目', '期初', '本期发生', '期末', '状态']);
    expect(
      fake.last.rows.any((List<String> r) => r.contains('库存')),
      isTrue,
      reason: '四节都要出现在导出里',
    );
    expect(find.textContaining('已导出'), findsOneWidget);
  });

  testWidgets('**绝对只读**：跑完对账库文件字节不变（页面层再验一次）', (WidgetTester tester) async {
    seedSale();
    final int sizeBefore = File(dbPath).lengthSync();
    final List<int> bytesBefore = File(dbPath).readAsBytesSync();

    await pump(tester, page(now: DateTime(2026, 12, 4)));
    await tester.pumpAndSettle();
    // 切一次期间，再跑一遍
    await tester.tap(find.byKey(const Key('reconcile-range-lastMonth')));
    await tester.pumpAndSettle();

    expect(File(dbPath).lengthSync(), sizeBefore);
    expect(File(dbPath).readAsBytesSync(), bytesBefore);
  });

  testWidgets('零成本出库 ⇒ 页面上有一句提示（不是差异，仍是绿勾）', (WidgetTester tester) async {
    // 没进货就卖：只开销售单（账上没货 ⇒ 出库成本 0）
    SaleService(engine: RuleEngine(db), queries: QueryDao(db)).create(
      SaleDraft(
        partyId: 'pt1',
        date: '2026-12-04',
        lines: <SaleLineDraft>[
          const SaleLineDraft(
            productId: 'p1',
            productName: '可乐',
            quantity: '2',
            unitPrice: '5.00',
          ),
        ],
      ),
    );
    await pump(tester, page(now: DateTime(2026, 12, 4)));

    expect(
      find.byKey(const Key('reconcile-zero-cost-note')),
      findsOneWidget,
      reason: '有零成本出库就要提示',
    );
    expect(find.textContaining('请到库存页看看'), findsOneWidget);
    expect(
      find.byKey(const Key('reconcile-ok-icon')),
      findsOneWidget,
      reason: '提示不是差异 —— 结论仍应是绿勾',
    );
  });

  testWidgets('成本齐全 ⇒ 没有那句提示', (WidgetTester tester) async {
    seedSale(); // setUp 里已进过货（purchase 10 件）
    await pump(tester, page(now: DateTime(2026, 12, 4)));
    expect(find.byKey(const Key('reconcile-zero-cost-note')), findsNothing);
  });
}

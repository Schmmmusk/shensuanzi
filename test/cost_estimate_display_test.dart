// 进价参考值的**显示**（提案 65，2026-12-04）。
//
// 三条口径（用户裁定）：
// ① 商品页：没填进价才显示估计值，且必须带「估计」小字；关掉开关 ⇒ 「未填」而不是 ¥0.00；
// ② 采购页：**不预填**估计值，只给「参考价 … [填入]」，点了才写进单价框；
// ③ 都不写库（core 侧已单独测过 `cost_price` 不变）。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shensuanzi/src/ui/app_colors.dart';
import 'package:shensuanzi/src/ui/products_page.dart';
import 'package:shensuanzi/src/ui/purchase_page.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';

void main() {
  useLocalSqlite();

  late Db db;
  late ProductService products;
  late PurchaseService purchases;

  setUp(() {
    db = Db.openInMemory();
    final int t = 1700000000000;
    AccountDao(db).insert(
      Account(
        id: 'a1',
        name: '现金',
        type: AccountType.cash,
        createdAt: t,
        updatedAt: t,
      ),
    );
    PartyDao(db).insert(
      Party(
        id: 'pt1',
        name: '批发商',
        roles: const <PartyRole>[PartyRole.supplier],
        createdAt: t,
        updatedAt: t,
      ),
    );
    products = ProductService(db);
    purchases = PurchaseService(engine: RuleEngine(db), queries: QueryDao(db));
  });

  tearDown(() => db.close());

  /// 建一个**没填进价**的商品，并给它进一批货（制造参考值）
  String seed({String name = '可乐', int buyPrice = 1200}) {
    final Product p = products.create(
      const ProductDraft(name: '可乐', unit: '件', sellPrice: '5.00'),
    );
    final String id =
        db.raw.select("SELECT id FROM products WHERE name = ?", <Object?>[
              name,
            ]).first['id']!
            as String;
    purchases.create(
      PurchaseDraft(
        partyId: 'pt1',
        date: _todayString(),
        lines: <PurchaseLineDraft>[
          PurchaseLineDraft(
            productId: id,
            productName: name,
            quantity: '10',
            unitPrice: Money.format(buyPrice),
          ),
        ],
      ),
    );
    return p.id;
  }

  testWidgets('商品页：未填进价 + 有参考值 ⇒ 显示估计值并标「估计」', (WidgetTester tester) async {
    final String id = seed();
    await tester.binding.setSurfaceSize(const Size(900, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ProductsPage(service: products)),
      ),
    );
    await tester.pumpAndSettle();

    final Finder est = find.byKey(Key('product-cost-estimate-$id'));
    expect(est, findsOneWidget);
    final Text label = tester.widget<Text>(est);
    expect(label.data, startsWith('≈'), reason: '数字前必须有约等号');
    expect(
      label.style?.color,
      AppColors.warningOrange,
      reason: '估算值必须是浅橙色 —— 色觉弱的人靠 ≈ 区分，正常人靠颜色',
    );
    expect(find.text('估计'), findsWidgets, reason: '还要有「估计」两个字兜底');
  });

  testWidgets('商品页：关掉开关 ⇒ 未填进价显示「未填」，不显示估计值', (WidgetTester tester) async {
    final String id = seed();
    await tester.binding.setSurfaceSize(const Size(900, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProductsPage(service: products, showCostEstimate: false),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(Key('product-cost-estimate-$id')), findsNothing);
    expect(find.byKey(Key('product-cost-missing-$id')), findsOneWidget);
    expect(find.textContaining('¥0.00'), findsNothing, reason: '未填 ≠ ¥0.00');
  });

  testWidgets('采购页：不预填参考价，只给「填入」按钮；点了才写进单价框', (WidgetTester tester) async {
    seed();
    await tester.binding.setSurfaceSize(const Size(900, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PurchasePage(
            service: purchases,
            productService: products,
            sink: ServiceSink(
              sales: SaleService(engine: RuleEngine(db), queries: QueryDao(db)),
              purchases: purchases,
              deliveries: DeliveryService(
                engine: RuleEngine(db),
                queries: QueryDao(db),
              ),
            ),
            masterDataPolicy: const MasterDataPolicy.desktop(),
            masterDataSink: ServiceMasterSink(products),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 选商品：走右边的小图标开选择器（与既有用例同一条路）
    await tester.tap(find.byKey(const Key('purchase-pick-product')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('picker-search')), '可乐');
    await tester.pumpAndSettle();
    // 点候选：用 `ListTile` 定位（裸 `find.text` 可能撞到别处的同名文字）
    await tester.tap(
      find
          .descendant(
            of: find.byType(ListTile),
            matching: find.textContaining('可乐'),
          )
          .first,
    );
    await tester.pumpAndSettle();
    // 选中之后商品名必须落在行里，否则后面的断言没有意义
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('purchase-product-name')))
          .controller
          ?.text,
      contains('可乐'),
    );

    // 单价框仍是空的（不预填）
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('purchase-price')))
          .controller
          ?.text,
      isEmpty,
      reason: '参考价绝不预填（用户裁定）',
    );

    // ignore: avoid_print
    // 参考价提示在，点「填入」才写进去
    expect(find.byKey(const Key('purchase-cost-fill-0')), findsOneWidget);
    await tester.tap(find.byKey(const Key('purchase-cost-fill-0')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('purchase-price')))
          .controller
          ?.text,
      '12.00',
      reason: '点了「填入」才写参考价（¥12.00）',
    );
  });
}

String _todayString() {
  final DateTime d = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}

/// **设置 · 界面**（2026-11-30，设置页拆分·步 1）。
///
/// 从 1087 行的 `settings_page.dart` 里搬出来的三块：
/// 概览图表的说法 / 界面大小 / 店名。
///
/// ## 依赖全部走构造函数（用户裁定·甲）
///
/// - 本页**不读** `AppConfigStore`、**不碰**磁盘 —— 落盘与失败提示由宿主页
///   （`SettingsPage._apply`）统一负责；
/// - 本页只做两件事：**显示当前值**（`config`）+ **把用户改动交回去**（`onApply`）。
///
/// 所以本页可以脱离任何全局状态单独测试，也不存在"子页偷偷存单例"的路径。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

/// 设置 · 界面子页。
class SettingsUiPage extends StatefulWidget {
  const SettingsUiPage({
    super.key,
    required this.config,
    required this.onApply,
  });

  /// 当前配置（父页持有真相；本页只读）
  final AppConfig config;

  /// 用户改了某一项 ⇒ 交回父页（父页负责存盘 / 通知宿主 / 失败提示）
  final void Function(AppConfig config) onApply;

  @override
  State<SettingsUiPage> createState() => _SettingsUiPageState();
}

class _SettingsUiPageState extends State<SettingsUiPage> {
  late final TextEditingController _shopName = TextEditingController(
    text: widget.config.shopName ?? '',
  );
  final FocusNode _shopNameFocus = FocusNode();
  Timer? _shopNameTimer;
  String? _pendingShopName;
  String? _shopNameError;

  @override
  void initState() {
    super.initState();
    _shopNameFocus.addListener(_onShopNameFocus);
  }

  @override
  void dispose() {
    // 用户直接关窗口：把待落盘值写掉，别丢最后几个字
    _flushShopName();
    _shopNameFocus.removeListener(_onShopNameFocus);
    _shopNameFocus.dispose();
    _shopName.dispose();
    super.dispose();
  }

  /// 失焦 ⇒ **立即落盘**（不等 300 ms）：用户「改完店名直接去点别处」是常态，
  /// 等防抖会让最后几个字符丢在内存里。
  void _onShopNameFocus() {
    if (!_shopNameFocus.hasFocus) _flushShopName();
  }

  /// 店名变化：只更新提示 + 起防抖，**不立即落盘**。
  void _updateShopName(String text) {
    final String trimmed = text.trim();
    if (trimmed.length > 20) {
      // 超长：不落盘（SC-2），也不起防抖 —— 否则 300 ms 后会把**上一次**的值
      // 再写一遍，白写一次盘
      setState(() => _shopNameError = '店名最长 20 个字，多出的部分不会被保存');
      return;
    }
    setState(() => _shopNameError = null);
    _pendingShopName = trimmed;
    _shopNameTimer?.cancel();
    _shopNameTimer = Timer(const Duration(milliseconds: 300), _flushShopName);
  }

  /// 把待落盘的店名交回父页（防抖到期 / 失焦 / 页面销毁前调用）。
  void _flushShopName() {
    _shopNameTimer?.cancel();
    final String? pending = _pendingShopName;
    _pendingShopName = null;
    if (pending == null) return;
    // 没变就不写盘（重复触发是常态：失焦与防抖可能前后脚到）
    if (pending == (widget.config.shopName ?? '')) return;
    widget.onApply(
      widget.config.copyWith(shopName: pending.isEmpty ? null : pending),
    );
  }

  /// 自定义参考窗口（1–365 天）。用户自己填，这里只做范围校验。
  Future<void> _pickCustomDays(AppConfig current) async {
    final TextEditingController ctl = TextEditingController(
      text: '${current.costEstimateDays}',
    );
    final int? days = await showDialog<int>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('参考窗口'),
        content: TextField(
          key: const Key('setting-cost-window-input'),
          controller: ctl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: '看最近多少天的进货价',
            suffixText: '天',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('setting-cost-window-ok'),
            onPressed: () {
              final int? v = int.tryParse(ctl.text.trim());
              if (v == null || v < 1 || v > 365) return;
              Navigator.of(context).pop(v);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctl.dispose();
    if (days == null) return;
    widget.onApply(current.copyWith(costEstimateDays: days));
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Color secondary = theme.textTheme.bodySmall?.color ?? Colors.black54;
    final AppConfig current = widget.config;

    Widget section(String title, List<Widget> children) => Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // 2026-11-30（用户裁定·第二步）：子页原来是"一大片平铺"，读起来累。
          // 每个小节 = 标题 + **浅灰卡片**（浅底 + 细边 + 圆角），与开单页收银台同款语言。
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(title, style: theme.textTheme.titleMedium),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest.withValues(
                alpha: 0.35,
              ),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: theme.dividerColor, width: 0.8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );

    return Scaffold(
      appBar: AppBar(title: const Text('界面')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // ---- 概览图表：月度对比的说法 ----
                section('概览图表', <Widget>[
                  Text(
                    '「这个月和上个月」里，涨了还是跌了怎么说。\n'
                    '上月基数很小时，百分数会显得夸张（¥140 → ¥973 会显示「+595%」），'
                    '倍数更贴近直觉（「6.9 倍」）。',
                    style: TextStyle(height: 1.6, color: secondary),
                  ),
                  SwitchListTile(
                    key: const Key('setting-month-compare-percent'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('用百分数显示变化'),
                    subtitle: Text(
                      current.monthComparePercent
                          ? '现在：比上月同期多 ¥833.00（+595%）'
                          : '现在：比上月同期多 ¥833.00，是上月的 6.9 倍',
                    ),
                    value: current.monthComparePercent,
                    onChanged: (bool value) => widget.onApply(
                      current.copyWith(monthComparePercent: value),
                    ),
                  ),
                ]),
                const SizedBox(height: 16),

                // ---- 界面缩放（SC-1 + 遗漏 2）----
                section('界面大小', <Widget>[
                  Text(
                    '觉得字小就调大。改完立即生效，全应用一起变。\n'
                    '系统字号调得比这里更大时，会跟着系统走（取两者中较大的）。',
                    style: TextStyle(height: 1.6, color: secondary),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<UiScale>(
                    key: const Key('setting-scale'),
                    initialValue: current.uiScale,
                    items: <DropdownMenuItem<UiScale>>[
                      for (final UiScale scale in UiScale.values)
                        DropdownMenuItem<UiScale>(
                          value: scale,
                          child: Text(scale.label),
                        ),
                    ],
                    onChanged: (UiScale? value) {
                      // 2026-10-23（真机复测）：**去掉「选当前值就返回」的守卫**。
                      // 它会把人卡死 —— 一旦 `current` 与磁盘不一致（存盘失败过），
                      // 用户重选同一个档位不会有任何反应，而他又看不出差别。
                      // `onApply` 是幂等的，重选一遍没有代价。
                      if (value == null) return;
                      widget.onApply(current.copyWith(uiScale: value));
                    },
                    decoration: const InputDecoration(
                      labelText: '界面大小',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  // 遗漏 2：一键重置 —— 200% 下发现乱了的退路
                  // （卡片里列是 stretch 的，直接放按钮会被拉成居中 ⇒ 显式靠左）
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const Key('setting-reset-scale'),
                      onPressed: current.uiScale == UiScale.standard
                          ? null
                          : () => widget.onApply(
                              current.copyWith(uiScale: UiScale.standard),
                            ),
                      icon: const Icon(Icons.restart_alt),
                      label: const Text('恢复默认大小'),
                    ),
                  ),
                ]),

                // ---- 店名（SC-2）----
                // ---- 进价参考值（2026-12-04，提案 65）----
                section('进价参考值', <Widget>[
                  Text(
                    '商品没填进价时，用最近一段时间**进过的货**算个参考价，'
                    '在商品页和采购页给你看一眼。\n'
                    '它只是参考：不会写进商品档案，也不影响毛利和成本。',
                    style: TextStyle(height: 1.6, color: secondary),
                  ),
                  SwitchListTile(
                    key: const Key('setting-show-cost-estimate'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('显示进价参考值'),
                    subtitle: Text(
                      current.showCostEstimate
                          ? '现在：没填进价的商品会显示「≈ ¥10.80 估计」（浅橙色）'
                          : '现在：没填进价的商品只显示「未填」',
                    ),
                    value: current.showCostEstimate,
                    onChanged: (bool value) => widget.onApply(
                      current.copyWith(showCostEstimate: value),
                    ),
                  ),
                  if (current.showCostEstimate) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(
                      '参考窗口：最近 ${current.costEstimateDays} 天',
                      style: TextStyle(height: 1.6, color: secondary),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        for (final int days in <int>[7, 30, 60, 90, 180])
                          ChoiceChip(
                            key: Key('setting-cost-window-$days'),
                            label: Text('$days 天'),
                            selected: current.costEstimateDays == days,
                            onSelected: (_) => widget.onApply(
                              current.copyWith(costEstimateDays: days),
                            ),
                          ),
                        ChoiceChip(
                          key: const Key('setting-cost-window-custom'),
                          avatar: const Icon(Icons.tune, size: 16),
                          label: const Text('自定义'),
                          selected: !<int>[
                            7,
                            30,
                            60,
                            90,
                            180,
                          ].contains(current.costEstimateDays),
                          onSelected: (_) => _pickCustomDays(current),
                        ),
                      ],
                    ),
                  ],
                ]),
                const SizedBox(height: 16),

                section('店名（可选）', <Widget>[
                  TextField(
                    key: const Key('setting-shop-name'),
                    controller: _shopName,
                    // 5b：失焦立即落盘（见 `_onShopNameFocus`）
                    focusNode: _shopNameFocus,
                    // 刻意**不设 maxLength**：输入阶段截断会让 onChanged 永远
                    // 收不到超长文本，「超长提示」成死代码 —— 放手让用户输入，
                    // 超长时显示提示且不落盘（SC-2）
                    onChanged: _updateShopName,
                    decoration: InputDecoration(
                      labelText: '店名',
                      hintText: '显示在概览页，比如「王记小卖部」',
                      errorText: _shopNameError,
                      counterText: '',
                    ),
                  ),
                ]),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

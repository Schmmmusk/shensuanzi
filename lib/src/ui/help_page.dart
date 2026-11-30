/// 帮助页：四步上手 + 常见问题（含备份与恢复）+ 反馈入口 + 版本号。
///
/// ## 裁定落点（`docs/reply_review.md` §AC + §AE）
///
/// - **四步上手第一步是「录入现有货物」**（遗漏 4：不放第一步，用户会先建
///   商品再发现库存是空的）；每步带 emoji 视觉锚点（纯文字列表中老年不读）
/// - **FAQ 覆盖「期初成本为什么是 0」**（AB-2 第三层：解释 + 校准预期）
/// - **反馈入口给真实地址**（遗漏 3：占位要么不做要么给真实地址 —— 用户裁定
///   提供了 GitHub issues 与邮箱，因此落地而非省略）
/// - **版本号在底部**（遗漏 6：debug 时必要信息）
/// - **§AE-6**：恢复 FAQ 写成**六步能照做**的形式，并带上用户真实的两个
///   文件夹路径（`dataDirectory` / `backupDirectory`，没传就退回「到设置页看」）
///   —— 「先改名成 .bak 再粘贴」那一步不能省，它是用户的心理安全带
/// - **§AE 遗漏 8**：坦白「备份和数据在同一块硬盘」—— 备份解决的是误删误操作，
///   不是硬盘坏；重要数据要自己再拷一份到 U 盘
/// - **§AJ·AI-5**：FAQ 覆盖「按箱进货、按个卖」—— 单位 = 最小销售单位，
///   「系统按个记，你心里按箱想」是用户心智与系统模型之间的桥
library;

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'app_colors.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'faq_page.dart';
import 'manual_page.dart';

/// 帮助页（内容静态，只把两个真实路径插进恢复步骤）。
class HelpPage extends StatelessWidget {
  const HelpPage({super.key, this.dataDirectory, this.backupDirectory});

  /// 数据目录（恢复步骤第 4 步要回到这里；`null` = 只说「到设置页看」）
  final String? dataDirectory;

  /// 备份目录（恢复步骤第 2 步要打开它）
  final String? backupDirectory;

  static const String _issuesUrl =
      'https://github.com/Schmmmusk/shensuanzi/issues';
  static const String _supportEmail = 'cedarandjoy@163.com';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Color secondary = theme.textTheme.bodySmall?.color ?? theme.hintColor;

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text('帮助', style: theme.textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                '四步用起来。每一步在导航栏里都有常驻入口，随时可以点。',
                style: TextStyle(height: 1.6, color: secondary),
              ),
              const SizedBox(height: 16),

              // ---- §BH·五 B1b 裁定 3（2026-10-04）：卸载即全丢，必须告知 ----
              // Android 的数据在应用私有目录：卸载 = 全丢。
              // ⚠️ 入口已落地 ⇒ 文案改成**直接引导到设置页**（2026-10-07 按
              // `docs/reply.md` §4 B 方案改口径：不叫「备份」——权威数据在
              // 电脑主机上；手机端真正会丢的是**还没推给主机的单**）。
              if (Platform.isAndroid)
                Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF7ED),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.warningOrange),
                  ),
                  child: const Text(
                    'Android 版数据存在应用私有目录。卸载应用会删除全部数据。\n'
                    '你的账本一直在电脑主机上，手机丢了不影响账；'
                    '真正会丢的是还没传给电脑的那几张单 —— '
                    '在设置页「导出本机数据文件」可以把它们发给电脑。',
                    style: TextStyle(
                      height: 1.6,
                      color: AppColors.warningOrange,
                    ),
                  ),
                ),

              // ---- 完整手册入口（§AG·八：软件内看全文，软件外看网页版）----
              FilledButton.tonalIcon(
                key: const Key('help-open-manual'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) =>
                        ManualPage(versionLine: AppVersion.display),
                  ),
                ),
                icon: const Icon(Icons.menu_book_outlined),
                label: const Text('查看完整手册（每一步的详细说明）'),
              ),
              const SizedBox(height: 16),

              // ---- 四步上手（遗漏 4：期初录入选第一步）----
              _Section(
                title: '四步上手',
                children: <Widget>[
                  _Step(
                    '1️⃣',
                    '录入现有货物',
                    '开店时店里已经有的货，'
                        '到「库存」页点「录入现有货物」一次记入。只有第一次需要做。',
                  ),
                  _Step(
                    '2️⃣',
                    '建商品',
                    '到「商品」页给每样商品建档'
                        '（名称、售价；进价可选）。新进的货也要先建档。',
                  ),
                  _Step(
                    '3️⃣',
                    '采购入库 / 销售开单',
                    '进货点「采购入库」，'
                        '卖货点「销售开单」。当场收付款可以直接在单子里记。',
                  ),
                  _Step(
                    '4️⃣',
                    '看库存和往来',
                    '「库存」页看还剩多少货，'
                        '「往来方」页看谁欠你、你欠谁。',
                  ),
                ],
              ),

              // ---- 常见问题（2026-11-30：内容搬到独立二级页）----
              _Section(
                title: '常见问题',
                children: <Widget>[
                  ListTile(
                    key: const Key('help-open-faq'),
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      Icons.help_outline,
                      color: theme.colorScheme.primary,
                    ),
                    title: const Text('常见问题（含备份与恢复）'),
                    subtitle: Text(
                      '数据在哪 · 账怎么记对 · 备份与恢复 · 导出与交账 · 系统提示',
                      style: TextStyle(height: 1.6, color: secondary),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) => FaqPage(
                          dataDirectory: dataDirectory,
                          backupDirectory: backupDirectory,
                        ),
                      ),
                    ),
                  ),
                ],
              ),

              // ---- 反馈入口（遗漏 3：真实地址，用户裁定提供）----
              _Section(
                title: '遇到问题？',
                children: <Widget>[
                  SelectableText(
                    '到 GitHub 提交问题：$_issuesUrl\n'
                    '或发邮件：$_supportEmail\n'
                    '反馈时请附上本页最下方的版本号，能帮我们更快定位。',
                    style: TextStyle(height: 1.8, color: secondary),
                  ),
                ],
              ),

              const SizedBox(height: 24),
              // 遗漏 6：版本号 —— debug 时的必要信息
              // §AG-1：版本号**从 AppVersion 取**（唯一来源），并带上
              // 「（第一个可部署版本）」限定词 —— `v0.1.0` 对用户读起来像
              // 「试用版 / 会不会过期」，限定词是**消除疑虑**，不是美化
              // 版本号里的数据格式版本**从 Schema.version 取**（唯一来源）——
              // 手写 v1 的教训：schema 升 2 时这里就会变成谎言
              Text(
                '神算子 ${AppVersion.display} · 数据格式版本 schema v${Schema.version}',
                textAlign: TextAlign.center,
                style: TextStyle(height: 1.6, color: theme.hintColor),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 一个小节：标题 + 内容
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    );
  }
}

/// 四步上手的一步：emoji 锚点 + 标题 + 说明
class _Step extends StatelessWidget {
  const _Step(this.emoji, this.title, this.description);

  final String emoji;
  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(emoji, style: const TextStyle(fontSize: 20)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: const TextStyle(
                    height: 1.6,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  description,
                  style: TextStyle(
                    height: 1.6,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// **常见问题**（2026-11-30，帮助页拆分：FAQ 独立成二级页）。
///
/// 帮助页原来一屏塞了「手册入口 + 四步上手 + 12 条 FAQ + 反馈 + 版本」，
/// 用户要滚很久才能看到「遇到问题」。
///
/// 拆的原则（用户裁定·仅拆 FAQ）：
/// - 帮助主页保留：查看完整手册 / 四步上手 / **常见问题入口**；
/// - FAQ 内容整体搬到本页，**逐字不改**（`_dataFolder` / `_backupFolder` 两个
///   真实路径仍由帮助页传下来 —— 恢复步骤要靠它们才"能照做"）。
library;

import 'package:flutter/material.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';

/// 常见问题页。
class FaqPage extends StatelessWidget {
  const FaqPage({super.key, this.dataDirectory, this.backupDirectory});

  /// 数据目录（恢复步骤里要找的那个文件夹；`null` = 只说「到设置页看」）
  final String? dataDirectory;

  /// 备份目录（同上）
  final String? backupDirectory;

  String get _backupFolder => backupDirectory == null
      ? '「设置」页里「备份位置」显示的那个文件夹'
      : '这个文件夹：$backupDirectory';

  String get _dataFolder =>
      dataDirectory == null ? '「设置」页里「数据位置」显示的那个文件夹' : '这个文件夹：$dataDirectory';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('常见问题')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest.withValues(
                  alpha: 0.35,
                ),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.dividerColor, width: 0.8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _FaqGroup('数据在哪、怎么搬'),
                  _Faq(
                    '我的数据存在哪里？',
                    '在「设置」页可以看到数据文件夹的位置，'
                        '点「打开文件夹」就能看到文件。备份文件夹也在那里。',
                  ),
                  _Faq(
                    '换电脑 / 重装系统怎么办？',
                    '把数据文件夹整个复制到新电脑同样位置（或在「设置」页打开'
                        '文件夹后整体拷走），软件装好后数据原样回来。',
                  ),
                  _FaqGroup('账怎么记对'),
                  _Faq(
                    '期初录入后，为什么成本显示 0？',
                    '期初录入只记数量、不记成本（开店时的货当时花了多少钱，'
                        '系统不知道）。下次进货时填了进价，系统会自动用进价校准成本。'
                        '在此之前成本列显示「待校准」，不是坏了。',
                  ),
                  _Faq(
                    '数量填错了能改吗？',
                    '单据提交后不能改（账要留痕）。录错了用「再盘一次」纠正库存，'
                        '或开一张相反方向的单子冲抵。',
                  ),
                  // N-a（2026-11-04 裁定甲）：概览页新增毛利卡。口径必须写在用户
                  // 看得见的地方 —— 它和「进货花了多少钱」最容易混，混了就以为账错了。
                  _Faq(
                    '概览页的「毛利」是怎么算的？和进货花的钱什么关系？',
                    '毛利 = 收入 − 卖出去的货的成本 − 盘点丢的货 − 退货退回来的成本。\n\n'
                        '几点要说清：\n'
                        '· 进货花的钱不算在这里。进货是「钱变成了货」，'
                        '不是亏掉；货卖出去的那一刻，那批货的本钱才算成本。\n'
                        '· 卖货成本用的是当时实际出库的成本，不是你填的售价，'
                        '所以进价变了它也跟着变。\n'
                        '· 退货当天，收入和成本同时往回减（货回来了，本钱还回去）。\n'
                        '· 盘点盘亏算成本，盘盈不算。\n\n'
                        '展开「看每天的数字」能看到每一天这四个数各是多少 —— '
                        '毛利不是一个说不清来源的总数。',
                  ),
                  _Faq(
                    '毛利是负的，是不是账算错了？',
                    '不一定。常见的三种真实情况：\n'
                        '· 这段时间退货比卖出的多；\n'
                        '· 盘点盘亏了一批货；\n'
                        '· 售价低于进货价在卖（促销或记错进价）。\n\n'
                        '展开「看每天的数字」，看哪一天的「盘点丢的货」或「退货退款」特别大。'
                        '如果确认是进价填错了，改商品的进价，之后的出库成本会按新进价算；'
                        '已经开出去的单据不会重算（账要留痕）。',
                  ),
                  // 2026-12-03（用户反馈）：这两条来自真实库核验时遇到的疑问，
                  // "看着不对、其实是对的" —— 写进 FAQ，省得他再来问一遍。
                  _Faq(
                    '库存数和我自己算的对不上，是不是漏记了？',
                    '先看有没有做过**盘点**。盘点不只是"改个数字"：'
                        '系统会按"实盘 − 账面"生成一条库存流水，差额就是那次的盘亏/盘盈。\n\n'
                        '所以：\n'
                        '· 只要盘过一次，库存流水里就会多出一条你没开单的记录 —— 这是对的；\n'
                        '· 盘亏的金额会算进当期毛利（盘盈不算毛利，它是货变多了）。\n\n'
                        '核对办法：打开「单据」找那天的盘点单，看「实盘」和当时的「账面」，'
                        '两者之差应该正好等于你觉得对不上的数。',
                  ),
                  _Faq(
                    '客户明明欠我 5 百，为什么这里只显示 5 块？',
                    '大概率是**退货还没退款**。\n\n'
                        '举个例子：客户买了 1200 的货，你退了 1200 的单，但钱还没退给他 —— '
                        '这时账上要同时体现两件事：\n'
                        '· 他欠你 1200（原单还没收的钱）\n'
                        '· 你欠他 1200（该退给他的钱）\n'
                        '两者一抵，净额就是 0。看起来"欠款消失了"，其实是**互相抵消**了。\n\n'
                        '想看明细：打开这位往来方的详情，逐笔看「应收 / 应付」，'
                        '再打开那张退货单看「已退款」是多少。',
                  ),
                  // §AJ·AI-5：按箱进、按个卖是用户第一天就会撞上的问题
                  _Faq(
                    '我按箱进货、按个卖怎么办？',
                    '把商品的「单位」填成个（最小的售卖单位）。\n\n'
                        '比如矿泉水 1 箱 = 48 瓶：\n'
                        '· 进货 3 箱 → 数量录 144（3 × 48），单价按箱价 ÷ 48 换算\n'
                        '· 卖 1 瓶 → 库存变成 143\n'
                        '· 卖一整箱 → 数量录 48\n\n'
                        '$packageConversionHint\n\n'
                        '系统按「个」记账，你心里按「箱」想就行。',
                  ),
                  // §AE-6：恢复写成**六步能照做**的形式（带真实路径）
                  _FaqGroup('备份与恢复'),
                  _Faq(
                    '备份放在哪？数据弄丢了怎么找回来？',
                    '备份放在$_backupFolder，名字里带日期。'
                        '每天首次打开软件会自动备份一次，最近 30 天的都留着，'
                        '每个星期最早的那一份会一直留着。\n\n'
                        // §CV·八十 批 1 ⑤：与手册**同一份步骤**（模板在 app 包）
                        '要恢复的话，照着做：\n'
                        '${<String>[for (int i = 0; i < backupRestoreStepTemplates.length; i++) '${i + 1}. ${backupRestoreStepTemplates[i].replaceAll('{data}', _dataFolder).replaceAll('{backup}', _backupFolder)}'].join('\n')}\n\n'
                        '第 4 步「先改名再粘贴」别省 —— 万一贴错了，原来那份还在。',
                  ),
                  // §AE 遗漏 8：诚实地告诉用户边界，不假装「备份万能」
                  _Faq(
                    '备份和数据在同一个硬盘，够安全吗？',
                    '备份解决的是「删错了、操作错了」，不是「硬盘坏了」。'
                        '备份就在数据文件夹旁边，整块硬盘坏掉的话两份都会丢。'
                        '重要的数据请自己再复制一份到 U 盘或另一台电脑上。',
                  ),
                  // §AF 遗漏 5：用户看到「导出」会以为能当备份用 —— 明说不能
                  _FaqGroup('导出与交账'),
                  _Faq(
                    '「导出」和「备份」是一回事吗？',
                    '不是，两个都要用。\n'
                        '导出：给会计、给人看的 —— CSV 文件，Excel / WPS 能打开，'
                        '但不能用它恢复软件。\n'
                        '备份：给自己防丢的 —— 数据库文件，只有神算子能恢复，'
                        '但会计打不开。\n'
                        '一句话：导出不能用来恢复，备份不能给会计看。',
                  ),
                  // §AF 六：出口在每页右上角，用户要知道从哪儿点
                  _Faq(
                    '怎么把数据给会计？',
                    '1. 打开「单据」页（或商品 / 库存 / 往来方页）\n'
                        '2. 选好时间范围\n'
                        '3. 点右上角「导出…」\n'
                        '4. 导出完点提示里的「打开文件夹」，用微信发出去'
                        '或复制到 U 盘\n\n'
                        '导出的文件完全属于你：它是一个普通的 CSV 文件，'
                        'Excel / WPS / 记事本都能打开。就算哪天不用神算子了，'
                        '这些数据还是你的。',
                  ),
                  // §AF 遗漏 8（Excel 版）：BOM 能解决 99%，剩下 1% 要有逃生门
                  _Faq(
                    'Excel 打开导出文件是乱码怎么办？',
                    '不要双击文件，改用导入：打开 Excel → 数据 → '
                        '从文本/CSV → 选这个文件 → 编码选 '
                        '「65001: Unicode (UTF-8)」 → 加载。\n'
                        '（少数很旧的 Excel 版本才会乱码；WPS 一般直接双击就正常。）',
                  ),
                  // §AG-3：不购买证书就会弹 SmartScreen —— 与其让用户自己猜
                  // （或吓得不敢用），不如把已知摩擦写清楚。**「只需要做一次」是关键**：
                  // 它回答的是「我每次打开都要这么麻烦吗」。
                  _FaqGroup('系统提示'),
                  _Faq(
                    '为什么打开时弹出蓝色警告？',
                    '这是 Windows 对「没有购买数字证书的软件」的默认提示，'
                        '不是病毒警告。\n\n'
                        '解决办法：\n'
                        '1. 点「更多信息」\n'
                        '2. 点「仍要运行」\n\n'
                        '只需要做一次，以后打开不会再提示。',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// FAQ 分组标题（批 3 第 17 条）。
///
/// 12 条 FAQ 平铺时用户找不到 —— 分组后每段 2–3 条，扫一眼就知道去哪段找。
/// **不重排原顺序**（顺序本身已经成组），只插标题。
class _FaqGroup extends StatelessWidget {
  const _FaqGroup(this.label);

  final String label;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Text(
        label,
        style: TextStyle(
          height: 1.6,
          fontWeight: FontWeight.w700,
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

/// 一条 FAQ：问题（加粗）+ 答案
class _Faq extends StatelessWidget {
  const _Faq(this.question, this.answer);

  final String question;
  final String answer;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            'Q：$question',
            style: const TextStyle(height: 1.6, fontWeight: FontWeight.w700),
          ),
          Text(
            'A：$answer',
            style: TextStyle(
              height: 1.6,
              color: theme.textTheme.bodySmall?.color,
            ),
          ),
        ],
      ),
    );
  }
}

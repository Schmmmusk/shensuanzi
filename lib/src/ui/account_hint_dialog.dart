/// 「去账户页建一个新账户」的提示对话框（2026-12-02 用户裁定 ②）。
///
/// ## 为什么**不在**开单页里写账户
///
/// 用户裁定原话：「告知用户去左侧账户页创建（提示草稿已保存），不做页内写操作」。
///
/// 三个理由（合并时一并记下）：
/// 1. **账户是主数据**，走的是 `AccountService` + 主数据同步通道；开单页只持有
///    `List<Account>` 快照，页内建账户会绕过主数据的 upsert 收敛；
/// 2. **手机端**开的是单据队列，主机没有的账户会让这张单在主机侧落不下去；
/// 3. 开单页是**高频写**路径，多一条主数据写通路 = 多一种失败回滚要处理。
///
/// 所以这里只做一件事：**把用户送到正确的地方**，并告诉他这单不会丢。
library;

import 'package:flutter/material.dart';

import 'package:shensuanzi_core/shensuanzi_core.dart';

import 'app_dialog.dart';

/// 弹一个「去账户页建」的说明框。[hasDraft] = 这单已经有内容，提示"草稿已保存"。
Future<void> showAddAccountHint(
  BuildContext context, {
  required bool hasDraft,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => AppDialog(
      title: const Text('新建账户'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('账户在「账户」页里建：', style: TextStyle(height: 1.7)),
          const SizedBox(height: 6),
          const Text(
            '点左侧（手机上在「我的」里）的「账户」→ 新建账户 → '
            '名字写「现金」就行，期初余额不填也可以。',
            style: TextStyle(height: 1.7),
          ),
          if (hasDraft) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              '这单的草稿已经自动保存，建完账户回来接着开，不用重新填。',
              style: TextStyle(
                height: 1.7,
                color: Theme.of(ctx).colorScheme.primary,
              ),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('add-account-hint-ok'),
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('知道了'),
        ),
      ],
    ),
  );
}

/// 下拉里的「+ 添加新账户」哨兵项。
///
/// `DropdownButton` 要求 `items` 里的 `value` 唯一且**不会**真的落到
/// `pay.account` 上 —— 选中它只会弹说明，所以它永远不是这一单的账户。
final Account addAccountSentinel = Account(
  id: '__add_account__',
  name: '+ 添加新账户',
  type: AccountType.cash,
  createdAt: 0,
  updatedAt: 0,
);

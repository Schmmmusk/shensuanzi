#!/usr/bin/env python3
"""把便携包打成 MSI 安装包（WiX 6）。

设计要点（2026-12-12，1.0.0 首次兑现 README 里「计划中：安装包」）：

- **输入就是便携包的 zip**，不另扫 Release 目录 —— 两处分头收集迟早不一致。
  便携包里有什么，MSI 就装什么（含 `LICENSE` / `THIRD_PARTY.md` / 手册 / 运行库）。
- 解压到 `build/msi_stage/app`（**纯 ASCII 路径**：WiX 对中文路径的日志与
  部分工具链不友好，这里不为难它）。
- 卸载**不碰账本**：数据目录由软件首次启动时问用户，MSI 只装程序。
- 同 `UpgradeCode` ⇒ 覆盖升级（`MajorUpgrade`），旧版本自动下线。

用法：
    python packaging/make_msi.py            # 用 build/dist 里最新的 zip
    python packaging/make_msi.py <zip路径>
"""
from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import sys
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIST = os.path.join(REPO, 'build', 'dist')
STAGE = os.path.join(REPO, 'build', 'msi_stage')
WXS = os.path.join(REPO, 'packaging', 'installer.wxs')


def latest_zip() -> str:
    if len(sys.argv) > 1:
        return os.path.abspath(sys.argv[1])
    if not os.path.isdir(DIST):
        raise SystemExit('❌ build/dist 不存在 —— 先跑 packaging/make_release.py')
    zips = [
        os.path.join(DIST, f)
        for f in os.listdir(DIST)
        if f.endswith('.zip') and 'win64' in f
    ]
    if not zips:
        raise SystemExit('❌ build/dist 里没有 win64 的 zip —— 先跑 packaging/make_release.py')
    return max(zips, key=os.path.getmtime)


def version_of(zip_path: str) -> str:
    # 文件名形如 神算子-v1.0.0-win64.zip
    base = os.path.basename(zip_path)
    start = base.find('-v') + 2
    end = base.find('-win64')
    if start < 2 or end < 0:
        raise SystemExit(f'❌ 从文件名里认不出版本号：{base}')
    return base[start:end]


def stage(zip_path: str) -> str:
    if os.path.isdir(STAGE):
        shutil.rmtree(STAGE)  # 只删自己的构建暂存目录
    os.makedirs(STAGE)
    with zipfile.ZipFile(zip_path) as z:
        z.extractall(STAGE)
    roots = [d for d in os.listdir(STAGE) if os.path.isdir(os.path.join(STAGE, d))]
    if len(roots) != 1:
        raise SystemExit(f'❌ 解压后应只有一个顶层目录，实际：{roots}')
    app = os.path.join(STAGE, 'app')
    os.rename(os.path.join(STAGE, roots[0]), app)
    return app


def find_wix() -> str:
    for cand in (
        os.path.join(os.path.expanduser('~'), '.dotnet', 'tools', 'wix.exe'),
        shutil.which('wix'),
    ):
        if cand and os.path.isfile(cand):
            return cand
    raise SystemExit(
        '❌ 找不到 WiX（wix.exe）。安装：dotnet tool install --global wix --version 6.*'
    )


def main() -> int:
    zip_path = latest_zip()
    version = version_of(zip_path)
    app = stage(zip_path)
    wix = find_wix()

    out = os.path.join(DIST, f'shensuanzi-{version}-x64.msi')
    # 中间产物（.wixpdb 调试符号）放进暂存目录：`build/dist` 只留**发给用户的文件**
    pdb = os.path.join(STAGE, f'shensuanzi-{version}.wixpdb')
    cmd = [
        wix,
        'build',
        '-arch', 'x64',
        '-pdb', pdb,
        # 安装向导（许可页 / 安装位置 / 维护模式）来自 UI 扩展。
        # `-loc` = 官方 zh-CN 语言包（WiX 6 的 UI 扩展只带英文；
        # 该文件由用户 2026-12-12 从 wix 仓库取回，放在 packaging/wix/ 下）。
        '-ext', 'WixToolset.UI.wixext',
        '-loc', os.path.join(REPO, 'packaging', 'wix', 'WixUI_zh-CN.wxl'),
        '-d', f'Src={app}',
        '-d', f'Repo={REPO}',
        '-d', f'ProductVersion={version}.0',
        '-o', out,
        WXS,
    ]
    print('🔨', ' '.join(cmd))
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='replace')
    if proc.returncode != 0:
        print(proc.stdout)
        print(proc.stderr)
        raise SystemExit(f'❌ wix build 失败（退出码 {proc.returncode}）')
    print(proc.stdout.strip() or '(wix 无输出)')

    size = os.path.getsize(out)
    digest = hashlib.sha256()
    with open(out, 'rb') as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b''):
            digest.update(chunk)
    sha = digest.hexdigest()
    with open(out + '.sha256', 'w', encoding='utf-8', newline='\n') as fh:
        fh.write(f'{sha}  {os.path.basename(out)}\n')

    print(f'\n✅ {out}')
    print(f'   {size / 1024 / 1024:.1f} MB   sha256 {sha}')
    print('   装完数据目录仍由软件首次启动时询问；卸载不删账本。')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

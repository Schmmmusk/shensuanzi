# Windows 构建与运行

> 本文只讲**构建这一步**的坑。数据放哪见 [`data_directory.md`](data_directory.md)，
> 测试怎么跑见 [`testing.md` §零](testing.md)。

## 零、换台机器：环境准备清单（2026-09-30）

克隆到**另一台电脑**后、`flutter build windows` 之前，需要下面这些。
**只有第 1 项是「本来就知道的」** —— 其余按顺序补齐，其中**第 4 项是本项目最特有的坑**。

| # | 准备项 | 为什么需要 | 怎么确认 |
|---|---|---|---|
| 1 | **Flutter SDK**（**Dart ≥ 3.11**，对应 Flutter **≥ 3.41**） | 构建 Flutter 应用 | `flutter --version`；`pubspec.yaml` 钉的是 `sdk: ^3.11.0` |
| 2 | **Visual Studio 2022 +「使用 C++ 的桌面开发」工作负载** | Flutter **Windows 桌面**的**硬性依赖**（CMake + MSVC + Windows SDK 都在这个工作负载里）。没有它 `flutter build windows` **一步都跑不起来**，且报错发生在 CMake 阶段、与 Dart 代码无关 | `flutter doctor` 里 `Visual Studio - develop Windows apps` 是 ✅ |
| 3 | **Git** | 克隆与版本管理 | `git --version` |
| 4 | ⚠️ **SQLite 源码预置** `third_party/sqlite3/` | **本项目最特有的坑**：`.gitignore` 排除了 `third_party/` ⇒ **克隆下来没有它** ⇒ 首次构建在 CMake 配置阶段联网下载 `sqlite.org` 的 tarball（国内主站超时 ⇒ 0 字节 ⇒ 配置失败） | 按本文 **§三** 预置（镜像站 + 剥顶层目录）；构建时打印 `[shensuanzi] 使用本地 SQLite 源码` 即成功 |
| 5 | **Python 3**（**仅打包时需要**） | `packaging/make_release.py` 只用标准库；`packaging/make_icon.py` 需要 `Pillow`（**只在要改图标时**） | `python --version`；改图标才 `pip install pillow` |
| 6 | **纯 Dart 测试的原生库**（三个包的 `dart test`） | 纯 Dart 环境**不含** SQLite 原生库，测试时要能加载 | 查找顺序 `SQLITE3_DLL` → `sqlite3.dll` → `C:\Windows\System32\winsqlite3.dll`。**Win10/11 多数靠最后一项兜底即可通过**；真失败再设 `SQLITE3_DLL` |
| 7 | 网络：`flutter pub get` 要通 pub 源 | 拉依赖 + Flutter 首次物料下载 | 国内**可选**设 `PUB_HOSTED_URL` / `FLUTTER_STORAGE_BASE_URL` 镜像**加速**。⚠️ 但**它会让 `pubspec.lock` 抖一遍** —— **不要提交那个抖动**，见下方 ⚠️ |

**不需要准备的**（省得白装）：

| 项 | 为什么不用 |
|---|---|
| 单独装 Dart SDK | Flutter SDK **自带** Dart |
| 装 SQLite 本体 | 生产由 `sqlite3_flutter_libs` 提供；构建期用 §三 的源码现场编译 |
| Android SDK / JDK | Android 端**尚未开工**（批次 3）；现在做 Windows 不需要 |
| Node.js | 项目里没有任何 JS 构建步骤 |
| VS Code / Android Studio | 命令行即可（`flutter` / `dart` / `python`）；用不用编辑器随你 |

**两台机器之间的一致性**：构建与打包所需的**一切**都已入库 ——
`pubspec.lock`（根 + 三个包共 4 份）、`packaging/用户手册.html`、`packaging/使用说明.txt`、
`test/fixtures/v1_empty.db`（迁移化石）⇒ 克隆后 `flutter pub get` 会装到**同一批依赖版本**，
不需要手动对齐。**唯二例外**已在上面点明：`third_party/sqlite3/`（第 4 项，必须手工预置）
与 `build/`（产物，按需重新构建）。

> ⚠️ **`pubspec.lock` 里的 `url:` 一律是 `pub.dev`** —— 这是**项目的约定**，
> 不是「碰巧」（2026-10-03 裁定，`docs/reply_review.md` §BB 审查意见 · 一）。
>
> 背景：`url:` 会跟着 `PUB_HOSTED_URL` 走。有人在镜像下 `pub get` 过，
> 于是 lock 里**所有** `url:` 都变成镜像地址 —— 版本一个没变、文件却整片翻红
> （当时实测 **44 行**）。
>
> **为什么要统一到 `pub.dev`**：这不是"哪个快"的问题，是**谁能零配置上手**。
> 开源项目的第一份 PR 大概率来自**没用过国内镜像的人**；留一条"必须配镜像
> 否则每次 `pub get` 都抖 diff"的规矩，等于把维护者本地的环境选择
> 变成**每个贡献者都得先学的暗规则**。统一到 `pub.dev` 是一次性成本换**长期零负担**。
>
> **国内想加速可以**（设镜像跑 `pub get` 确实快），**但别把那个抖动提交上去**：
>
> ```powershell
> # 只是本地加速 —— 装完之后 `git checkout -- pubspec.lock` 把抖动丢掉
> $env:PUB_HOSTED_URL = "https://pub.flutter-io.cn"; flutter pub get
> git checkout -- pubspec.lock
> ```
>
> 判断「这次抖动要不要留」只需看一件事：**`pubspec.lock` 的 diff 里有没有 `url:` 那一行**。
> 有 ⇒ 是环境差异，丢；没有、只有版本号 ⇒ 是真的依赖变更，留。

> ⚠️ **若这台机器设了代理**：Windows 的环境块允许 `HTTP_PROXY` 与 `http_proxy`
> **同时存在**，而 MSBuild 的 CL.exe 任务用的是**大小写不敏感**的字典 ⇒ 抛
> `MSB6001 … 已添加项。字典中的关键字:"HTTP_PROXY"`，**C/C++ 直接编不了**
> （表现成「找不到编译器」，很容易误判成没装 Visual Studio）。
> 规避：构建前清掉**小写**那一组 ——
> Git Bash：`env -u http_proxy -u https_proxy flutter build windows`。

## 一、症状：应用**一直起不来**，但代码全绿

`flutter run -d windows` / `flutter build windows` 失败。特征很固定：

- 失败发生在 **CMake 配置阶段**（还没轮到 Dart 代码）
- 报错里出现 `sqlite3-populate` / `_deps/sqlite3-subbuild` / `Failed to download`
- 磁盘上留下这样的痕迹：

```text
build/windows/x64/_deps/sqlite3-subbuild/.../src/
  sqlite-autoconf-3520000.tar.gz     ← 0 字节
build/windows/x64/_deps/sqlite3-src/ ← 空目录
```

**这与 Dart 代码无关**：`flutter analyze` 全绿、`flutter test` 全绿，照样起不来。
排查时别在 `lib/` 里找问题。

## 二、根因

`sqlite3_flutter_libs`（给 Windows / Android 提供 SQLite 原生库的插件）
在**配置阶段**用 CMake 的 `FetchContent` 现场下载 SQLite 源码：

```text
https://sqlite.org/2026/sqlite-autoconf-3520000.tar.gz
```

国内直连 `sqlite.org` **主站**会超时或被中途掐断（实测 `curl` 报
`(56) schannel: server closed abruptly`，`https://sqlite.org` 连 25 秒超时），
于是下载到 **0 字节** → 解压失败 → 目录是空的 → 配置失败。
它的镜像站在国内是通的（见下）。

## 三、一次性准备：把源码放到本地，跳过下载

`windows/CMakeLists.txt` 里有一段守卫：只要下面这个目录里同时有
`sqlite3.c` 和 `sqlite3.h`，就用它，**不再联网**；没有就照旧联网下载
（**行为与改动前完全一致**，所以这个守卫本身不会引入新风险）。

```text
third_party/sqlite3/
├── sqlite3.c        ← 必须有（≈ 9.4 MB）
├── sqlite3.h        ← 必须有（≈ 680 KB）
└── sqlite3ext.h
```

### 1. 下载（目标 3,258,980 字节）

主站不通就用它的镜像 —— `www2` / `www3` 是**同一个文件**：

```bash
cd /d/shensuanzi/shensuanzi
curl -L --retry 3 -o third_party/sqlite-autoconf-3520000.tar.gz \
  https://www2.sqlite.org/2026/sqlite-autoconf-3520000.tar.gz
```

下完先看大小：**3,258,980 字节**。差得远（尤其 0 字节）就是没下成，重来。

### 2. 解压（**必须剥掉顶层目录**）

压缩包里的顶层是 `sqlite-autoconf-3520000/`，要剥一层，
让 `sqlite3.c` 直接落在 `third_party/sqlite3/` 下：

```bash
mkdir -p third_party/sqlite3
tar xzf third_party/sqlite-autoconf-3520000.tar.gz \
  -C third_party/sqlite3 --strip-components=1
```

> 守卫其实也认「保留顶层目录」的形状（`third_party/sqlite3/sqlite-autoconf-*/`），
> 但剥掉更清爽，也不会在插件升版后和新目录混在一起。

### 3. 校验

```bash
ls -l third_party/sqlite3/sqlite3.c third_party/sqlite3/sqlite3.h
```

期望两个文件都在、都远大于 0 字节。**一个 0 字节文件就是没下成。**

`third_party/` 已在 `.gitignore` 里 —— 它是**一次性构建前提**，不入库。
想改成「克隆下来就能离线构建」，把 `.gitignore` 里那一行去掉并把目录提交即可
（代价是仓库多 ~12 MB 第三方源码，且 SQLite 升级要跟着提一次）。

## 四、构建

```powershell
cd D:\shensuanzi\shensuanzi
flutter clean
flutter pub get
flutter run -d windows
```

配置阶段应当打印一行确认它用上了本地源码：

```text
[shensuanzi] 使用本地 SQLite 源码：D:/shensuanzi/shensuanzi/third_party/sqlite3
```

- 看到这行 ⇒ 这一轮**不会再下载**，跑到 `build/windows/x64/runner/Debug/shensuanzi.exe` 就算成功
- 看到「未发现本地 SQLite 源码，将联网下载」⇒ §三 的目录形状不对（多半是没剥顶层目录）

## 五、为什么不用别的办法

| 备选 | 不采用的原因 |
|---|---|
| 每次构建挂代理 | 代理是**环境的偶然条件**，换台机器 / 换个人就复现同样的问题；而且实测走代理下这个包也会被中途掐断 |
| 把 tarball 塞进 `build/_deps/...` | 插件的 `FetchContent_Declare` **没配 `URL_HASH`**，CMake 发现本地已存在这个文件会**先删掉再重下** |
| 换成预编译的 `sqlite3.dll` | 要改插件自己的 CMake，且升级 Flutter / 插件时会丢 |
| 直接提交 `sqlite3.c` | 9.4 MB 的第三方 blob；真需要时再改（见 §三 末） |

## 六、升级 SQLite

版本号钉在插件里（当前 `sqlite3_flutter_libs 0.5.42` → `sqlite-autoconf-3520000`）。
插件升版后：按新版本号重新下载、重新解压到**同一个目录**即可，
守卫只看「文件在不在」，不认版本号。

## 七、中文注释与 C4819（改过 `windows/` 下的 C++ 才会遇到）

**症状**：`flutter run` 报

```text
windows\runner\main.cpp(1,1): error C2220: 以下警告被视为错误
windows\runner\main.cpp(1,1): warning C4819: 该文件包含不能在当前代码页(936)中表示的字符
```

**根因**：本项目源码一律 UTF-8（无 BOM），而这个 `.cpp` 里有**中文注释**。
MSVC 默认按**系统代码页**（简体中文机器 = 936 / GBK）解码源文件 ——
UTF-8 的中文在 936 下是非法字节序列 ⇒ 报 C4819；
而 `apply_standard_settings` 里带着 `/WX`（警告即错误）⇒ C4819 变成 C2220 ⇒ **直接编译失败**。

> ⚠️ **只修一半的坑**：把窗口标题写成 `L"\u795e\u7b97\u5b50"` 只解决了
> **字符串字面量**；**注释里的中文照样触发 C4819** —— 2026-09-26 就是这么翻的车。

**处置**：`windows/runner/CMakeLists.txt` 给应用目标加 `/utf-8`：

```cmake
target_compile_options(${BINARY_NAME} PRIVATE "$<$<COMPILE_LANGUAGE:C,CXX>:/utf-8>")
```

`/utf-8` = `/source-charset:utf-8` + `/execution-charset:utf-8`，明确告诉编译器
「源文件是 UTF-8」。

**`$<COMPILE_LANGUAGE:C,CXX>` 不能省** —— 否则这个选项会被一起传给资源编译器
`rc.exe`，而它不认 `/utf-8`。

| 做法 | 结论 |
|---|---|
| **给应用目标加 `/utf-8`** | ✅ 采纳：注释仍可写中文，与仓库其它文件一致 |
| 只把字符串转义成 `\uXXXX` | ❌ 只解决字面量，注释照样报错 |
| 源文件存成 UTF-8 **带 BOM** | 🔸 也能用（MSVC 认 BOM），但给文件加了隐形字节 |
| 中文注释全改英文 | 🔸 可行，但把仓库唯一的语言规范破了 |

**排查手法**：扫一遍 `windows/` 下有没有**非 ASCII** 的源文件 ——
只有「既含非 ASCII、又会被 `cl.exe` 编译」的文件才会报。
注意 `windows/CMakeLists.txt` 里的中文注释**没问题**（CMake 自己按 UTF-8 读脚本），
别照着它一起改。

### 7.1 `Runner.rc` 保持**纯 ASCII**（2026-09-29 裁定：不是做不到中文，是**代价远超收益**）

**先把事实说准**（本节早先版本有一处不精确，已按裁定纠正）：

> ⚠️ `rc.exe` **是支持 `/utf-8` 的** —— MSVC 2019（16.x）起就有，
> 前提是 Windows SDK **10.0.17763 或更新**。「rc.exe 不认 `/utf-8`」是误传。
>
> 仍然成立的是：Flutter 生成的 CMake 里 `/utf-8` 写成
> `$<$<COMPILE_LANGUAGE:C,CXX>:/utf-8>` —— **语言限定**让它只作用于 C/C++，
> **不会传给资源编译器**。于是现状下 `runner/Runner.rc` 由 `rc.exe`
> **按系统代码页解码**（简体中文机器 = GBK），UTF-8 中文注释**会变乱码**。

**裁定**：`Runner.rc` 保持纯 ASCII（要写说明就写英文，或写进本文件）。
这条由 `test/version_test.dart` 的断言守着（扫该文件的非 ASCII 字节）。

**为什么不是「加 `/utf-8`」或「改 UTF-16」** —— 三条路摆在一起看：

| 方案 | 技术上可行？ | 真实代价 |
|---|---|---|
| A 保持英文 | ✅ | 零成本（属性页与裁定原文有差异） |
| B 整文件 UTF-16 LE with BOM | ✅ | 仓库里**唯一的异类文件**；将来第一个编辑它的合作者会困惑 |
| C 给 rc.exe 传 `/utf-8` | ⚠️ **看工具链** | ① **所有构建者**的 SDK 必须 ≥ 10.0.17763 —— 一个人能建、另一个人建不了，是最难查的那种 bug；② 要在 Flutter 生成的 CMake 配置里找到 rc.exe 的参数入口，不是「改一行」 |

**判断原则**：**构建输入的编码一致性 > 一个几乎没人看的属性页。**

- `Runner.rc` 是仓库里唯一的构建资源文件 —— 它变 UTF-16 就是「唯一需要单独理由的文件」，
  例外会扩散（下一个是 `app.manifest`？），且**单向、难回收**。
- 用户感知路径 **100% 是中文**：窗口标题（`main.cpp` 里 `\u` 转义的「神算子」）、
  任务栏 / Alt+Tab（走窗口标题）、开始菜单（exe 文件名 + 图标）、帮助页（中文）。
  属性页是唯一例外 —— 而它恰好是用户几乎不打开的地方。

**英文属性串的写法（2026-09-29 裁定）**：
`FileDescription` = `Shensuanzi - Inventory & Bookkeeping`（`&` 代替 `and` 更紧凑 ——
属性对话框那一栏约 40 字符；**首字母大写**是 Windows 资源字符串的惯例）。
由 `test/version_test.dart` 钉住。

**⚠️ `shensuanzi.exe` 的文件名也保持英文 —— 与上面是同一条原则的两个落点**，不是独立决定：

| 若改成「神算子.exe」 | 后果 |
|---|---|
| zip 解压 | zip 的 UTF-8 标志位不被所有解压器尊重，**Windows 自带解压器可能按 GBK 解出乱码文件名** |
| 命令行 / `.bat` / 脚本 | 中文路径需要代码页配合，脚本场景易碎 |
| 开始菜单 / 任务管理器 | 显示的是 exe 文件名 —— `shensuanzi` 配上图标反而**稳**，不像半成品 |

**留个口子（记下来但不做）**：将来若做 **MSIX 安装包**，文件属性走 `appxmanifest`
（那是 UTF-8 的 XML），中文属性**会自然出现**，且 MSIX 属性页**覆盖** exe 属性页 ——
与现在的英文 `Runner.rc` 属性**不冲突**，无需回改。

## 八、发布与打包

> 目标：把 `flutter build windows --release` 的产物变成**用户能双击运行**的一包东西。
> 当前分发形式是**便携 zip**（解压即用、不需要管理员权限、不写 `Program Files`）。
> ✅ **「解压即用」现在是字面意思**：VC++ 运行库的三个 dll **随包放在 exe 同目录**
> （2026-11-17 落地，N-l）。裸 Windows / LTSC 不必先装任何东西、也不需要管理员权限。
> 依据、来源与代价见 §8.4.1。

### 8.1 产物长什么样（实测，2026-09-29）

`build/windows/x64/runner/Release/` 共 **16 个文件 / 30.4 MB**：

| 文件 | 大小 | 说明 |
|---|---|---|
| `shensuanzi.exe` | **409 KB** | 启动器。**其中 361 KB 是应用图标**（内嵌 ICO，见 `packaging/make_icon.py`） |
| `flutter_windows.dll` | 20.8 MB | Flutter 引擎（**体积主要在这里**） |
| `data/app.so` | 6.2 MB | 应用的 AOT 快照（Dart 代码编译结果） |
| `data/icudtl.dat` | 842 KB | 国际化数据 |
| `data/flutter_assets/` | ~2.1 MB | 字体（Material / Cupertino 图标）、着色器、`NOTICES.Z` |
| `sqlite3.dll` | 1.4 MB | SQLite 引擎 |
| `sqlite3_flutter_libs_plugin.dll` | 9.7 KB | 插件外壳 |
| `file_selector_windows_plugin.dll` | 108 KB | 「选择文件夹」对话框 |
| `native_assets.json` | 45 B | 原生资源清单 |

打包后共 **19 个条目**（上面的 16 个 + `使用说明.txt` / `LICENSE` / `THIRD_PARTY.md`），
未压缩 **30.8 MB** → 压缩后 **12.8 MB**（deflate）—— 这就是用户下载的大小。

### 8.2 打包步骤

**两条命令**（在仓库根）：

```bat
cd /d D:\shensuanzi\shensuanzi
flutter build windows --release
python packaging\make_release.py
```

**要出 MSI 安装包**，在上面两步之后加一条（需要 WiX 6）：

```bat
python packaging\make_msi.py
```

- 前置：`dotnet tool install --global wix --version 6.*`（本机已装 6.0.2）；
- 输入**就是上一步产出的 zip**（不另扫 `Release/`，避免两处分头收集导致清单不一致）；
- 产出 `build/dist/shensuanzi-<版本>-x64.msi` + `.sha256`；
- 打包器 `perMachine` 装到 `Program Files\神算子`，**卸载不碰账本**；同 `UpgradeCode`
  支持覆盖升级；
- **安装向导是中文**：`WixUI_InstallDir`（许可 → 安装位置 → 安装 → 完成）+ 官方语言包
  `-loc packaging/wix/WixUI_zh-CN.wxl`（WiX 6 的 UI 扩展**只带英文**，这个 wxl 要自己取：
  `https://raw.githubusercontent.com/wixtoolset/wix/main/src/ext/UI/wixlib/WixUI_zh-CN.wxl`）；
- **许可页** = `packaging/license.rtf`（中文要点 + AGPL 原文）。改 `LICENSE` 后要重新生成它；
- 开始菜单里有「卸载神算子」（`msiexec /x`）—— 老人不必翻「设置 → 应用」；
- 包代码页 **936**（GBK）：`0x34` 类错误（"code page invalid for summary information"）
  是因为写了 65001 —— MSI 摘要信息不接受 UTF-8 代码页；
- ⚠️ **「标题」那一栏改不了**：WiX 6 的 `SummaryInformation` 只开放
  `Description` / `Keywords` / `Manufacturer`，资源管理器里仍显示 `Installation Database`。
  要改得用 MSI API 后处理（`MsiSummaryInfoSetProperty`），暂不做；
- 校验：`wix msi validate build/dist/shensuanzi-<版本>-x64.msi` 必须 **0 error**
  （ICE38/43/57 是「per-machine 安装 + 快捷方式 KeyPath」的经典坑：
  快捷方式组件的 KeyPath **必须是 HKCU**，实测用 HKLM 会被三条 ICE 同时拦下）。

> ⚠️ **报 `LNK1104: 无法打开文件 ...shensuanzi.exe` = 旧 exe 被占用**，不是构建坏了：
> ① 软件本体还开着（先退出神算子）；② **「文件属性」对话框开着也会锁** ——
> 资源管理器在属性页打开期间持有文件句柄（2026-09-29 真实踩过：
> 核对新 FileDescription 后忘了关属性框，下一次构建直接挂）。
> 关掉再重跑即可，无需清理任何目录。

`packaging/make_release.py` 做四件事（**每一条都对应一次真实踩坑**）：

1. **拦「拿旧产物打包」** —— 比对 `Release/shensuanzi.exe` 与全部构建输入
   （`lib/` `packages/` `windows/runner/` `pubspec.yaml` `pubspec.lock`）的时间戳，
   有比 exe 新的就**直接停**并列出是哪几个文件。
   > 这是发布流程里最贵的错误：发了旧代码，从外表完全看不出来，用户报问题也查不出原因。
   > 确认那些改动不影响产物时才用 `--force` 跳过。
2. **拦「随包文件漏了」** —— `EXTRA` 清单里任一文件缺失即中止（`LICENSE` 漏了就是违反自己的许可）。
3. **拦「版本号有两处」** —— 从 `pubspec.yaml` 取版本（`0.1.0+1` → `0.1.0`），
   与 `packaging/使用说明.txt` 里印的版本比对。`test/version_test.dart` 钉的是 Dart 侧那一半，
   这里钉文档侧那一半。
4. 压成 zip + 写 `.sha256`。

产物：

```
build/dist/神算子-v0.1.0-win64.zip
build/dist/神算子-v0.1.0-win64.zip.sha256
```

> ⚠️ **这个脚本不删除任何文件**。重跑会直接覆盖同名 zip（`zipfile` 的 `'w'` 模式），
> 不需要先清理什么 —— 以前那版先 `rmtree` 再 `copytree` 的写法是没必要的危险动作。
> 中文目录名在 zip 里带 **UTF-8 标志位**（打包时已断言），Windows 资源管理器解压不会乱码。

### 8.3 随包必须带的文件（少了要回来补）

| 文件 | 为什么必须带 |
|---|---|
| `LICENSE` | **AGPL-3.0 的分发要求** —— 不给许可文本属于违反自己的许可 |
| `THIRD_PARTY.md` | 第三方组件与字体的声明（含「**未内嵌中文字体**」这一条，见文件内说明） |
| `使用说明.txt` | 目标用户不会打开 `.md` 文件 —— 必须是 `.txt`，且**UTF-8 带 BOM** |
| `用户手册.html` | 完整用户手册（**自包含网页**，双击浏览器打开、可打印）。内容与软件内「帮助 → 查看完整手册」**同源**（都出自 `manual_content.dart`）；**改了手册内容或版本号后要重新生成**：`cd packages/shensuanzi_app && dart run tool/make_manual_html.dart`。`make_release.py` 会校验它的版本戳 |

> **`README.md` 刻意不进包**（与本节早先版本不同）：它是**面向仓库**的 ——
> 顶部就有「怎么构建 / 换台机器克隆下来构建不了」，用户解压后读到会以为要装开发环境。
> 用户那份文档是 `使用说明.txt`，一页讲完「怎么开始 / 蓝屏提示 / 怎么删」。

> ⚠️ `packaging\使用说明.txt` 是**版本化文件**（在仓库里），不是每次现写的 ——
> 改文案要改仓库里那份，否则发的包和仓库对不上。
> 它存成 **UTF-8 with BOM + CRLF**：老版本记事本与第三方编辑器都能正确识别。
> 上面三项由 `make_release.py` 的 `EXTRA` 清单强制校验，漏一个就打不出包。

### 8.4 首发验证清单（**必须在干净环境走一遍**）

用一台**没装过 Flutter 的电脑**（或新建一个 Windows 虚拟机 / 沙箱账户）：

> ✅ **不要在第 0 步装 VC++ 运行库** —— 那正是这一趟要验的东西。三个 dll 已随包放在
> exe 同目录（§8.4.1），裸机应当**什么都不装就能起来**；顺手装了 `VC_redist` 就分不清
> 是随包生效还是系统里本来就有，这趟白跑。

| # | 步骤 | 预期 |
|---|---|---|
| 0 | 解压后先看包根：`msvcp140.dll` `vcruntime140.dll` `vcruntime140_1.dll` 与 `shensuanzi.exe` **同级** | 三个都在；`运行库说明.txt` 的版本号与打包输出一致 |
| 1 | 解压 zip 到 `D:\神算子\` | 目录里有 `shensuanzi.exe` 与 `data\` |
| 2 | 双击 `shensuanzi.exe` | 出现蓝色 SmartScreen 提示（**未签名，预期行为**） |
| 3 | 「更多信息」→「仍要运行」 | 数据目录对话框**出现在最前面**（⚠️ 见下） |
| 4 | 对话框顶部 | 有「欢迎使用神算子 / 这是第一次启动 …… 不会上传」 |
| 5 | 选 `D:\神算子数据\` → 「开始使用」 | 进入主界面；`D:\神算子数据\` 里出现数据库与标记文件 |
| 6 | 文件属性 | **文件版本 `0.1.0.1`**、**产品版本 `0.1.0`**、产品名 `Shensuanzi`、版权 `Shensuanzi contributors` |
| 7 | 任务栏 / Alt+Tab 图标 | **是神算子自己的图标**，不是 Flutter 默认蓝标 |
| 8 | 建商品 → 采购 → 销售 → 看库存 | 数字正确（采购 10 件、卖 2 件 → 剩 8 件） |
| 9 | 单据页 → 导出 | 弹出「已导出 N 条到 …」；CSV 用 Excel 打开中文正常 |
| 10 | 设置页 → 立即备份 | 提示带完整路径；`D:\神算子备份\` 里出现一个 `.db` |
| 11 | 关掉软件，重新打开 | **不再弹数据目录对话框**，直接进主界面，数据还在 |
| 12 | 看 `%APPDATA%\神算子\日志\神算子-日志.txt` | 有启动行（版本 / schema / 系统） |
| 13 | 文件菜单「删除」流程 | 按 README「怎么删除」能干净删掉（程序 + 数据） |
| 14 | 双击 `用户手册.html` | 浏览器打开：目录可点、15 章齐全、底部版本号与软件一致 |
| 15 | **从老版本数据升级**（先拿**上一个版本**的 zip 走完 1–5 步生成一份旧数据，再用当前版本覆盖 `exe` + `data\` 后打开） | 能正常打开、数据都在；数据目录里**多出 `shensuanzi.db.before-v{N}`**（升级前自动备份，N = 旧库版本）；`%APPDATA%\神算子\日志` 里有一条「版本号不一致…刷新标记文件」；再次打开**不再**出现该日志 |

> ⚠️ **第 3 步是唯一有风险的项**：SmartScreen 关掉后主窗口是否在前台、
> 对话框是否被挡住，**只有真机能回答**。如果被挡住，下一步是引入窗口置前能力
> （`window_manager`，会成为本项目第一个「为了体验」而加的依赖）。
> 这条已记录在 `docs/reply_review.md` §AG 遗漏 2。

> ⚠️ **第 15 步那条日志的判据是「标记文件的版本 ≠ 库的版本」，不是「库旧」**
> （2026-11-08 真机实测踩到，`app.dart` 的 `_openDatabase`）。
> 用**老版本 zip** 走 1–5 步生成旧数据 ⇒ 老软件写的 `.shensuanzi-data` 本来就是 v7 ⇒ 日志会出现。
> 但若图省事**只把旧 `.db` 覆盖进新软件已生成的数据目录**，标记已被新软件写成 v8 ⇒
> 迁移照跑、`before-v{N}` 照生成，**日志却一条不写**（这不是 bug，是夹具没还原真实场景）。
> `build/dist/第15步夹具/` 因此**同时提供 `.shensuanzi-data`（v7）**，两个文件都要覆盖。

#### 8.4.1 前置条件：Visual C++ 运行库（**LTSC / 裸 Windows 会踩**，2026-11-06 实测）

**结论**：当前 zip **不是完全自包含** —— 它依赖系统的 **VC++ 2015-2022 运行库**。
**裸 Windows 上**双击 `shensuanzi.exe` 会
**「找不到 vcruntime140.dll / 无法启动此程序」，或者干脆没反应**。

> ⚠️ **措辞更正（2026-11-17）**：这一节原来写「**LTSC 不带任何运行库**」，说得太满。
> 准确说法是「**裸 Windows 不自带**；装过 VS / 运行库 / 某些驱动的机器会有」——
> 用户那台 LTSC 虚拟机 `System32` 里三个 dll **全都在**（见下面的补测），
> 所以**「某台机器是 LTSC」不能推出「它没有运行库」**。

**证据**（解析 `build/windows/x64/runner/Release/` 里每个二进制的导入表，不是猜的）：

| 文件 | 依赖的 VC++ 运行库 |
|---|---|
| `shensuanzi.exe` | `MSVCP140.dll` `VCRUNTIME140.dll` `VCRUNTIME140_1.dll` |
| `file_selector_windows_plugin.dll` | 同上三个 |
| `share_plus_plugin.dll` | 同上三个 |
| `url_launcher_windows_plugin.dll` | 同上三个 |
| `dartjni.dll` / `sqlite3.dll` / `sqlite3_flutter_libs_plugin.dll` | `VCRUNTIME140.dll` |
| `flutter_windows.dll` | **不依赖**（Flutter 引擎自带） |

**为什么开发机测不出来**：开发机装了 Visual Studio，`C:\Windows\System32\` 里
已经有这三个 dll（实测 `14.51.36247.0`）。**「解压即用」这句话在有运行库的机器上成立，
在 LTSC 上不成立** —— 与 §「Windows 构建前提」里 SQLite 下载失败那个坑同一类：
**问题在 Dart 之外，`analyze` / `test` 全绿照样起不来。**

**两条修法（未裁定，见 `docs/proposals/待裁事项-2026-11-04.md`）**：

| 方案 | 做法 | 代价 |
|---|---|---|
| **甲：装运行库**（推荐先用它验 VM） | 目标机装一次 [`VC_redist.x64.exe`](https://aka.ms/vs/17/release/vc_redist.x64.exe)（微软官方，约 25 MB，需管理员） | 用户多一步；`使用说明.txt` 要写清楚 |
| **乙：随包带 dll**（app-local） | 把 `vcruntime140.dll` `vcruntime140_1.dll` `msvcp140.dll` 放进 zip 根目录，与 exe 同目录 | 多约 0.8 MB；**要确认再分发许可**（微软允许 app-local 部署，但随包分发要按许可条款核对）；且**必须带对版本**，带旧了比不带更糟 |

**判据（怎么确认某台机器缺不缺，10 秒）**：三条都查，别只查一个 ——

```text
dir %SystemRoot%\System32\msvcp140.dll
dir %SystemRoot%\System32\vcruntime140.dll
dir %SystemRoot%\System32\vcruntime140_1.dll
```

三个都在 ⇒ 能跑；**缺任意一个 ⇒ 起不来**（都是 load-time 导入，不是 delay load）。

**2026-11-17 补测（用户提供的 LTSC 虚拟机）**：用户报「LTSC 里所有测试都没额外装
VC++，软件照样能启动」⇒ 按上面三条一查，**三个 dll 全在**。⇒ 与「开发机测不出」
同源：那台 VM 装过 VS Build Tools（本项目工具链要求），运行库随之进了系统目录，
**它天然测不出这个缺陷**。「LTSC 上能跑」因此**证明不了**「裸机能跑」。

**据此的裁定**：`甲`（先在目标机验一遍）**事实上不可行** —— 手上没有裸机，
能测的机器都带运行库。⇒ 走 **app-local 随包带 dll**。

> 📌 **命名统一**：这件事在不同文档里叫过「乙」（最早那份 甲=装运行库 / 乙=随包）
> 和「甲」（2026-11-17 评估「启动前检测脚本」时的 甲=随包 / 乙=检测脚本 / 丙=全自动）。
> **本文件从此只叫「随包」**，不再用甲乙字母，避免两套编号打架。

**✅ 已落地（2026-11-17，用户「同意在安装文件里放那 3 个 dll，打包脚本可以一起改」）**：

- `packaging/make_release.py` 打包时自动从 **`VC/Redist`**（不是 `System32`）取三个 dll，
  放进 zip **根目录**（与 exe 同级 —— app-local 只认 exe 所在目录）；
- 找不到、或缺任一文件、或拿到 **x86** ⇒ **直接中止，不出包**（`PE` 头 machine 校验）；
- 随包生成 `运行库说明.txt`（版本号/来源写实，模板在 `packaging/`）；
- 收尾提示从「用户需先装运行库」改成「已随包带 X 版，裸机不需要另装」。
- 落地记录与验证证据见台账 §九十八。

**✅ 验收结果（2026-11-17，用户在那台 LTSC 虚拟机上实跑）**：解压即双击，**启动成功**，
界面正常（v0.7.9 / 数据文件版本 8 / 概览页数字都对得上）。

> ⚠️ 但这条**还不能算「随包生效」的证明**：那台 VM 的 `System32` 里三个 dll 本来就在
> （用户 2026-11-17 实测过）。Windows 加载器先搜 exe 目录，所以理论上用的是随包那份，
> 可「能起来」这个结果分不清是谁起的作用。**决定性检查**（只读，30 秒）：
> 在 VM 里列出 `shensuanzi` 进程已加载模块的 `FileName`，看 `msvcp140` 等三项
> 是落在**解压目录**还是 `C://Windows//System32`。命令与判读见台账 §九十九。
>
> 这次运行也**证明了一件真风险不存在**：加了 app-local 的三个 dll 没有引起版本冲突
> （CRT 初始化失败会直接闪退）。

**首启 14 秒（2026-11-17 报）→ 目前定位到「进程启动到 `main()`」这一段**

| 证据 | 数字 |
|---|---|
| 冷启 | **14 s**（用户掐表） |
| 二次启动 | **1.2 s** |
| 同一台 VM 带埋点三次（498 MB 库） | 首帧 `T4` **21 / 39 / 49 ms**；开库里最贵的一步 `T2p_sqlite_open` **42 / 83 / 85 ms** |
| ⇒ 进程内合计 | **43–87 ms** |

⇒ **那 14 秒不在 Dart 的时间轴上** —— 它发生在 `CreateProcess` → `main()` 之间
（加载 34 MB 的 exe / DLL、杀软首扫、引擎初始化）。已补 `preMain` 埋点专门量这一段。

⚠️ 两处旧说法已更正，别照抄：
- ~~「冷启时间几乎全花在开库上（`T2_db_open=9822 ms`）」~~ —— 那个 9822 ms 是**机房机器**
  （六层过滤栈 / 还原保护）的数，不是这台 VM；同机对照见
  `docs/20261111-虚拟机0.7.8验证-判读.md` §一（差 100–170 倍）。
- ~~「启动链路上没有一处能吃掉 14 秒」~~ —— 那是拿**热态** bench（`count_roots` 66 ms 等）
  推**冷启**，口径错了。

**现在每次启动都写一行**（正式包也生效）：
`启动完成 到数据就绪 preMain=…ms elapsed=…ms db=…MB` —— `preMain` 就是上面那段
（`CreateProcess` → `main`），`elapsed` 是 `main` → 数据就绪。两个数一加 ≈ 用户感受。
详见台账 §一百零三 与 `docs/20261117-首启14秒-preMain判读.md`。

**另外评估过的替代方案**：「启动前检测脚本 + 缺了就自动去官网下载」。
结论是**不当作主路径**：微软**没有**单文件 dll 直链（只有约 25 MB 的 `vc_redist.x64.exe`，
且 `/install` 要管理员）；未签名程序下载并执行 exe 属 dropper 特征（杀软高危）；
门店断网即死。三份 dll 实测合计只有 **0.83 MiB**，随包反而最轻。
完整评估见 `docs/proposals/待裁事项-2026-11-04.md`（N-l 附）与台账 §九十七。

> ⚠️ 别用「拷开发机的 `System32` 版本」当乙方案的来源去随手试 —— 那台机器的版本号
> 与目标机的其它组件未必匹配。真要随包，来源应是 **VC++ 可再分发组件包**解出来的
> `x64\Release` 版本，并在干净机器上验过。

### 8.5 每次发布前的一次性检查

```bat
cd /d D:\shensuanzi\shensuanzi
flutter analyze
flutter test
dart run tool\import_guard.dart
cd packages\shensuanzi_app && dart test && cd ..\..
```

四项全绿再打包（`make_release.py` 还会额外拦一次「产物比源码旧」）。
`flutter analyze` 必须是 **0 issues**（`Agents.md` 的门禁）。

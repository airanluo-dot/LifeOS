# LifeOS

LifeOS — a native macOS personal digital life and AI agent platform.

**Apple Silicon · macOS 27 · 原生 SwiftUI / AppKit · 本地优先**

[0.2.0 视图验收](Reports/SpatialAcceptance.md) · [开发包校验信息](Reports/spatial-build.json) · [数据与备份安全边界](Docs/Security.md)

## 从文件夹或时间找到同一份资料

用 **⌥⌘1** 打开二维世界树。文件夹向上生长，每个直接成员形成一条分支。可以导入访达目录、拖动整理、聚焦或收起任一分支。用 **⌥⌘2** 打开超级时间线。竖轴上的点记录时刻，附近的资料在两边分叉。捏合或拖动滑块连续拉伸时间轴，点方向箭头切换时间顺序，按 **⌘0** 回到适合窗口的范围。

![世界树中聚焦学习分支，展示课程录音与 PDF](Reports/Screens/19a-world-tree-focused.png)

![超级时间线在较宽窗口中展现同刻分支与后续事件](Reports/Screens/21-super-timeline-compressed.png)

[四页中文上手指南](Docs/LifeOS-0.2-Guide-zh.pdf) · [界面与快捷键](Docs/MacUI.md) · [文件夹与导入](Docs/Folders.md) · [设计研究](Docs/SpatialDesign.md) · [时间线几何](Docs/ChronologyEngine.md) · [开发版实测](Reports/SpatialAcceptance.md)

## 核对一条旧决定

在录音里选一句话，从 PDF 选一块区域，再加上当时的决定。可以把它们交给一次明确授权的本地复核，点报告里的引用回到原处。后来修改转录或调整计划，旧报告仍然指向当时的版本。

[中文使用指南](Docs/MacUI.md) · [合成样本](Examples/README.md) · [资料迁移与恢复](Docs/Archive.md) · [证据链验收](Reports/Acceptance.md) · [长期任务书](Docs/LifeOS-Codex.md)

![从复核报告的第一条引用回到第 75–80 秒，第二个重复句子高亮](Reports/Screens/07-back-to-source.png)

## 拖动安装

适用于 **Apple Silicon Mac 和 macOS 27**。打开下载的 `LifeOS-0.2.0-arm64.dmg`，将左侧的 **LifeOS** 拖到右侧的 **Applications（应用程序）** 文件夹。复制结束后，推出 LifeOS 磁盘，再从“应用程序”打开 LifeOS。安装过程不要求运行脚本。

[构建记录](https://github.com/airanluo-dot/LifeOS/actions/workflows/verify.yml)中通过检查的版本提供 `LifeOS-macOS-arm64-DMG`。从 GitHub Actions 下载后，先展开外层 ZIP，里面是 DMG 和 SHA-256 校验文件。当前使用本地开发签名，未经 Developer ID 公证，macOS 可能阻止打开下载的副本。

## 从源码构建

需要 Apple Silicon、macOS 27、Xcode 27（含 macOS 27 SDK）和可用的命令行工具。打开 `LifeOS.xcodeproj`，选共享方案 **LifeOS → My Mac**。也可以在仓库根目录运行以下命令。

```sh
./script/build_and_run.sh --verify
CONFIGURATION=Release ./script/build_and_run.sh --verify
```

在工程根目录运行 `./script/package_dmg.sh` 可生成自己的安装盘，输出至 `dist/`。打包还需要 Python 3.11 或更高版本。依赖在临时虚拟环境中按散列安装。脚本挂载只读映像，检查图标、快捷方式与应用签名，然后模拟复制到临时目录并在推出后逐文件核对。重复运行会替换同名构建产物。

脚本使用项目内 DerivedData，先构建、核对签名，再启动应用。仅构建用 `--build`。本地开发签名未经过 Developer ID 公证。首次使用请先体验隔离示例。当前为开发版，重要资料应另存原件和独立备份。

## 走一遍证据链

1. 点“体验独立示例”，打开“周三的复习决定”。在关联列表打开“先试两周”，确认高亮的是 **1:15–1:20**。按 ⌘D 保存书签。
2. 按 ⇧⌘K 收集这句话。按 ⌘[ 返回，从另一条关联打开学习计划第 2 页的“周三晚复习”区域，再收集一次。返回后收集主张本身。
3. 点“复核依据”，先预览。只勾选读取已展示文字及保存一份本地草稿。逐字核对无需模型。设备模型需要本机 Apple Intelligence 可用。外发始终关闭。
4. 打开报告的 `[1]`。播放器应返回第二处原话。修改转录时，请通过“编辑转录”保存新版本。检查器可查看旧依据、变化及需要人工核对的结论。
5. 从文件菜单导出资料包，再恢复到新库。完整操作与边界见[指南](Docs/MacUI.md)。

| 实际 macOS 27 运行截图 | 原生窗口 |
| --- | --- |
| [从主张打开原话](Reports/Screens/02-claim-and-sources.png) | [PDF 第 2 页区域](Reports/Screens/04-pdf-region.png) |
| [确认授权范围](Reports/Screens/05-review-scope.png) | [带引用的复核草稿](Reports/Screens/06-cited-report.png) |

## 复现与维护

SwiftPM 负责数据、工具、工作区服务及测试。应用 UI 只在 Mac 上构建。Linux 可验证同一套核心代码，需 Swift 6、SQLite 开发头文件与 FTS5 trigram、OpenSSL 开发库。独立资料包工具需 Python 3.10+，使用标准库。

```sh
./script/validate.sh
work="$(mktemp -d)"
swift run lifeos sample "$work/Study"
python3 -B Tools/verify.py Examples/Study.lifeos
```

`sample` 必须指向尚不存在的新目录。输出原库、恢复库、两个可移植资料包及引用 JSON。常规测试不加载生成模型。真实模型复测见[本地 Agent 手册](Docs/Agent.md)。原生 UI 测试请在独立测试账户执行，以免把个人内容写进截图。

## 设计与接口

| 主题 | 入口 |
| --- | --- |
| 产品、主存储和路线 | [任务书](Docs/LifeOS-Codex.md) · [架构决策](Docs/Architecture.md) · [存储](Docs/Storage.md) · [Apple 文档研究](Docs/Apple.md) |
| 身份、历史、精确定位 | [引用协议](Docs/References.md) · [核心模块](Sources/LifeCore) |
| 权限与人工复核 | [安全模型](Docs/Security.md) · [Agent](Docs/Agent.md) · [MCP 工具协议](Docs/Tools.md) |
| 开放数据 | [格式矩阵](Docs/Formats.md) · [档案说明](Docs/Archive.md) · [独立验证器](Docs/Verifier.md) |
| 扩展 | [声明式 SDK](Docs/Extensions.md) · [阅读摘录](Examples/Extensions/Reading) · [维修记录交接](Reports/Handoff.md) |
| 质量 | [验收结果与未测项](Reports/Acceptance.md) · [规模实测](Reports/Performance.md) · [贡献约束](AGENTS.md) |

尚无云端模型、真实外发、系统常驻执行器、Spotlight 接入或第三方可执行插件。只读 MCP 命令行演练仅允许内置合成库。文件支持程度以格式矩阵为准。

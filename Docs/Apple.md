# LifeOS 的 Mac 交互与平台依据

调研日期为 2026-12-26。对象为 Apple Silicon 上的 macOS 27。这里记录开发前核对的 Apple 公开资料，以及据此提出的设计与验收条件。HIG 是持续更新的在线指南，具体到 27 的变化同时查阅 WWDC26 和发行说明。下列“设计”“验收”均为 LifeOS 的取舍和测试目标，不代表 Apple 要求，也不表示功能已交付。

**六款参考应用均依据官方资料研究。** 开发前的工作区为 Debian 13、Linux x86_64，当时没有 Mac 或 Apple SDK。后续通过 GitHub 的 xcode-27 Apple Silicon 运行器构建并操作 LifeOS，记录见[目标系统验收](../Reports/Acceptance.md)。这些截图只证明 LifeOS 自身的对应交互。

## 平台基线

- [Xcode 27 发行说明](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes)列出 Swift 6.4、macOS 27 SDK、Apple Silicon 主机和 macOS Tahoe 26.6 或以上的安装要求。部署目标从 27.0 起，标准架构默认不再包含 x86_64。结合 [macOS 27 Golden Gate 发行说明](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes)与 [Xcode 兼容矩阵](https://developer.apple.com/xcode/system-requirements/)确认具体工具链。LifeOS 的产品部署下限为 27.0，验收机也须运行 macOS 27。仅能运行 Xcode 的主机不一定能运行产品。
- [macOS 设计指南](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)强调可调整窗口、全屏、多种输入方式、键盘快捷键与个性化。[WWDC26 Platforms State of the Union，22:43 起](https://developer.apple.com/videos/play/wwdc2026/102/?time=1363)说明 macOS 27 的 Liquid Glass 可读性、显示边框、侧边栏边缘、列表图标和滚动工具栏变化。系统控件会随设置适配，设计时不要把某一档玻璃效果固定进底图。
- [材质](https://developer.apple.com/design/human-interface-guidelines/materials)、[侧边栏](https://developer.apple.com/design/human-interface-guidelines/sidebars)和[工具栏](https://developer.apple.com/design/human-interface-guidelines/toolbars)分别规定了控制层级、浅层导航、常用操作与搜索的位置。LifeOS 让系统绘制窗口、栏和菜单。阅读正文、时间轴、图形及表格采用标准内容背景与语义色。选中、冲突和复核状态同时使用文字或形状，避免只靠色相区分。
- 设计以每个窗口独立的导航状态为中心。用 [NavigationSplitView](https://developer.apple.com/documentation/swiftui/navigationsplitview) 放置可折叠的来源列表、结果列表和阅读器，按需用 [inspector](https://developer.apple.com/documentation/swiftui/view/inspector%28ispresented%3Acontent%3A%29) 展示来源、双向关系、版本与核验。前进后退在前端，常用操作在中部，搜索及检查器开关靠近尾端。缩窄时让次要操作进入系统溢出菜单，保留键盘入口。跨视图收集栏只在有显式选择时出现，能查看顺序、移除或恢复，不遮挡最后一行。

## 六条操作基准

| Apple 文档中的行为 | LifeOS 设计推断 | 可重复验收 |
| --- | --- | --- |
| 访达支持 [⌘ 单项增减、⇧ 连续选择](https://support.apple.com/guide/mac-help/select-items-mchlp1378/mac)、[拖放](https://support.apple.com/guide/mac-help/drag-and-drop-items-mh35852/mac)和[空格键快速查看](https://support.apple.com/guide/mac-help/mh14119/mac)。 | 保持列表原生多选与焦点。拖入前说明将复制原件，预览与正式导入分开。快速查看仅用于有整件访问权且可安全预览的材料。 | 导入同名异内容两项，再次拖入其中一项并取消，已有行和磁盘原件保持不变。多选后按空格并关闭预览，焦点回到列表。正文编辑时空格正常输入。 |
| 备忘录区分[跨笔记及篇内搜索](https://support.apple.com/guide/notes/not18ab658ed/mac)。[快捷键](https://support.apple.com/guide/notes/keyboard-shortcuts-and-gestures-apd46c25187e/mac)包括 ⌥⌘F 搜索全部、⌘Return 回列表、⌥⌘[ 和 ⌥⌘] 在链接间移动。 | 用焦点路由全局查询与文内查找。历史项保留查询词、过滤条件、结果身份和滚动位置。遵守 LifeOS 的可见范围，禁止标题或计数跨越权限。 | 搜索“先试两周”，打开第二个命中，再沿关系跳转。后退两次恢复原词、行和偏移。另开窗口继续浏览，第一窗口不变。输入法候选确认不触发导航。 |
| 无边记支持[把多项分组或解组](https://support.apple.com/guide/freeform/arrange-items-frfm6cb2dcdd/mac)，也有[键盘移动焦点、排列和缩放操作](https://support.apple.com/guide/freeform/keyboard-shortcuts-and-gestures-frfm46c25187e/mac)。 | 画布位置独立于对象身份。框选、分组和移动仅改变这一张画布的布局。跨视图收集是另一个显式操作，普通换焦点不改变它。 | 同一片段在两张画布各放一次。第一张中框选、分组、移动、撤销，第二张布局不变。将片段收集后切到搜索，顺序与固定版本不变。用可访问列表重做选择。 |
| 预览允许通过[缩略图或指定页码定位、切换显示和缩放](https://support.apple.com/guide/preview/prvw11470/mac)。 | 引用打开时直接显示指定历史版本的指定页与矩形。改变阅读位置和缩放不修改原件。页码使用面向用户的编号，缺页不回退到第一页。 | 在第二页框选“周三晚复习”，改变窗口、页缩放和显示方式，从报告重新打开。核对页、矩形和引文，再测试旋转页及非零裁切偏移。 |
| 照片支持[按年、月查看摘要或切换到全部](https://support.apple.com/guide/photos/browse-your-photo-library-pht53854a251/mac)并[按日期深入浏览](https://support.apple.com/guide/photos/pht56eafa987/mac)。 | 缩放改变时间粒度，保留关注事件。明确“发生时间”和“记录时间”，未确定日期单列。汇总提示筛选、抽样和未覆盖范围。 | 设置跨时区午夜的一节课，隔月导入。切换时间依据，分组随之改变，事件身份和已收集的片段不变。日期只有月份时不擅自补成月初零点。 |
| 快捷指令用[操作连线](https://support.apple.com/guide/shortcuts-mac/apda850ab0e1/mac)表达上一步输出与下一步输入的关系，可检查接受及提供的类型。 | 让任务逐项展示真实输入、工具、输出和缺口。把浏览、冻结选择和授权分开。未连接、等待审批、处理中、失败与已完成有不同表述。 | 只授权第二句、PDF 区域与主张，拒绝外发。显示真实模型位置和预算，查看工具记录并从每条结论回到依据。改变输入、目标或撤权后，原批准不能继续使用。 |

## 精确回到证据

- **PDF**。根据 [PDFView 的坐标转换](https://developer.apple.com/documentation/pdfkit/pdfview/convert%28_%3Ato%3A%29-8cp0c) 和 [PDFPage 的页面边界](https://developer.apple.com/documentation/pdfkit/pdfpage/bounds%28for%3A%29)，先把视图内的框转换成页空间，处理裁切框偏移与页面旋转，再按契约归一化。PDF 页空间原点位于左下，若存储约定为左上，转换时还要扣除矩形的高度。禁止用窗口像素或 SwiftUI 布局位置做锚点。[go(to:on:)](https://developer.apple.com/documentation/pdfkit/pdfview/go%28to%3Aon%3A%29) 在目标已可见时可能不滚动，高亮须单独绘制且不写回原件。拒绝空矩形、跨页误选和越界。无法确认时保留旧位置并提示核对。
- **音视频**。依据 [AVPlayer 精确跳转](https://developer.apple.com/documentation/avfoundation/controlling-the-transport-behavior-of-a-player) 与 [AVPlayerItem.forwardPlaybackEndTime](https://developer.apple.com/documentation/avfoundation/avplayeritem/forwardplaybackendtime)，先校验版本、时间范围和轨道，设置停止时间，再以零容差 seek 到起点。确认跳转完成且仍是当前片段后再播放。重点测试 18–24 秒、75–80 秒连续切换、未加载完成时切换对象、片段结尾和离线。播放位置控制不构成权限隔离，只允许一句话时禁止向 Agent 交出整段音频或其路径。
- **本地模型**。依 [Foundation Models 的生成指南](https://developer.apple.com/documentation/foundationmodels/generating-content-and-performing-tasks-with-foundation-models) 和[可用性检查](https://developer.apple.com/documentation/foundationmodels/detecting-available-apple-foundation-models)，先检查设备、开关与模型就绪状态。按[生成式 AI 的透明度指导](https://developer.apple.com/design/human-interface-guidelines/generative-ai)标出生成内容和数据处理位置。不可用时说明原因并保留手工路径，禁止自动改用远程服务。模型名称、可用变体、输入版本、工具所见范围和实际回执均须在真机复测，测试替身独立记账。

## 权限、扩展与分发

1. **文件**。启用 [App Sandbox](https://developer.apple.com/documentation/xcode/configuring-the-macos-app-sandbox)，以容器和用户在系统打开或存储面板中选择的文件为范围。需要写出时申请用户所选文件的读写权限。按[沙盒文件访问](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox)处理安全范围 URL，显式开启成功后成对关闭，外部库的使用期覆盖所有读写和关闭数据库。跨启动重开时采用有安全范围的系统书签，检测 stale 并刷新，访问被拒时请用户重选。此类本机权限资料与 LifeOS 证据书签分离，不随资料包迁移。沙盒不能代替库内主体、片段和用途鉴权。
2. **链接**。Apple [自定义 URL 方案说明](https://developer.apple.com/documentation/xcode/defining-a-custom-url-scheme-for-your-app)指出其他应用也可能注册相同方案。把链接视为外部输入，严格验证字段、库与版本，解析后仍鉴权。禁止在链接中放路径、正文或凭据，禁止链接直接授权、运行或删除。
3. **扩展**。首选只含数据和能力声明的模块，宿主负责验证、原生呈现、限额与授权。未来有第三方可执行代码需求时，评估 [ExtensionFoundation 的独立进程](https://developer.apple.com/documentation/extensionfoundation/building-an-app-extension-to-support-a-host-app)和 [ExtensionKit 的启停及原生界面](https://developer.apple.com/documentation/extensionkit)。单独验证签名、进程退出、撤权和数据最小化。声明解析失败测试不能代替独立进程崩溃隔离验证。
4. **发布**。Mac App Store 路径要逐条复查 [App Review Guidelines 2.4.5、2.5.2 和 4.7](https://developer.apple.com/app-store/review/guidelines/)，尤其是沙盒、额外下载代码、插件和资源改变功能的限制。站外发布采用 Developer ID、Hardened Runtime、可信时间戳与[公证流程](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)，核对票据，在干净机器上验证 Gatekeeper。开发签名、编译成功、通过公证与 App Store 审核是不同结果。

## 0.3 控制中心的操作设计

- 沿用现有窗口、资料库切换、侧边栏和检查器。用 **⌥⌘3** 打开控制中心。空间不足时使用原生选择菜单切换对象。主操作采用系统按钮和 Liquid Glass 样式，正文、工具内容与证据保持系统阅读背景。窗口状态按窗口隔离，同一份物理资料库的审批和执行由同一宿主协调。
- “智能体”菜单向当前窗口分发命令。**⇧⌥⌘A** 新建智能体，**⇧⌥⌘W** 新建工作流，**⌥⌘.** 暂停当前资料库的活动任务。按钮是否可用由选中项目与真实运行状态决定。
- 工作流的连线与步骤有文本名称，画布和键盘可访问的列表共用草稿及撤销记录。边的起点、终点、分支和数据映射均可在检查器更改。提交前给出与具体节点关联的错误。选择旧证据时沿用原阅读器的固定引用。
- 远程审批、取消和保存均由用户明确操作。核查回执时可以选取并复制操作 ID 与摘要。模型输出未通过检查前仅作进度预览。每次授权窗口分别展示目的地、范围和将发出的载荷。文件选择与导出沿用系统面板。

复测时用简体中文和英文各走一次选择输入、退回审批、切换工作流分支、展开回执和回到原文。另按[原生验收步骤](MacUI.md)记录窗口宽度、键盘操作、增强对比度、减少动态效果与 VoiceOver 的实际结果。自动化中的辅助功能查询不能证明朗读顺序和全部硬件手势已验收。

## macOS 27 上的复测单

在隔离的合成库上使用 Debug 与 Release 各执行一次。先保留如下环境记录，另记显示器分辨率、缩放、系统语言、应用构建号和提交号。

```sh
sw_vers
uname -m
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
xcrun swift --version
git rev-parse HEAD
```

| 维度 | 操作和判定 |
| --- | --- |
| 每个页面 | 检查空库、真实数据、无结果、加载、取消、离线、失权、部分失败和重试。区分“没有权限查看”与内部诊断，不暴露其他主体看不到的标题、数量或缩略图。 |
| 窗口与输入 | 最小宽度、全屏、分屏、双窗口、不同显示缩放。简体中文和英文均使用长标题、组合字符、中文输入法。依次用键盘、触控板、鼠标拖放、工具栏、菜单和上下文菜单操作。检查撤销目标、焦点和命令可用状态随活动窗口变化。 |
| 视觉 | 浅色、深色、不同玻璃设置、提高对比度、显示边框、减少透明度、减少动态效果。系统强调色切换后检查文字、禁用态、焦点环、证据高亮及浮动栏下最后一行。减少动态效果时定位不依赖长距离动画。 |
| 可访问性 | 依据 [HIG 无障碍](https://developer.apple.com/design/human-interface-guidelines/accessibility) 和 [VoiceOver 评估准则](https://developer.apple.com/help/app-store-connect/manage-app-accessibility/voiceover-evaluation-criteria)，仅用键盘和 VoiceOver 完成从选中片段到报告再返回原件。朗读页码、播放区间、方向、修订、选择序号和审批范围。关系图和画布提供等价列表与路径。用 [Accessibility Inspector](https://developer.apple.com/documentation/accessibility/performing-accessibility-audits-for-your-app) 逐屏检查裁切、标签和对比度，再人工检查顺序和可操作性。 |
| 证据与记录 | 对每个用例记录构建、入口、输入、期望、实测、通过与否、缺口及合成资料截图。包括新库、第二处同句、第二页、选择交接、拒绝外发、复核、历史对照和离线恢复。记录问题后补回归步骤，未执行的格子保留“未测”。 |

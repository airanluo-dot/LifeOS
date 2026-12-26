# LifeOS 0.2.0 · 世界树与超级时间线验收

2026-12-26 UTC · [任务书](../Docs/LifeOS-Codex.md) · [四页图解](../Docs/LifeOS-0.2-Guide-zh.pdf) · [设计研究](../Docs/SpatialDesign.md) · [中文操作指南](../Docs/MacUI.md) · [构建元数据](spatial-build.json)

## 本次交付

- 世界树是二维目录。每个文件或文件夹有独立身份，目录分支来自真实成员。可以成批导入访达目录，保留空文件夹，用确认后的移动调整归属，也可以聚焦、折叠、查找与收集。在分支内新建笔记会和加入该目录一并提交。
- 超级时间线将发生或记录时刻投影到一条垂直轴。可翻转顺序，连续改变时间比例。空间不足时往两边分叉，装不下的项目折起，可平移、按方向查看或按标题直达。两侧在同一毫秒内也能继续向外分支。发生时间视图允许在轴上指定一处时间新建事件，保存前显示明确的本地毫秒时刻。
- 两个视图共享当前版本的固定引用与跨视图选择集。收集后可进入原生阅读器继续核对原件或片段。早先锁定的历史引文不会因为移动、重排或变更显示方式而更新。文件夹不会向 Agent 授予其成员。
- 缩放根据数据重新计算几何与文字，不放大缓存的像素图。树在远景使用代表圆点。时间线使用毫秒整数和亚毫秒余量保存视口。屏幕、内存、日期精度和浮点坐标有物理上限。放大不生成原件中不存在的精度，折叠不删除内容。

## macOS 原生验证

[通过的公开标准运行器工作流](https://github.com/airanluo-dot/LifeOS/actions/runs/51918724225) · [原生作业](https://github.com/airanluo-dot/LifeOS/actions/runs/51918724225/job/160520679948) · [对应源码](https://github.com/airanluo-dot/LifeOS/tree/48d3047f5af6dbe409f347c227b33ad39efb4326) · [截图清单](spatial-windows.json)

构建使用提交 `48d3047`，Apple Silicon，macOS 27.0.1（26A434）、Xcode 27.1、macOS SDK 27.0。Debug 和 Release 都通过构建、arm64 架构、部署目标、签名、沙盒、启动和窗口检查。以下是通过的 Debug 原生窗口测试，计时单位为秒。

| XCUITest | 耗时 | 覆盖内容 |
| --- | ---: | --- |
| testSpatialViews | 117.029 | 世界树、焦点、折叠、双击真实录音节点、后退倍率、跨模式收集、时间方向、连续滑块、列表和新建文件夹、拖动并确认移动文件和分支内新建笔记 |
| testCompactSpatialViews | 69.503 | 深色小窗口、菜单快捷键、全部展开、左右折叠计数、两种视图的极高倍率和复位、在轴上新建事件 |
| testEvidenceReview | 113.319 | 原始录音第二句、PDF 区域、引用与复核 |
| testWindowNavigation | 72.812 | 搜索、时间分组、多窗口和检查器 |

- 浅色画布为 832 × 526 点和 832 × 481 点。深色小窗口中两张画布分别为 640 × 526 点和 640 × 526 点。
- 连续滑块的两次相邻输入测得 171.5% 和 197.8%。使用极端位置后，世界树读数 2.25e+09×，超级时间线读数 1.3e+16×，随后都通过 ⌘0 恢复到 100%。这些数字表示相对适合窗口的比例，不代表存储精度，也不代表理论上界。
- Swift 测试共 189 项通过，另有两个可选模型入口跳过。Apple 设备模型在该机器上不可用，Mac 运行器也没有 Qwen 权重，未自动改用云端。另行运行的 4 项 Release 原生绘制测试通过。
- 100,000 条合成文件的 Release 离屏 Quartz 绘制在 940x590 像素下，预热一次后测 20 次，P50 为 16.030708 毫秒，P95 为 22.288834 毫秒。几何筛选的数字另列，不能直接换算成用户看到的帧率。
- [开发包](https://github.com/airanluo-dot/LifeOS/actions/runs/51918724225/artifacts/17901012073)由公开仓库的工作流保存 7 天。GitHub 下载的外层归档中，`LifeOS-development.zip` 内含沙盒开发签名的 LifeOS.app。交付包和该内层文件的 SHA-256 一致。可用 `python3 -B Tools/check_bundle.py ZIP文件路径` 核对部署目标、Mach-O 头、签名区、资源、夹具与压缩包完整性。真正的签名验证由 Mac 运行器完成。

## 看实际窗口

以下截图来自在隔离合成库中运行的原生窗口测试。文件名按操作命名。每次运行使用新 UUID，示例的记录时间也会变化。资料标题和界面均由 LifeOS 自行生成与绘制。

### 二维文件夹

![世界树的完整层级](Screens/17-world-tree.png)

![聚焦学习分支，直接打开课堂录音和 PDF](Screens/19a-world-tree-focused.png)

[收起分支](Screens/18-world-tree-folded.png) · [局部放大](Screens/19-world-tree-branch-detail.png) · [加入音频](Screens/20-world-tree-collected.png) · [新建并查找文件夹](Screens/26-world-tree-new-folder.png) · [深色全展开](Screens/27-world-tree-expanded-dark.png)

[拖动并确认后聚焦新目录](Screens/30-world-tree-after-move.png) · [直接在该分支内新建笔记](Screens/33-world-tree-new-note.png)

### 连续时间轴

![窗口容纳全部日期时的横向延伸](Screens/21-super-timeline-compressed.png)

![在时间轴上放大，原来挤在一起的日期分开](Screens/22-super-timeline-stretched.png)

[最新在前](Screens/23-super-timeline-reversed.png) · [原生列表](Screens/24-super-timeline-accessible-list.png) · [从另一视图加入 PDF](Screens/25-super-timeline-collected.png)

![小窗口两侧的折叠数量和原时刻标记](Screens/28-super-timeline-folded-dark.png)

![展开左侧后看到此前折起的事件](Screens/29-super-timeline-revealed-dark.png)

[在指定时刻新建事件](Screens/31-super-timeline-event-editor.png) · [保存后在原轴上定位](Screens/32-super-timeline-new-event.png)

## 模型与存储回归

[Linux 复测数据](spatial-linux.json)记录了 Swift 6.4.3 的运行结果。常规 Debug 与 Release 各 183 项通过，默认不加载模型。对 `48d3047` 另行启用真实 Qwen 的 Debug 运行共 184 项通过。独立档案验证器 13 项通过。另运行崩溃恢复、MCP、扩展交接等检查，这些覆盖存在交叉，未累计为总数。

| 场景 | 校验方法与观察 |
| --- | --- |
| 目录归属 | 同名及空目录、1,050 层存储、禁止环与多父、移入移出、订正、回收、锁及旧窗口冲突。按原固定引用逐项核对恢复、合并及索引重建。 |
| 文件导入 | 字节冻结、同名配对、未选字幕、可见链接与重复目标拒绝、上限和原目录时间。预览前后修改源文件，不得改变确认时导入的内容。 |
| 可视化快照 | 两个窗口分别选择、缩放、折叠。主选被另一连接修订后，保留其余有效高亮和收集栏旧版本。旧窗口折叠不会覆盖新快照。跨库、旧版本和片段不会混入当前整件的局部选择。 |
| 排布与输入 | 同时刻 12,000 项，正反顺序、极值相邻毫秒和指针连续缩放。将折叠导航可达集合与逐条投影交叉核对。树的相机往返折叠 100 次后保持屏内父节点位置及真实比例。 |
| 旧数据与权限 | 独立 Python 工具核对档案，当前合成资料和旧版样本重建再导出均零差异。授权的邻接查询不能泄露没有读取权限的端点。 |
| 真实模型 | 另在 Linux Swift 6.4.3 的隔离库运行本地 Qwen3-4B Q4_K_M 和 llama.cpp b7348，24.321 秒。分开核验试行两周、周三晚复习和长期依据不足，结果带固定引文。未请求云推理。 |

[文件夹协议](../Docs/Folders.md) · [时间轴算法与百万事件测试](../Docs/ChronologyEngine.md) · [空间布局性能](SpatialPerformance.md) · [初版端到端证据流程](Acceptance.md)

## 已发现并回归的具体问题

- 初版在较短窗口中把较晚日期推到了屏外，侧边计数覆盖时间。已调整卡片、分叉间距和回折插值。计数现在位于工具栏，折叠时轴上仍有对应的标记。用同一组 17 条记录验证 834 × 481 点窗口能显示全部，最后的 832 × 481 点窗口也能完整显示。窄窗能逐组查看。
- 挤开的卡片在捏合时曾漂移。已把卡片相对真实时间的位移纳入下一帧的反算，同时校准横向距离。空白处和主轴继续按指针下时刻缩放。
- 某一束最早的卡片仍拥挤时，末尾相距很远的事件曾一起留在窗口外。现在空隙充足的卡片可单独回轴。640 × 481 点、反向 4 倍案例的两项已在几何测试中回到可见列。另用 40,000 组不规则时间序列核对分支避让，6,912 组场景核对折叠可达性。
- 极小倍率曾出现短枝末端与圆点断开、长干消失、屏外点能误触和另一采样代表被选中。已统一文档取样和点击几何，按屏幕半径保留跨边缘可见部分。目录聚焦与普通层级使用同一键盘顺序。
- 并发修订时旧的收集请求曾只保存对象 UUID，可能收集未看过的新版本。与内容相关的输入现携带固定版本。布局更新期间按方向键，等待布局发布后再定位。

独立复核使用 Swift 几何记录器和只含合成数据的临时库。第一轮覆盖 144 组布局、30,299 个节点、30,155 条边和 2,160 个视口。边缘复验覆盖 31 至 10,000 层、432 个视口和 290 步键盘导航。相同视口在增加代表间距前后分别记录 34,193 和 23,410 个已绘制圆心，均未观察到错选或漏命中。另用 20,000 个文件独立核对 114 列的上下界，有代表点的每一列只绘制一次完整侧干。两个读连接各取样 8,000 次，第三连接写 32 批，每批同时修订 8 条，未观察到混合批次或版本回退。这些是模型和路径验证，原生运行结果单列在上文。

早期的辅助功能实现遇到 AppKit 两种协议对于标识符是否可空的不同约定。使用稳定的非空标识符后，真实窗口能访问卡片，按屏幕位置拖动，离屏测试也会检查按钮身份、位置更新以及失效操作的移除。另一项回归来自恢复了两个窗口后，测试曾在所有窗口查找选择栏。当前测试把活动窗口的选择与其他窗口隔离，弹出面板单独查找。

## 复测与边界

```sh
./script/validate.sh
swift test --filter 'WorldTreeTests|AtlasInteractionTests|ChronologyTests|AtlasMatchTests|Folder'
CONFIGURATION=Debug ./script/build_and_run.sh --verify
CONFIGURATION=Release ./script/build_and_run.sh --verify
LIFEOS_RENDER_SCALE=100000 swift test -c release --filter AtlasRenderTests
```

最后三条需要 Apple Silicon Mac、macOS 27 和 Xcode 27。使用独立测试账户运行[完整 XCUITest](../Docs/MacUI.md)，避免记录私人窗口。CI 使用标准 GitHub 托管的 `xcode-27` 和 `ubuntu-24.04` 运行器。

- 交付的是沙盒开发签名包。尚无 Developer ID 签名、公证和面向公众发行的安装器。应保留重要原件及独立备份。
- 自动测试无法代替在实体触控板上的手感验收、人工 VoiceOver 阅读、中文输入法与多显示器切换。离屏 Quartz 绘制不等于实时合成帧率。
- 导入上限为每批 256 项、每件原件 256 MiB、每批原件 384 MiB。目录导入默认跳过隐藏内容。源文件修改时间单独保留，缺失发生时刻时使用记录时间。
- 几何测试达到百万条的规模。完整资料库中百万对象与千万关系的端到端原生交互仍是待验证目标。页面和版本格式的历史边界见[上一版性能记录](Performance.md)。

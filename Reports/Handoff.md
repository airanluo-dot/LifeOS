# 维修记录扩展独立交接

2026-12-26 UTC，一名未参与 LifeOS 实现的独立子代理在已有工作树中操作。开发依据限于根目录和示例目录的 AGENTS.md、[任务书](../Docs/LifeOS-Codex.md)、[总体设计](../Docs/Architecture.md)、[扩展说明](../Docs/Extensions.md) 与 [Reading 示例](../Examples/Extensions/Reading)。未阅读实现或测试源码。交付物仅包括 [RepairLog](../Examples/Extensions/RepairLog) 的两份 JSON 与本报告。

## 验收结论

新类型无需修改宿主。使用 [维修记录清单](../Examples/Extensions/RepairLog/manifest.json) 和 [合成台灯原件](../Examples/Extensions/RepairLog/article.json) 运行 `extensionHandoff`，Debug 和 Release 均通过。以下各组包含重复用例，不能累加为独立验收项。

| 运行范围 | Debug | Release |
| --- | --- | --- |
| 单独运行 `extensionHandoff`，指定 RepairLog | 1 项通过，0.101 秒 | 1 项通过，0.062 秒 |
| 扩展测试组，使用默认样例 | 9 项通过 | 9 项通过 |
| 扩展测试组，明确指定 RepairLog | 9 项通过 | 9 项通过，重新构建 Release |

按更新后文档导出样例变量，整组复测耗时为 Debug 0.150 秒、Release 0.226 秒，均退出 0。

另在 `c0c7d08` 加当时工作树运行全量回归，保留 RepairLog 环境变量。Debug 与 Release 均退出 0，Swift Testing 各报告 9 个套件、56 项，两次均明确跳过 `qwen()`。交接用例分别耗时 0.478 秒和 0.450 秒。

## 资料契约

从公开示例复制文件，定义 `org.example.repairlog.inspection`，扩展 ID 为 `org.example.repairlog`。宿主 API、发布版和模式均为 1。标题来自 `equipment`。正文按故障现象 `symptom`、复测结果 `retest` 的顺序排列，每段由宿主生成固定引用。新类型没有旧数据需要迁移。后续改变字段语义或顺序需提高发布版和模式，保留旧清单、原件与固定引用。

- 合成台灯的第一段包含占两个 UTF-16 单元的扳手符号。按公开协议在两段间加入 U+2029，独立计算第二段起点为 17，长度为 16，单位均为 UTF-16 码元，起点从零开始。复测结果为“更换开关后，台灯连续亮了十分钟。”
- 未映射的 `bench` 对象含数组、`5.00`、布尔值与空值，便于区分原件逐字节保留和普通 JSON 重编码。资料原件 314 字节，SHA-256 为 `2c04137f530352d43f27dc011a1832b0c00787b36f5375c2c664f8aab23b7d3e`。
- 清单按交接要求声明五项能力。资料来源与上下文的链接由宿主传入，原件无执行入口。单段工具授权与两段复核分开进行，选择集中的上下文笔记需排除。

## 复现

环境为 Debian 13、Linux 6.18.64、x86_64、Swift 6.2.3 RELEASE。开始时为 `1692e4e` 加当时工作树，按更新后的交接文档重测时为 `33aaa04` 加工作树。主工程并行演进，使用独立 SwiftPM 构建目录。以下命令在仓库根目录执行，本次先用 `source /workspace/scratch/env` 载入工具链。其他环境直接使用本机 Swift，将构建目录改到可写位置。

```sh
scratch=/workspace/scratch/handoff
sample="$PWD/Examples/Extensions/RepairLog"
unset LIFEOS_EXTENSION_SAMPLE
LIFEOS_EXTENSION_SAMPLE="$sample" swift test --scratch-path "$scratch" --jobs 2 --filter extensionHandoff
swift test --scratch-path "$scratch" --jobs 2 --filter LifeExtensionsTests
swift test --scratch-path "$scratch" --jobs 2 -c release --filter LifeExtensionsTests
LIFEOS_EXTENSION_SAMPLE="$sample" swift test --scratch-path "$scratch" --jobs 2 -c release --filter extensionHandoff
export LIFEOS_EXTENSION_SAMPLE="$sample"
swift test --scratch-path "$scratch" --jobs 2 --filter extensionHandoff
swift test --scratch-path "$scratch" --jobs 2 --filter LifeExtensionsTests
swift test --scratch-path "$scratch" --jobs 2 -c release --filter LifeExtensionsTests
swift test --scratch-path "$scratch" --jobs 2
swift test --scratch-path "$scratch" --jobs 2 -c release
unset LIFEOS_EXTENSION_SAMPLE
```

在首次 Debug 构建后，额外将目录指向缺少清单的父目录作为负对照。该命令按预期退出 1，错误为 `NSCocoaErrorDomain 260`，明确指向缺失的 `Examples/Extensions/manifest.json`。这表明测试采用环境变量指定的目录，没有静默切回默认示例。

```sh
LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions" swift test --skip-build --scratch-path "$scratch" --jobs 2 --filter extensionHandoff
```

## 交接过程中发现的问题

- 同一工作树有并行改动。首次交接用例打印通过，外层管道返回 1。已编译的 Debug 用例直接重跑时退出 0，指定新样例的整个扩展组也通过 9 项。其后重新编译先遇到 `Library` 初始化器及 actor 隔离报错，随后构建检测到 `ReviewTests.swift`、`LibraryShelf.swift` 和 `Evidence.swift` 在编译中变化，另两次暂时找不到命令行工具的 `benchmark`、`crashTest`、`interruptedChild`。已报告主工程维护者。最终计数取重编译成功后的测试结果。复用此前可执行文件时也得到相同的扩展组结果。
- SwiftPM 提示可安装 `libsqlite3-dev`。此环境通过现有工具链完成链接及测试，未另装系统包。
- 交接开始时，扩展说明的第二、第三条命令没有继承第一条命令临时设置的环境变量。复查时公开说明已改用 `export LIFEOS_EXTENSION_SAMPLE`，让整个测试组沿用指定目录。上面的命令另外保留默认示例作对照。

## 交接场景与观察边界

以下步骤由公开文档指定的 `extensionHandoff` 执行。命令行只给出整条测试结果，表格按文档描述拆解覆盖面。未逐步查看内部断言、临时库或产物。

| 场景 | 新资料上的核对内容 |
| --- | --- |
| 导入与定位 | 安装清单、创建上下文笔记并导入带原件的台灯记录。检索复测结果，从固定链接返回第二段 |
| 连续收集 | 按复测结果、上下文笔记、故障现象的顺序加入选择集，排除笔记并保存 |
| 权限与复核 | 只批准第二段时不得读取第一段。另行批准两段后，使用本地来源核对，将两条固定引用写入报告 |
| 卸载与往返 | 按字节导出原件，卸载扩展，恢复至空库并重建索引。核对版本、关系入口、片段、原件、选择顺序与排除项、审核记录、运行与产物，重装后核对字段行数据 |

复核使用 `ReviewEngine` 的本地来源核对模式。这次交接没有调用生成模型，也不能证明开关就是故障原因。模型联调、首次授权弹窗、原生窗口内连续选择和跳转、VoiceOver 均需独立验收。Linux 不能执行 macOS 27 应用，Apple Silicon 真机应另跑 `./script/build_and_run.sh --verify` 并逐项做界面检查。上面的 UTF-16 位置是按协议独立计算的预期值，测试终端没有展示实际内部偏移量。

# LifeExtensions v1 · 用声明式清单接入资料类型

第三方只交付 UTF-8 JSON 数据。LifeOS 解释有限的字段映射，负责 SwiftUI 原生显示、读写、核验和权限。清单没有执行入口，不接受脚本、动态库、网络端点、文件路径、凭据、嵌入网页或自定义布局代码。受信任的宿主模块可导入 Swift 包 `LifeExtensions`，安装的 JSON 扩展拿不到 Swift 对象或数据库。

## 独立开发交接

从项目根目录开始。只在合成资料上运行示例和测试，测试会显式批准本地读取与草稿写入。

1. 复制 [阅读摘录](../Examples/Extensions/Reading) 里的 `manifest.json` 和 `article.json` 到任意目录。清单与资料保持分离。资料文件名 `article.json` 仅供测试约定。
2. 为新类型更换 `id`、`kind`、`name`、`titleKey` 和至少两个 `fields` 条目。比如 `net.example.walk`、`net.example.walk.observation`、`自然观察`、`place`、`species` 和 `description`。用相应键写一条合成资料。可以附加一个清单没列出的 JSON 对象以测试完整往返。
3. 交接测试保留示例的五项能力，两个以上正文值用不同的简短字符串，前两段合计小于 128 KiB。真实模块请只申请实需的能力。
4. 在仓库根目录执行测试。把下方目录换成自己的绝对路径。

```sh
export LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions/Reading"
swift test --filter extensionHandoff
swift test --filter LifeExtensionsTests
swift test -c release --filter LifeExtensionsTests
```

`extensionHandoff` 只使用公开 API。它安装新类型，创建上下文笔记，读入带原件的对象，搜索第二段并从链接返回。它按第二段、笔记、第一段的顺序收集，排除笔记，保存选择集，验证只授予第二段时不能读第一段。独立批准的本地复核将两段固定引用写入报告。随后逐字节导出、卸载、恢复至空库、重建索引，逐项比较版本、关系入口、选择顺序与排除项、审核记录、运行、产物、原件和片段。重新安装后核对原生行数据。测试走 `ReviewEngine` 的本地来源核对模式，不调用生成模型。原生窗口、VoiceOver 和真实模型的验收须单独执行。

## 清单和原件

| 键 | 约束与用途 |
| --- | --- |
| `api.min`、`api.max` | 闭区间，正整数且覆盖宿主 API 1。其他区间返回 `incompatibleAPI` |
| `id` | 反向域名，3 至 8 段，最多 120 个 ASCII 字节。段首小写字母，后续允许小写字母、数字和连字符。它只是命名空间。v1 不验证域名所有权 |
| `name` | 显示名，1 至 160 UTF-8 字节，拒绝空白名、控制与双向覆盖字符 |
| `version`、`schema` | 1 至 1,000,000 的正整数，分别表示扩展发布版和资料模式。升级增加发布版，同模式的标题键、字段键和顺序必须保持一致。变更含义或结构时增加模式 |
| `kind` | `id` 后接点和单个类型键，总长不超过 160 个 ASCII 字节，同一模块内不允许变更 |
| `titleKey` | 原件中映射到标题的字符串键，标题最多 1024 UTF-8 字节 |
| `fields` | 一至 32 项 `{"key":"passage","label":"摘录"}`。键在整张清单中唯一，默认显示顺序和正文顺序相同，标签规则同名称 |
| `capabilities` | 非空、无重复、只能使用下表的能力。新增能力须明确批准 |

类型键和字段键用 ASCII 字母开头，后续允许字母、数字、连字符和下划线，最多 64 字节。清单只认上表结构。清单最大 32 KiB，原件最大 1 MiB。两者均要求顶层为对象，深度不超过 16，最多 1024 个 JSON 键，拒绝同一对象的重名键。原件的已映射字段必须是非空白字符串。未知字段不转换、不执行，也不会隐式生成引用或改变权限。正文按原字段原样保留文本，用 Unicode 段分隔符 U+2029 拼接。每个字段独立生成块 UUID、片段 UUID、UTF-16 位置与精确引文。即使两段文字相同也能精确区分。

`Content.fields` 保存 `module.id`、`module.version` 和 `module.sha256`。后者标识导入时清单的原始字节。摘要仅用于完整性检查。扩展载荷 `Content.payload` 是 `{"format":1,"fields":{"字段键":"片段 UUID"}}` 的 UTF-8 JSON。完整资料文件按摘要保存于 `Content.original` 对应的原件区，未知字段、缩进、顺序及未映射值逐字节保留。链接只能由宿主传入已固定的本库引用，导入上限 64 条。导出原件不会写回后续编辑或批注。迁移编辑历史、链接和权限边界请使用结构化资料包。

## 宿主接入

| 能力 | 宿主操作及权限边界 |
| --- | --- |
| `importDocument` | `prepareImport` 生成不可变预览。由用户选定空间、审阅标题、正文、链接及重复项后，显式 `commit`。打开库时通过 `in:` 绑定当前库实例，避免误写同 ID 副本。同一预览重试返回相同版本。重新准备视为独立资料。来源、请求和原因写入核心提交记录 |
| `render` | `render` 为所有者返回 `NativeCard`。用原生纯文本显示每行的 `label`、`value`。按钮跳转 `ref`，收集操作追加同一引用。原件和个人关系仍由核心读写 |
| `exportOriginal` | 只允许宿主为已选记录校验并读取原件。保存目的地与覆盖冲突由用户控制 |
| `readSelection` | 注册只读工具 `<id>.readSelection`。`invoke` 每次只返回精确获批的一个 `Excerpt`，含引用、类型和文字。不自动读整件、相邻段、标题、摘要或附件。最多 128 个已批准引用，输出不超过 1 MiB |
| `observeChanges` | 同时需要 `readSelection`。宿主按固定授权范围拉取事件。只有获批文字和稳定事件 ID 可交给订阅消费者。没有事件触发写入入口 |

```swift
import Foundation
import LifeCore
import LifeExtensions

// 由应用共享同一个目录实例。stateURL 位于本机应用容器，独立于资料库。
let catalog = try ExtensionCatalog(at: stateURL)
let manifest = try ModuleManifest.decode(manifestData)
// userApprovals 由用户审阅此版本声明后给出。禁止直接采纳输入文件的授权建议。
try await catalog.install(manifestData, approving: userApprovals)
let preview = try await catalog.prepareImport(documentData, module: manifest.id, space: .study, in: library)
// 显示 preview.content，并使用 library.duplicates(of:) 检查原件摘要。确认后再提交。
let item = try await catalog.commit(preview, to: library)
let card = await catalog.render(item)
if let row = card.rows.first {
    let excerpt = try await catalog.invoke(
        module: manifest.id, reference: row.ref, approved: approvedSelection, in: library
    )
    // 仅将 excerpt 交给获批任务。订阅者或模型看不到 card。
}
```

`approvedSelection` 必须由受信宿主在调用时重新检查主体、用途、次数、期限和任务范围。扩展清单或模型输出不能提供授权。接口再次检查精确引用、资料类型、库、当前模块、授权代次、核心空间与来源限制。工具拒绝时不透露目标是否存在。禁用或卸载会使未提交预览失效，读取完成时再次检查授权。用户发起取消后，解析、事件扫描与提交前检查 Swift 任务取消状态。已经提交的数据可按库历史追溯。

## 事件、撤权与生命周期

使用 `try await catalog.changes(module: id, approved: refs, in: library, after: checkpoint, limit: 32)`。首次传 `nil`，每次最多扫描 64 条核心已提交版本，批准范围 1 至 128 个固定引用，事件文字总计最多 2 MiB。按提交顺序返回每个版本的事件，同版本内按选择顺序去重。处理完成后由宿主存储 `page.checkpoint`，可用 `JSONEncoder` 编码。遇中断从上个检查点重读，以 `event.id` 即版本 UUID 去重。若 `page.caughtUp` 为假，继续拉取，允许中途得到空页。检查点、页数、扫描范围和进度只留在受信宿主，不能交给模型。变更模块、撤权后重新启用或改变冻结选择须从头重放。新增版本需另获授权。事件只能被读取，不会自动写入或触发级联任务。

用 `await catalog.installed()` 查询当前模块、启用状态和历史版。安装更新仍调用 `install`。相同版本的清单字节必须完全相同。保留当前版及最近切换的七份清单，最多安装 32 个模块。用 `rollback(id, to: version, approving: grants)` 退回较早版本。回退若恢复了已被移除的能力，同样需要审批。`disable(id)` 后需通过 `enable(id, approving: grants)` 重新批准全部能力。`uninstall(id)` 清除本机安装状态，保留资料和历史。重新安装从零授权。资料库恢复不携带插件安装或批准状态。

本机目录以原子替换写入，锁住并发写入，旧实例遇到 `staleCatalog` 须重新加载后重审。维护最近 512 条安装、授权变更和工具访问记录，可通过 `await catalog.audit()` 查看。不记录正文、路径或目标 ID。目录校验出错时保留原文件，由宿主报告 `damagedCatalog` 并使用临时空目录 `ExtensionCatalog()` 浏览。模块缺失、暂停、模式不匹配、字段不再完整或载荷无法解释时，`render` 返回 `isFallback`。此时由宿主显示通用正文、引用与原件，不猜测新版字段，不回写旧资料。

错误以 `ModuleError` 分类。输入与兼容问题检查 `malformedManifest`、`malformedDocument`、`incompatibleAPI`、`versionConflict` 和 `quota`。访问问题检查 `denied`、`unavailable`、`stalePreview` 和 `invalidCursor`。数据问题检查 `integrity`、`damagedCatalog` 和 `staleCatalog`。取消、文件 I/O 和核心事务错误也会向调用方传播。失败后不可自动扩大权限。

v1 只支持每个清单一种结构化文本类型、原件双向保存、本地原生字段展示和受限读工具。没有第三方进程、远程连接器、签名市场或动态脚本。损坏清单和错误输入的测试覆盖声明式解析失败、原件留存与权限隔离。未来如开放 XPC 服务，需另行验证签名、进程崩溃、沙盒和重启恢复。

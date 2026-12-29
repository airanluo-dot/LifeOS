# LifeOS 0.3.0 控制中心 Swift SDK 与 CLI

这个指南面向编写本地 Swift 宿主、自动化命令和声明式扩展的开发者。完整工程示例在 [Examples/ControlSDK](../Examples/ControlSDK/Package.swift)。应用中的对应操作见[工作流编辑器](WorkflowEditor.md)，记录和状态迁移见[控制中心架构](ControlArchitecture.md)。

## 从一个离线双 Agent 任务开始

示例从全新的合成资料库中取两个固定片段。录音里两次出现“先试两周”，宿主选取第二次，即 75 至 80 秒。PDF 的输入是第 2 页“周三晚复习”的矩形区域。两位 Agent 各限一件，工作空间只含 `study`，模型调用、令牌和费用上限均为 0。`source` 模式使用编译进 LifeAgent 的原文核对规则，全程无需联网、模型服务或凭据。

在仓库根目录执行。Swift 包使用 Swift 6 语言模式。应用以 Apple Silicon macOS 27 为目标。Linux 上调试可移植组件需要 Swift 6、SQLite、zlib 和 OpenSSL 开发库。把构建缓存和输出放在仓库外。

```sh
LAB="$(mktemp -d)"
SAMPLE=Examples/ControlSDK
swift build --package-path "$SAMPLE" --scratch-path "$LAB/build" --product study-host
HOST="$(swift build --package-path "$SAMPLE" --scratch-path "$LAB/build" --show-bin-path)/study-host"
"$HOST" demo "$LAB/Study"
"$HOST" inspect "$LAB/Study" > "$LAB/history.json"
"$HOST" export "$LAB/Study" "$LAB/run.json"
python3 -B Tools/verify_exchange.py "$LAB/Study/Study.zip"
for extension in json yaml md csv; do
    result="$LAB/results.$extension"
    "$HOST" export "$LAB/Study" "$result" --include-outputs &&
        python3 -B Tools/verify_exchange.py "$result" --compare "$LAB/Study/Study.zip" || break
done
```

`demo` 的目标目录必须尚不存在。在终端核对清单、初次运行及人工审批三个请求，逐次输入 `yes`。其他回答会拒绝当前请求。仅对隔离验收，可在另一个新目录改用下面的显式许可。该选项只适用于本例内置的合成资料和工作流，不接受外部输入文件或服务地址。

```sh
"$HOST" demo "$LAB/Batch" --approve-synthetic
```

运行分为五步。

1. [Study.swift](../Examples/ControlSDK/Sources/StudyHost/Study.swift) 中的 `countOccurrences` 工具只读录音引文，统计“两周”。它通过与应用相同的 MCP 路径执行，返回计数和已批准的来源。
2. 期限复核员只通过 `references` 连线取得该片段。日程复核员独立读取 PDF。根任务允许两条分支并行，完成顺序不影响引文次序。
3. 两份报告通过 `findings` 送至审批节点。宿主停止第一个调度器，重新打开资料库，核对持久检查点、工具计数和每条结论指向的固定来源。此时需要新票据。
4. 复核通过后由 `organize` 生成有序选择集。宿主检查先前回执仍在、每步只执行一次、两条固定引文顺序不变。含产物的 ZIP 在内存中重新解码并比对，通过后才写到新建目录的 `Study.zip`。
5. [StudyHost.swift](../Examples/ControlSDK/Sources/StudyHost/StudyHost.swift) 的 `inspect` 通过 `Library(inspecting:)` 只读打开 `Study.sqlite`。它从指定版本向前每次读取至多 12 条，只保留各检查点的固定引用、时间、状态和回执数，最后按时间正序输出。`historyPages` 是已读页数，步骤、回执和预算消耗来自所选版本。`export` 支持 JSON、YAML、Markdown、CSV、ZIP，默认省略产物正文。所有导出都拒绝覆盖。

检查 `history.json` 首尾状态为 `awaitingApproval` 和 `completed`，中途有包含 3 条回执的待批版本，最终 `spend.modelCalls` 为 0、`spend.toolCalls` 为 1。四次 `--compare` 均应给出 `equivalent` 为真和空的 `changed`。仅含摘要的 `run.json` 不参与全量比对。

示例还检查相同请求 ID 只返回同一次运行，安装过工具但漏授执行权时报 `approvalRequired`。交互拒绝运行或人工关口会取消本次任务。若只拒绝安装，库中还没有运行可供 `inspect`。请保留需要复核的目录，每次重新演练使用新路径。

### 复现离线验收

沿用上方的 `LAB` 和 `HOST`。编译 CLI 后，运行[验收脚本](../Tools/test_control_sdk.py)。脚本仅依赖 Python 3 标准库和系统伪终端，使用全新临时库，结束时清除。请勿给 Python 加上 `-O`。

```sh
swift build --scratch-path "$LAB/cli" --product lifeos
CLI="$(swift build --scratch-path "$LAB/cli" --show-bin-path)/lifeos"
python3 -B Tools/test_control_sdk.py "$CLI" "$HOST" --history-cli "$CLI" --report "$LAB/SDK"
```

脚本把宿主分页读出的固定引用与另一进程读取的完整历史逐一比对，再通过伪终端核对三次授权提示。在人工关口，历史清单仍可验证，当前工具目录和授权已不再需要。脚本拒绝继续并检查取消后的回执。另用完成的工作流在新库进行导入、权限隔离和显式安装测试。

`--history-cli` 额外测试带 `--limit` 的历史接口。可传同一份 CLI，或传支持分页的另一份构建，用于对照旧版的完整历史数组。省略时仍会把宿主分页结果与完整数组比对。`--report` 也可省略。指定时目录必须尚不存在，全部断言通过后写入 `Result.json`、`Import.json` 和 `Environment.txt`，记录实际计数、二进制和脚本指纹以及未验证项目。参见[本次环境与复现信息](../Reports/Control/SDK/Environment.txt)。

## 依赖与信任范围

最小 SwiftPM 客户端可参照示例清单，按实际位置修改 `path`。可执行目标使用 `import LifeCore` 和 `import LifeAgent`。没有动态插件加载、脚本解释器或第三方数据库接口。

```swift
dependencies: [.package(name: "LifeOS", path: "../..")],
targets: [
    .executableTarget(name: "StudyHost", dependencies: [
        .product(name: "LifeCore", package: "LifeOS"),
        .product(name: "LifeAgent", package: "LifeOS")
    ])
]
```

| 层次 | 职责与公开入口 |
| --- | --- |
| 受信宿主 | 持有 `Library`，取得文件权限，显示真实预览并收集人的决定。一个物理库的活动窗口应共享同一个 `ControlScheduler`，以便共同限制并发和撤权 |
| LifeCore | `Library(at:)` 新建或读写，`Library(inspecting:)` 只读检查。`Record`、`Reference`、`Excerpt`、`ScopedSelection`、事务、原件与历史是共同的数据基础 |
| LifeAgent | `ControlStore` 管定义和历史。`ControlScheduler` 管授权、执行和恢复。`ControlSchedules` 消费时间和事件。`ToolRegistry`、`KnowledgeBase`、`ModelGateway` 分别管理受限工具、资料来源和单次模型操作 |
| LifeExtensions | 独立资料适配入口。需要定义资料类型、字段和定位时参考[资料扩展](Extensions.md)。控制中心工具有自己的清单 |
| 模型和 MCP 客户端 | 模型使用编号、类型和批准文字。受信的 MCP 连接可提交已经获准的固定引用。二者都不能选择资料库、构造授权、代替人同意、安装扩展或读取密钥 |

以 `Reference.url` 和 `Reference(url:)` 编解码 `lifeos://library/<库 UUID>/object/<对象 UUID>?v=1&revision=<修订 UUID>&fragment=<片段 UUID>`。整件省略 `fragment`。`latest` 用于找到待复核的新版本。执行、回执、引证和变更基线都要使用具体修订。权限仍须另行验证。位置和版本语义详见[引用协议](References.md)与[资料安全](Security.md)。

### 定义的创建、修改与复制

`ControlStore.save` 首次保存时不传 `replacing`。修改时保留定义 ID，传原固定引用。`SavedDefinition` 的 `id` 是库内对象 UUID，`ref` 绑定具体版本，`value` 是解码值，`links` 保留依赖，`recordedMS` 为记录时刻。`copy(named:)` 分配新 ID，仍要核对复制来的范围、记忆和工具。

```swift
import LifeAgent
import LifeCore

func reviseTask(_ saved: SavedAgent, in store: ControlStore) async throws -> SavedAgent {
    var draft = saved.value
    draft.task = "只标出试行期限并引证原文。"
    return try await store.save(draft, replacing: saved.ref)
}

func bind(_ graph: SavedWorkflow, to reviewed: [SavedAgent],
          in store: ControlStore) async throws -> SavedWorkflow {
    guard reviewed.map(\.id) == graph.value.agentIDs else { throw ControlFailure.invalidDefinition }
    return try await store.save(graph.value, replacing: graph.ref, using: reviewed.map(\.ref))
}
```

工作流按首次使用的顺序固定 Agent 版本。修改模型、环境或角色后，宿主须展示新版定义并重新保存相关工作流。旧运行继续引用原版本。原配置过期时，使用新工作流版本创建新请求。不能把历史运行悄悄换绑到其他 Agent。

| AgentDefinition 字段 | 语义和限制 |
| --- | --- |
| `version`、`id`、`name`、`enabled` | 版本 1。名称 1 至 256 个 UTF-8 字节，拒绝空白、控制或双向控制字符。停用后不能新执行 |
| `role`、`task` | 角色和任务各非空、最多 8,192 个 UTF-8 字节。模型步骤会附加节点说明。原文核对使用确定性规则 |
| `profile` | `ModelProfile` 指定 `source`、`apple`、`lmStudio` 或 `compatible`，加模型名、服务根地址、上下文、输出、温度、超时、响应格式和可选价格。仅网络模型可显式开启 `qwenNoThink`。禁止隐式切换 |
| `jsonKeys` | 可省略。非空时仅限 JSON，最多 16 个不同的字段名，使用 `^[A-Za-z_][A-Za-z0-9_]{0,63}$`。对象必须恰好含这些字符串字段。存入、交接和跨格式恢复均核对形状。`ModelRequest` 使用同名参数 |
| `outputFormat`、`verbatimEvidence` | 省略输出方式时为 `evidence`。逐字模式要求模型为每个可引用来源依次返回一条连续原话。`markdown`、`json` 只适用于推理模型，不生成证据索引 |
| `environment` | `spaces` 只能选 `personal`、`study`、`work` 的非空子集。`allowLoopback`、`allowRemote` 分别限制本机 HTTP 和远程 API。`concurrency` 为 1 至 8，`maxInputBytes` 为 1 至 131,072，`maxToolRounds` 为 0 至 8 |
| `tools` | 最多 32 个不同的稳定调用名。列出名称只规定能力上限。执行仍需本库工具可用及本次 `ToolGrant` |
| `memory`、`allowed` | 都是固定引用。省略 `allowed` 时以审批范围为限，显式 `[]` 阻止选择原文。显式白名单必须包含记忆。两者去重后最多 64 件，且同库。记忆自动加入分配，必须展示给人 |

### 工作流与数据通道

`WorkflowDefinition` 有 `version`、`id`、`name`、`nodes`、`edges`、`budget`。保存前先 `validate()` 并检查 `lacksSource(for:worker:selectionEmpty:)`。图允许 1 至 128 个节点、最多 512 条边、32 个不同 Agent。普通连线必须构成有向无环图，每对起止节点只能有一条直接边。节点和边的 UUID 只在当前图内解释。

- `WorkflowNode` 以 `id`、`name`、`kind` 标识。坐标 `x/y` 在 0 至 100,000 内。`parentID` 指向上游节点，决定树形位置。决定就绪顺序的是 `WorkflowEdge.from/to`。
- `inputIndices` 按本次输入从 1 编号，保留顺序且不能重复。省略选全部，`[]` 只用连线和记忆。静态工具和证据报告需要实际原文。只有通用文档工作流可以完全不带来源。
- `agent` 和 `tool` 必须提供 `agentID`。`instruction` 最多 4,096 个 UTF-8 字节。工具节点固定 `tool` 和 JSON 对象字符串 `arguments`。`offerTools` 仅适用于允许模型申请工具的推理步骤。启用时还须有分配的资料、获批记忆或引用连线。
- `condition` 和 `loop` 的 `test` 可选 `nonempty`、`contains`、`equals`、`countAtLeast`、`always`。`operand` 最多 512 个 UTF-8 字节。`countAtLeast` 统计输入值个数。`map.transform` 支持 `join`、`firstLine`、`uniqueLines`、`count`、`jsonField`。最后一种用 `operand` 指定顶层字段。
- `route` 默认为 `always`，仅条件节点可使用 `whenTrue` 和 `whenFalse`。前序步骤全部完成或跳过后才评估入边。所有入边都未激活时跳过节点。一个分支失败时不执行依赖它的节点，其他独立分支可以完成。
- `loopStart` 是唯一允许的回跳，必须指向上游单入口。循环体只能经循环节点离开，禁止嵌套或重叠。`iterations` 为 1 至 32，展开后全图最多 512 步。`approval` 使运行进入审批检查点。`organize` 把获批来源存为有序选择集。

| `mapping` | 下一步能得到什么 |
| --- | --- |
| `orderOnly` | 默认，仅规定执行顺序 |
| `references` | 按原次序传递来源，接收端独立验权后读取。工具和整理节点仅接受本项及 `orderOnly` |
| `output` | 前一步产物的文字 |
| `findings` | 证据报告的结论文字。通用文档不能使用本项 |
| `count` | 来源数量，按单条字符串传递 |

`DataMapping.canDeliver(to:)` 可用于编辑器预检。上游的映射值始终按不可信数据处理。即便只传数量也要检查来源范围。传给智能体的文字不自动带原始资料，宿主转换可以保留来源以便整理。多条边的顺序影响输入顺序。详见[连线示例](WorkflowEditor.md)。

## 从请求到可复核回执

```swift
import Foundation
import LifeAgent
import LifeCore

func runReviewed(
    scheduler: ControlScheduler, workflow: Reference, inputs: [Reference], id: UUID,
    ask: (ControlTicket) async throws -> ControlApproval?,
    confirmDelivery: @escaping DeliveryConfirmation,
    receive: @escaping @Sendable (StreamProgress) -> Void
) async throws -> SavedRun {
    let saved = try await scheduler.request(workflow: workflow, inputs: inputs, id: id)
    guard saved.value.canRetry else { return saved }
    let ticket = try await scheduler.preview(saved.ref)
    do {
        guard let approval = try await ask(ticket) else {
            await scheduler.discard(ticket)
            return saved
        }
        return try await scheduler.start(ticket, approval: approval,
                                         confirm: confirmDelivery, stream: receive)
    } catch {
        await scheduler.discard(ticket)
        throw error
    }
}
```

调用方在创建逻辑请求时生成并保存唯一 `id`，重复提交相同工作流与有序输入只取回现有运行。不同请求不得共用 ID。这里约定 `ask` 返回 `nil` 表示关闭预览。用户选择明确拒绝时，宿主应改调 `decline(ticket)`，把拒绝记为取消。回调应在本机可信界面中完成。无论新建还是重试，都必须检查返回的 `saved.value.state`，正常返回也可能需要继续处理。

### 预览与授权

1. `request(workflow:inputs:id:)` 固定工作流和输入并记录 `awaitingApproval`，此时不执行步骤。`preview(_:validFor:)` 的默认有效期为 600 秒，范围 1 至 3,600 秒。同一个调度器最多同时保留 64 个待定票据和 16 次活动运行。
2. 展示 `ControlTicket.run`、`workflow`、`agents`、预算、已消耗额度、`excerpts`、各节点 `assignments`、`priorOutputs`、`tools`、`catalogRevision`、`pendingModels`、`gate`、`gateValues`、`recovered` 和 `expires`。初次目录不存在时目录版本可能为空。固定输入最多 64 项。控制票据只能在发出它的调度器中使用，禁止序列化成授权文件。
3. `ControlApproval` 默认关闭所有权限。执行应明确同意 `read` 和 `write`。`tools` 中的每个 `ToolGrant(agent:tool:)` 精确对应一个主体和一个调用名。实际集合须包含 `requiredTools` 且不能超出 `offeredTools`。已经完成且不会再进入循环的节点无需重复授予工具权。
4. 访问本机 HTTP 需 `loopback`。访问远程服务需 `requestRemoteApproval`。恢复副本另需 `confirmedRecovery`。人工关口要求 `gate` 与当前节点 UUID 完全相同。不要把这些字段统一设置为真。
5. `start` 消费票据，批准不完整也要重新预览。每次网络推理前，`confirm` 收到 `DeliveryPreview`。核验运行、节点、Agent、输入、到期时间、目标地址、原始请求字节、费用上限及 `fingerprint`。默认回调拒绝。模型工具往返的下一轮有新的请求 ID 和内容，远程发送须再次确认。
6. `stream` 可从多个子任务回调。按 `runID`、`nodeID`、`callID` 区分增量 `delta`，在主线程更新 UI。流式片段只供预览。以持久化步骤状态和产物为准。

敏感请求的审核、模型发现、结构化输出、上下文预留、流顺序和 Keychain 接入见[模型 SDK](Providers.md)。匿名 CLI 和示例包没有应用的钥匙串权限。Mac 应用通过独立的网络服务持有凭据，绑定本机资料库副本、提供方和服务根地址。切换资料库或恢复副本需单独检查。请勿向模型传递内部 URL、文件路径、库标题、未批准的元数据、密钥或执行权限。

### 预算、步骤和产物

| `ControlBudget` | 默认值 | 范围 |
| --- | --- | --- |
| `maxBytes` | 2,097,152 | 1 至 67,108,864 |
| `maxTokens` | 65,536 | 0 至 16,777,216 |
| `maxToolCalls`、`maxModelCalls` | 32、16 | 0 至 512、0 至 256 |
| `maxCostUSD` | `nil` | 无金额上限或 0 至 1,000,000 美元 |
| `parallelism` | 3 | 1 至 8 |
| `timeoutSeconds` | 600 | 1 至 86,400 |

每次开始取得一个新的执行期限。已消耗的字节、调用数和令牌等跟随同一运行累计，重试和子任务共享根预算。发送前先写入 `reserved` 回执。费用未知且设有金额上限时拒绝超出可确认范围的调用。`ControlSpend` 对未测量的模型用量保留整笔预留。已测量时按输入、输出令牌和已知费用结算。`unknownCost` 为真时不得将显示金额当作完整费用。`denied` 与 `notSent` 不扣取这笔预留。

| 数据 | 常用字段与检查 |
| --- | --- |
| `WorkflowRun` | `workflow`、`inputs`、`schedule`、`state`、`budget`、`spend`、`attempt`、`steps`、`receipts`、`outputs`、`error`、`retryMS`、`unsettled`。历史 `approvalID`、`approvalDigest`、`approvedTools` 和 `toolBindings` 仅供审计 |
| `StepRun` | `id` 与节点对应。`parentID` 构成树。检查 `state`、`attempt`、`iteration`、`startedMS`、`finishedMS`、`branch`、`output`、`error`。`sources` 是结果的有序来源，`lineage` 包括上游数据涉及的原始范围，`feedback` 和 `feedbackInputs` 记录循环反馈 |
| `ControlReceipt` | `id` 为操作标识，另有 `nodeID`、`attempt`、`fingerprint`、`external`、`state`、起止时间、输入输出字节、令牌和费用预留、`usage`、`resultDigest`、`httpStatus`、`retryMS`、`error`。`kind` 可为 `model`、`tool`、`comparison`、`transform`、`organization`、`human` |
| 产物 | 工具或转换结果用 `org.lifeos.control.result`，报告与通用文档用 `artifact`，选择集用 `selection`。在证据报告上用 `FindingIndex.sources(for:in:)` 检查一条结论的来源，再逐件验证当前访问权限。结果标为待核验，逐字相符也不能证明事实成立 |

用 `store.run(id)` 跟踪当前版本，用 `store.run(ref)` 读固定版本。浏览检查点时用 `store.historyPage(of: saved.ref, limit: 20)`。返回的 `items` 从该版本开始向前排列，`next` 是下一页第一条的固定引用。直接用它续读，其他窗口此时追加的版本不会挤动页面。每页可请求 1 至 1,000 项，默认 20。原始快照累计超过 8 MiB 时会提前分页，单条大记录仍能独立返回。以 `next == nil` 判断读完。

原有 `store.history(of:)` 仍从最新版本开始返回完整数组。查看多次运行用 `store.runs(limit:offset:)` 分页。可先比较 `library.changeSequence()`，变化后才刷新列表。`scheduler.activeIDs` 只反映当前调度器的进程内状态。

### 暂停、恢复与未知结果

| 当前情况 | 调用方式和禁止事项 |
| --- | --- |
| `running` | 当前调度器用 `stop(id, pause: true)` 暂停，`stop(id)` 取消。调用方任务取消也会触发暂停。要停全部任务用 `stopAll(pause:)` |
| `awaitingApproval` | 获取最新固定引用并重新预览。若 `ticket.gate` 存在，展示该节点及输入后仅批准这个关口。明确放弃可 `decline` 或 `cancelInactive(ref)` |
| `paused`、`partial`、`failed` | 核对 `canRetry`、错误、额度与权限，重新预览后才可重试。已提交的完成步骤不重做。依赖被替换时，核对新定义并另建运行 |
| `waitingExternal` | 等待服务恢复并遵守绝对毫秒时间 `retryMS`。到期后仍需复核，网络恢复通知不会自动重发 |
| 进程中断后遗留 `running` | 确认没有其他宿主继续驱动，调用 `recover(ref)`。未结算的外部调用进入 `unknown`，其他未结束步骤转为可重新审批的检查点。恢复动作不发送请求 |
| `reconciling` | 逐项检查 `unsettled`。从实际服务日志或计费记录核实后，调用 `reconcile(ref, operation:fingerprint:performed:proof:)`。凭据为非空且最多 65,536 字节，存其摘要。每次使用最新运行版本。仍不明确时保留此状态 |
| `completed`、`cancelled` | 不复用已有批准。需要新任务时分配新请求 ID |

已经执行却缺失可用输出时，`performed: true` 把对应回执标为 `confirmed`，全部结算后关闭该次运行，禁止重做。只有确知未发送才用 `performed: false`。若全部为 `notSent`，运行可回到 `paused`。服务未必支持幂等请求头，切勿用“没有本地输出”推断“外部未执行”。

### 时间、事件与宿主生命周期

`ControlSchedules(scheduler:)` 与任务共用调度器。用 `ControlSchedule(name:workflow:inputs:trigger:)` 创建规则，`register` 持久化，`arm(saved.ref)` 在本宿主启用。通过定时器、资料变更、唤醒或已确认的离线转在线事件调用 `tick(saved.id, atMS:networkRestored:)`。未到触发条件返回 `nil`。普通触发只生成待批运行。前一次任务须完成或取消，才能产生下一次。

| `ControlTrigger` | 触发规则 |
| --- | --- |
| `once(atMS:)` | UTC 毫秒时刻，到期生成一次后停用 |
| `interval(nextMS:periodMS:missed:)` | 按经过的时长计算。间隔 1,000 至 31,622,400,000 毫秒。错过多次时 `coalesce` 合成一次，`skip` 跳过，二者都推进游标 |
| `editedSources` | 必须指定至少一件用户编辑的整件资料。拒绝片段、文件夹、关系及运行等控制记录。编辑后对新固定版本重新请求批准 |
| `networkRestored` | 仅当宿主传入一次明确的 `networkRestored: true`。应用负责识别连接变化，CLI 需要显式事件参数 |

时间规则另可 `localPreview(ref)` 后 `armLocal(_:approval:repetitions:validFor:)`。所有 Agent 必须不使用网络，次数 1 至 100，授权存活 1 至 86,400 秒。人工审批或未完成结果会打断自动执行。`disarm(id)` 撤销内存许可，`retire(ref)` 持久停用。休眠前调用 `suspendAutomatic()` 及 `scheduler.stopAll(pause: true)`。关闭资料库时先 `disarmAll()`，再 `scheduler.shutdown()`。重开后重新复核。宿主进程须保持运行并持续调用 `tick`。应用退出或系统休眠时不会启动隐藏进程执行规则。

## 扩展开发和版本兼容

### 交付什么

- 独立工具提交一张 UTF-8 JSON 声明。[本例](../Examples/ControlSDK/Sources/StudyHost/Study.swift) 使用 `countOccurrences`。另有可以单独安装的[匹配行工具](../Examples/Toolbox/MatchLines/tool.json)。`format` 为 `org.lifeos.tool`，`api`、`schema` 为 1。`version` 是发布者递增的整数版本。固定 ID 后不要用相同版本发布不同字节。
- 宿主先 `ToolDefinition.decode`，展示 `inputSchema`、`outputSchema`、来源、能力和清单摘要。用 `registry.negotiate(_:allowing:)` 检查交集。批准后把展示时的 `snapshotCatalog()` 传给 `install(_:approving:reviewed:)`。工具可用后仍需逐 Agent 和逐运行授权。
- 编排节点前可用 `validateArguments(_:inputCount:)` 验证 JSON 和输入序号。直接调用时以 `registry.open` 固定工具及范围，设置调用、字节与时限，退出时 `await session.revoke()`。`ToolSession.invoke` 只给模型 `ToolResult.text`，宿主保留 `references`、`digest` 和 `bytes`。`handle` 用于受信的 MCP 管道，支持 `2025-11-25` 与 `2026-07-28` 的只读子集。协议示例和分页分别见 [MCP](Tools.md) 和[工具 SDK](Toolbox.md)。
- 新增工作流模板时用 `ControlBundle(agents:workflows:tools:)`，对声明调用 `ControlTool.init`。调用 `validate()` 后再编码，先在没有工具登记、没有密钥的新库中测试。清单不执行任意脚本。新的原生运算需修改受信宿主并经审查重新编译。
- 绑定外部资料时用 `KnowledgeBase.preview` 读取获准目录或公开仓库。清点候选项后，调用 `commit(_:selected:request:)`，只传明确选择的 ID。只有获得授权的固定资料才可进入运行。`detach` 保留导入历史。网络审批、文件冲突和增量导入见[知识库接口](Toolbox.md)。

### 版本与迁移

| 层 | 版本与持久化 |
| --- | --- |
| 应用和库 | LifeOS 0.3.0，SQLite 用户版本 3。保留 0.2.0 的资料包和 `lifeos://` v1 协议。整库备份、迁移、分叉和合并见[资料包](Archive.md) |
| 定义与规则 | `org.lifeos.control.agent`、`workflow`、`run`、`schedule` 均用同一 `org.lifeos.control.` 前缀，版本 1。记录保留可读正文和固定 `content.links`。规则保存在库中，不随通用工作流包自动启用 |
| 便携交换 | `org.lifeos.control` v1 包含 `agents`、`workflows`、`tools`、`runs`、`artifacts`。`ControlTool.version` 和 `ControlArtifact.version` 为封装版本 1。工具自己的发布版本独立维护。导入原件保存在 `org.lifeos.control.history` |
| 工具与资料来源 | `org.lifeos.tool-registry`、`org.lifeos.knowledge` 的记录模式为 1。安装状态、物理副本授权和操作系统书签不随通用交换文件移交 |

用 `ControlStore.bundle(for:includeOutputs:)` 从固定版本导出。选择工作流会包含依赖的 Agent 和工具，选择运行会包含它的工作流及运行快照。默认不附产物正文，仍可能含任务指令、固定引用和操作摘要。全量原件、每次修订和可恢复的资料库请使用整库导出。

`ControlExchange` 提供通用编解码。`ControlBundle.decode(_:as:)` 还会做业务校验。先检查 `ControlExchange.maximumFileBytes`，避免读取大文件后才检查。导入分为 `reviewImport(_:as:)` 和 `install(_:)`，显示 `checksum`、内容和 `needsRebinding`。同一预览重复安装使用同一回执。重新预览会分配新身份。原有来源绑定的 Agent 会清空记忆及固定白名单并停用，远程 Agent 也须重新核准。导入历史、工具及产物不会自动运行或授权。若某个步骤的全部原文来自被清空的记忆，需先重新绑定来源、启用智能体并重新保存工作流，才能执行或导出该可执行副本。原始文件仍可从导入记录中取得。

遇到未知主版本，请保存原始文件并停止解释和执行。新版本迁移须追加记录，保留旧引用。完整编码、文件大小及结构限制见[交换格式](Exchange.md)。开发者验收建议包含拒绝权限、停用工具、跨库引用、旧版本冲突、断点恢复、重复操作、错误格式、离线导出和另一份库重新绑定。

## 命令行自动化

下面以 `lifeos` 表示仓库根目标生成的二进制。`study-host` 是单独的示例程序。用下面的命令检查当前构建的实际帮助。

```sh
CLI_DIR="$(mktemp -d)"
swift build --scratch-path "$CLI_DIR" --product lifeos
BIN="$(swift build --scratch-path "$CLI_DIR" --show-bin-path)/lifeos"
"$BIN" --version
"$BIN" control help
"$BIN" control models help
"$BIN" control schedule help
"$BIN" control tools help
"$BIN" control knowledge help
```

语法中的 `DB` 是现有资料库文件，`PIN` 和带 `_URL` 后缀的对象参数都要用对应库、对象和具体修订的固定引用。在 shell 中用双引号包裹地址，保留 `&` 和完整参数。`NAME` 是显示名称或工具调用名，按命令位置区分。`NEW_FILE`、`NEW_DIRECTORY` 必须尚不存在。方括号表示可选，竖线表示择一，省略号表示可重复。摘要应取自刚核准的同一操作。

### 定义、导入导出与历史

```text
lifeos control template study NEW_FILE
lifeos control sample NEW_DIRECTORY [--local MODEL ROOT_URL [--qwen-no-think] | --apple]
lifeos control inspect FILE
lifeos control convert FILE NEW_FILE
lifeos control import DB FILE --confirm SHA256
lifeos control list DB agents|workflows|runs|schedules|imports [OFFSET]
lifeos control show DB UUID_OR_URL
lifeos control history DB RUN_URL [--limit N]
lifeos control usage DB RUN_URL
lifeos control duplicate DB AGENT_OR_WORKFLOW_URL NAME
lifeos control update DB URL FILE --confirm SHA256 [AGENT_URL...]
lifeos control export DB PINNED_URL NEW_FILE [--include-outputs]
```

- `template study` 生成三 Agent 教学模板。`sample` 创建 `LifeOS.sqlite`，装入合成资料并返回待批运行。`--local` 和 `--apple` 是显式模型选择。`--local` 使用本机示例的零单价，只有确认该服务免费时才适用。
- 若所选 Qwen3 支持 `/no_think`，可在 `--local MODEL ROOT_URL` 后添加 `--qwen-no-think`。该选项默认关闭，开启后向系统消息追加这条提示。服务可能忽略它，仍要核实上下文、输出和超时限额。
- `inspect` 返回 `sha256` 及校验后的 `bundle`。`import` 需要相同文件字节的摘要。CLI 每次导入都会建立一份新预览和新身份。结果不明时先查 `list DB imports`，避免重复导入。
- `list` 每页最多 100 项。`show` 传 UUID 读当前版本，传固定 URL 读指定版本。`duplicate` 会创建新的定义。
- `usage DB RUN_URL` 只读指定检查点，按当前回执计算根任务预算、`spend`、各提供方及模型的 `models`、未决操作 ID 和是否超额。Swift 中使用 `ControlUsage(saved.value)`。`history`、`list` 和交换文件不重复保存这份汇总。`unknownCost` 为真时，`spend.costUSD` 只包括已知部分。模型没有报价时相应的可选金额字段省略。估计令牌包含在保留额度中，不能累加。服务报价与估算各有字段。检查超额与余额并不能替代新的审批。
- `history DB RUN_URL --limit 20` 从指定版本向前读取，返回 `items` 和可选的 `next` URL。继续时把 `next` 作为新的 `RUN_URL`，保留 `--limit 20`。省略 `--limit` 时沿用旧接口，从最新版本开始逐页写出一个完整 JSON 数组。消费重定向文件前应检查命令退出码，失败时输出可能不完整。
- `update` 需要原固定引用，文件内定义 ID 必须与之相同。修改 Agent 时只提交一个 Agent，不带工作流。修改工作流时提交一个工作流及所依赖的 Agent，按 `agentIDs` 顺序追加它们的固定引用并核对内容。
- `convert` 与 `export` 依据文件扩展名选择格式。`--include-outputs` 用于导出运行的产物正文。直接选择某件产物导出时包含该产物。

#### 在第二个合成库中复核示例包

接续开头的示例。下面的命令只创建另一个隔离教学库。它已有一条教学任务，先记下现有任务和工具清单。

```sh
PACKAGE="$LAB/Study/Study.zip"
DB="$LAB/Recipient/LifeOS.sqlite"
"$BIN" control sample "$LAB/Recipient"
"$BIN" control list "$DB" runs
"$BIN" control tools list "$DB"
"$BIN" control inspect "$PACKAGE"
```

核对两位复核员、工作流、工具与产物，仅在确认整包后将上一步的 `sha256` 填入 `FILE_SHA256`。请逐行执行。

```sh
"$BIN" control import "$DB" "$PACKAGE" --confirm "$FILE_SHA256"
"$BIN" control list "$DB" agents
"$BIN" control list "$DB" workflows
"$BIN" control list "$DB" runs
"$BIN" control tools inspect "$DB" "$PACKAGE"
```

此时两位导入的 Agent 应已停用，记忆和白名单为空。新工作流引用新 Agent 身份。历史运行只保存在归档中，工具未安装。确认工具变更计划只包含 `org_example_trial_count` 的 `countOccurrences` 和 `readSelection` 后，若决定安装，再将最后一条命令返回的顶层 `sha256` 填入 `TOOL_SHA256`。同一个文件的导入摘要不能用来批准安装。

```sh
"$BIN" control tools install "$DB" "$PACKAGE" --allow readSelection --confirm "$TOOL_SHA256"
"$BIN" check "$DB"
```

安装后原工作流仍不能直接运行。先为两位 Agent 在接收库内重新选择允许读取的片段，复核后启用。把工作流重新绑定到两个新修订，保存后再请求执行。

多条入边默认按任一命中继续。节点可设置 `requireAllInputs: true` 让条件分支和其他数据输入同时成为必要条件。两种模式均须等待全部前序完成或跳过。失败、暂停、待核对、待审批都不算完成。

### 运行、暂停和对账

运行预览和计划审批摘要绑定此物理数据库文件以及当时展示的配置、版本和范围。即便是从同一个备份恢复的两个副本，也应分别预览。移动到其他卷、复制、替换文件或切换副本后，请丢弃旧摘要。摘要不包含可公开使用的授权，仍要逐项明确授予权限。命令行不接受数据库路径末端的符号链接。

```text
lifeos control request DB WORKFLOW_URL [--id UUID] [INPUT_URL...]
lifeos control preview DB RUN_URL
lifeos control run DB RUN_URL --review SHA256 --read --write
    [--tool AGENT_UUID/TOOL]... [--loopback ROOT_URL]...
    [--gate NODE_UUID] [--recovered] [--interactive-remote] [--stream]
lifeos control pause|cancel|recover DB RUN_URL --confirm
lifeos control reconcile DB RUN_URL CALL_UUID FINGERPRINT performed|not-sent PROOF_FILE
```

1. 从 `sample` 或 `request` 的 JSON 获取 `ref`。用 `preview` 审阅输入、模型、预算、工具目录修订、必需和可选的主体授权、已产出的内容和下一关口。
2. 把本次审阅的 `sha256` 交给 `--review`。逐个添加核准的 `--tool`。每个本机 HTTP 根地址都要明确指定 `--loopback`。恢复副本要求 `--recovered`。远程执行必须连接交互终端，逐个查看实际外发内容并输入对应指纹。禁止将标准输出自动管道到批准端。
3. `run` 返回新的 `ref` 和 `value`。先判断 `value.state`。若遇到人工关口，基于返回的最新 `ref` 重新预览，再用当前 `gate.id` 和新摘要调用 `run`。不得追加已经结束且不再提供的工具授权。`--stream` 把增量 JSON 行送到标准错误，最终记录在标准输出。
4. CLI 每次调用都是独立宿主。`pause` 和 `recover` 针对指定的运行中检查点执行中断恢复。`cancel` 尝试取消可停止的任务。已经产生不明外发时，要逐项核实 `CALL_UUID` 与 `FINGERPRINT`，再提供实际核查凭据。核查记录请单独保管，移除密钥及无关个人信息。

### 模型发现与调度

```text
lifeos control models list apple|source
lifeos control models list lmStudio|compatible ENDPOINT [--confirm SHA256]
lifeos control schedule create DB WORKFLOW_URL NAME once UTC_MS [INPUT_URL...]
lifeos control schedule create DB WORKFLOW_URL NAME every NEXT_MS PERIOD_MS coalesce|skip [INPUT_URL...]
lifeos control schedule create DB WORKFLOW_URL NAME edits INPUT_URL...
lifeos control schedule create DB WORKFLOW_URL NAME network [INPUT_URL...]
lifeos control schedule tick DB RULE_URL [--network-restored]
lifeos control schedule watch DB RULE_URL SECONDS
lifeos control schedule review DB RULE_URL
lifeos control schedule auto DB RULE_URL SECONDS COUNT --review SHA256 --read --write
    [--tool AGENT_UUID/TOOL]... [--recovered]
lifeos control schedule retire DB RULE_URL --confirm
```

HTTP 发现先显示匿名 GET 请求计划。核对提供方和根地址，第二次才带 `--confirm`。`schedule tick` 只检查一次。`watch` 在前台定期轮询，触发后返回待批记录。`review` 预览合格的离线时间规则，`auto` 使用相同规则、摘要、期限和次数运行，产生的每条记录占一行。`watch` 不负责探测实际网络连接。网络事件用 `tick --network-restored` 明确传入。规则推进后需用 `list DB schedules` 取得新的固定版本。

`schedule auto` 的许可在系统休眠后失效。macOS 命令行通过 IOKit 接收电源事件，无需图形登录。自动许可还会比较持续时钟和休眠时暂停的时钟，累计差值达到 100 毫秒即撤销。唤醒后先检查最新规则和运行记录，需要自动执行时重新预览并授权。

### 工具与知识库

```text
lifeos control tools list DB
lifeos control tools inspect DB FILE [--tool NAME]
lifeos control tools versions DB NAME
lifeos control tools export DB NAME NEW_FILE
lifeos control tools install DB FILE [--tool NAME] [--allow CAPABILITY --confirm SHA256]
lifeos control tools enable DB NAME [--allow CAPABILITY --confirm SHA256]
lifeos control tools rollback DB NAME VERSION [--allow CAPABILITY --confirm SHA256]
lifeos control tools disable|uninstall DB NAME [--confirm SHA256]
lifeos control tools call DB NAME ARGUMENTS_JSON PIN... [--read --confirm SHA256]
lifeos control tools mcp DB --tool NAME [--tool NAME]... PIN...
    [--calls N] [--bytes N] [--seconds N] [--read --confirm SHA256]
lifeos control knowledge list DB
lifeos control knowledge local DB DIRECTORY NAME SPACE [OPTIONS]
lifeos control knowledge github DB OWNER REPO REF NAME SPACE [--subdirectory SUBFOLDER] [OPTIONS]
lifeos control knowledge sync DB BINDING_PIN [--folder DIRECTORY] [OPTIONS]
lifeos control knowledge detach DB BINDING_PIN [--confirm SHA256]
```

`tools` 的变更和使用命令先省略批准参数，核对 `preview` 后重发同样的参数并附上授权。`ARGUMENTS_JSON` 为普通 JSON 文件，使用输入序号。`mcp` 只有获批后才从标准输入接收逐行 JSON-RPC。多扩展包用 `--tool` 选择一项。安装、启用、回退所需能力以 `preview.required` 为准。

`knowledge` 的 `SPACE` 支持 `study`、`work`、`personal`、`restricted`。导入私密空间不授予 Agent 读取权。`OPTIONS` 预览时可加 `--text`，提交用 `--select 1,3 --confirm SHA256`。公开 GitHub 要先核对网络范围，再加 `--github SHA256`。联网摘要与文件提交摘要各有用途。本地 `sync` 每次重新指定 `--folder`。完整交互见[工具与资料库命令示例](Toolbox.md)。

### 整库命令与兼容入口

```text
lifeos --help
lifeos --version
lifeos sample NEW_DIRECTORY
lifeos check LIBRARY.sqlite
lifeos repair-index LIBRARY.sqlite NEW_RECOVERY_DIRECTORY
lifeos export LIBRARY.sqlite NEW_ARCHIVE_DIRECTORY
lifeos restore ARCHIVE_DIRECTORY NEW_LIBRARY.sqlite
lifeos compose NEW_LIBRARY.sqlite FULL_ARCHIVE [FULL_ARCHIVE ...]
lifeos routes LIBRARY.sqlite LIFEOS_URL
lifeos reference LIFEOS_URL
lifeos benchmark OBJECT_COUNT [NEW_DIRECTORY]
lifeos profile-migration SYNTHETIC_COPY.sqlite
lifeos crash-test
lifeos mcp-sample
```

整库 `export`、`restore` 和 `compose` 使用原有资料包协议。`check` 是只读检查。`repair-index` 会写入并建立恢复点。性能、迁移、崩溃和 MCP 样例只在独立测试资料上运行。更多说明见[存储](Storage.md)、[独立校验器](Verifier.md)和[旧版证据复核](Agent.md)。

## 错误处理速查

一般命令以退出码 0 和结果表示调用完成。失败时检查退出码和标准错误上的 `LifeOS:` 错误码。检查命令可能输出有问题的报告并以 1 退出。MCP 帧中另有协议级错误。不要仅凭退出码判断业务状态，也不要把包含预览、增量或产物的终端记录上传到公开仓库。

| 类别 | 重点错误 | 宿主处理 |
| --- | --- | --- |
| 定义与范围 | `invalidDefinition`、`invalidGraph`、`invalidLoop`、`invalidMapping`、`invalidScope`、`invalidRun` | 检查版本、角色、节点类型、入边、循环边界、输入次序及同库固定引用 |
| 审批 | `approvalRequired`、`stalePreview`、`expired`、`changed`、`revoked`、`declined`、`toolDenied` | 读取真实状态，丢弃旧票据。人为拒绝后停止。重新启用、换模型或变更目录必须另行核对 |
| 并发与预算 | `busy`、`blocked`、`duplicate`、`conflict`、`repeatedRequest`、`budgetExceeded` | 用原请求 ID 查既有记录，检查版本和剩余额度。禁止自动分配新预算绕过上限 |
| 连接与核查 | `rateLimited`、`timedOut`、`reconciliationRequired`、`wrongReceipt` | 结合 `ModelError.kind`、`retryMS`、`unsettled` 和服务记录决定等待、对账或暂停 |
| 数据与清单 | `LibraryError`、`ExchangeError`、`KnowledgeError`、`ToolboxError`、`invalidExchange`、`unsupportedVersion` | 拒绝损坏、敏感、未知或超限的输入。保留可核对原件，关闭已失效会话，不在失败后改用更宽权限 |
| 持久化与取消 | `persistence`、`unavailable`、`CancellationError` | 检查本库最新固定版本，先查历史和回执再决定是否有下一步。后台事件、进程退出和取消都可能使等待中的响应失效 |

上层宿主不得把用户资料拼入错误码。发布和日志处理沿用[安全边界](Security.md)。开发自测应使用隔离的合成资料和明确的网络选项。

## 示例实测范围

2026-12-29 在 Debian 13 x86_64、Swift 6.2.3、Python 3.12.14 环境，用独立 SwiftPM 包构建并运行 `study-host`。输入均为新建的合成资料，运行模式为 `source`，零模型调用、零外发。这里的验证不覆盖 macOS 界面、Apple 模型或 LM Studio 推理。

| 检查 | 本次观察 |
| --- | --- |
| 拆分审批和恢复 | 两次获批执行完成 5 步，保留 21 个检查点。两次原文核对、一次工具、一次人工审批、一次整理各留下回执。重建调度器后未重复调用工具 |
| 拒绝审批 | 在伪终端按顺序输入 `yes`、`yes`、`no`，任务取消，保留先前三条回执，没有整理结果或 ZIP。非交互隐式批准、复用目录、覆盖输出和未知扩展名均被拒绝 |
| 历史与交换 | [宿主验收记录](../Reports/Control/SDK/Result.json)显示 8 条命令成功、5 次拒绝符合预期、3 项 CLI 联调通过。独立 Python 校验器读取 ZIP 并确认另四种带产物的格式内容一致 |
| 跨版本分页 | Swift 宿主分 2 页读完 21 条。另用支持分页的 CLI 依次指定 1、12、1,000 条，分别取得 1、12、8 条，内容与原 CLI 的完整数组逐一相同。用最早的固定引用读取不带 `--limit` 的历史仍取得完整数组。页长 0 和 1,001 均被拒绝 |
| 跨库导入 | [导入记录](../Reports/Control/SDK/Import.json)显示 19 条命令成功、5 次拒绝符合预期。两个 Agent 取得新身份并停用，未增加活动运行。错误文件摘要、把文件摘要用于安装、漏授只读能力均被拒绝。单独同意安装后，两个 Agent 和工作流的定义仍与安装前一致 |

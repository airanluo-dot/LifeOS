# Agent 工具与本地知识库 SDK · 0.3.0

这两个入口位于 Swift 包 `LifeAgent`。宿主持有 `Library`，第三方只交付一张数据清单。工具运行在获批的固定片段上。绑定资料库是所有者先预览、再提交的独立导入动作。模型和 MCP 客户端都没有选择目录、配置登录、安装工具、提交资料或替人同意的入口。

## 跑一遍独立样例

1. 使用隔离测试库。将 [合成笔记](../Examples/Toolbox/MatchLines/notes.md) 保存到一个只存合成资料的目录，或用文件导入直接选它。在世界树中找到正文，把该版本加入收集栏。
2. 安装 [提取匹配行](../Examples/Toolbox/MatchLines/tool.json)，只允许 `readSelection`。给测试 Agent 分配 `org_example_match_lines`，再给工具节点选该 Agent 和这一个工具。
3. 输入参数 `{"index":1,"query":"周三"}`。核对这一步所选的第 1 项确实是该笔记版本，然后明确批准。若只选了其中一句话，只有这句话参与匹配。
4. 对整件笔记执行时，结果的 `matches` 应包含两句提到周三的话。未命中行不回传。报告中的证据引用可以返回原版本。停用工具后，旧会话无权继续。卸载不删除笔记、旧运行或产物。
5. 用 `swift test --filter ToolboxTests` 复核清单、授权、MCP、撤销、版本冲突和离线恢复。用 `swift test --filter ToolboxKnowledgeTests` 复核知识库。完整回归和平台边界见文末。

## 在原生控制中心复核

按 ⌥⌘3 进入控制中心。每个窗口的预览只属于打开它的物理资料库。切换窗格或关闭窗口会取消尚未完成的读取、作废待确认的外发请求和预览。已经提交的资料可以从历史版本核对。

- 在“工具”里按 ⌥⌘I 或点“安装工具…”，选择 JSON 清单、单工具包或完整控制包。一个包内有多个扩展时，先选要安装的那一个。展开查看实际操作、结果上限、大小写设置、输入输出格式和原清单。勾选允许的能力后再安装。工具栏显示当前进程的打开会话数和进行中请求。修改目录会使旧的工具会话失效。点“启用…”需再次逐项批准。已安装的扩展可以导出清单、回退到资料库保留的旧版或卸载。
- 在知识来源页按 ⌥⌘K 或点“本机文件夹…”，输入显示名称并选定空间，再通过系统面板选择文件夹。可选已有的 Git 工作副本。选私密空间后，资料仍无法交给智能体。每次检查变更需重新选取目录，不保存访问书签。
- 在同一页点“GitHub 公开仓库…”，填写所有者、仓库、分支或提交及可选子目录。下一页显示请求范围、目的主机和本地保存位置。选择“取消”时没有请求发出。点“批准本次读取”后才会读取公开仓库，不能自动转到私有仓库、登录或上传本地资料。请求失败、服务限流或预览过期时，重新核对并批准。
- 预览默认只勾选新增文档。可以按状态筛选，打开“复核…”查看纯文本。对变更项点“对照…”，左侧显示原来的固定版本，右侧显示待导入内容。如果两份内容确属同一文档，点“选作新版本”。原生文本视图支持查找和复制。底部汇总包括筛选后不可见的选中项。
- 点“导入所选资料”后可以打开每件实际保存的固定版本或打开文件夹。点“检查变更…”继续同步。解除绑定后，外部文件、已保存版本、原始引用与此前另行批准的访问权仍保留。需要撤销访问时请另行停止运行、停用工具或调整资料访问范围。

## 从命令行自动化

使用本版编译产物，运行 `lifeos control tools help` 或 `lifeos control knowledge help` 查看完整语法。以下命令均从仓库根目录运行。请用新的私密临时目录练习，避免把个人材料、授权范围、命令历史和终端输出写到仓库或公用日志。

```sh
swift build --product lifeos
BIN="$(swift build --show-bin-path)/lifeos"
LAB="$(mktemp -d)"
"$BIN" control sample "$LAB/Demo"
DB="$LAB/Demo/LifeOS.sqlite"
mkdir "$LAB/Notes"
cp Examples/Toolbox/MatchLines/notes.md "$LAB/Notes/"
TOOL=Examples/Toolbox/MatchLines/tool.json
"$BIN" control tools list "$DB"
"$BIN" control tools inspect "$DB" "$TOOL"
```

最后一条命令返回安装预览。核对 `action`、`library`、`recovered`、`preview.required`、操作和原始清单 SHA-256。把顶层 `sha256` 保存到 `INSTALL`。它包含物理资料库、目录固定版本、操作和参数。摘要用于核对人已审阅的内容，本身不授予读权。仅由受信任的本地宿主传入授权参数。不能让模型、资料正文、扩展或 MCP 客户端控制进程参数或自动批准。

如果 `action` 为 `tools.enableRequired`，表示完全相同的版本已安装并停用。请按 `preview.nextCommand` 提示单独预览 `tools enable DB NAME`，把 `DB` 替换为本库路径。核对能力后使用这次启用预览的新摘要。重新安装同版清单不能激活工具，安装摘要也不能用于启用。

```sh
"$BIN" control tools install "$DB" "$TOOL" --allow readSelection --confirm "$INSTALL"
"$BIN" control knowledge local "$DB" "$LAB/Notes" Lessons study --text
```

核对 `preview.files`、`texts` 和 `preview.suggested`。将该预览的顶层 `sha256` 存到 `IMPORT`。`--text` 只供所有者本地核对，默认只返回相对路径、大小、摘要与匹配结果。`--select` 明确列出本次授权写入的文件序号，多个序号用逗号分隔。到这一步仍未给任何工具授权。

```sh
"$BIN" control knowledge local "$DB" "$LAB/Notes" Lessons study --select 1 --confirm "$IMPORT"
"$BIN" control knowledge list "$DB"
```

将成功回执 `records[0]` 的完整链接保存到 `PIN`，`binding.ref` 保存到 `BINDING`。它们都带固定版本。检查变更和解除绑定都用当前绑定的固定版本。下例先打印工具调用预览。

```sh
printf '%s\n' '{"index":1,"query":"周三"}' > "$LAB/query.json"
"$BIN" control tools call "$DB" org_example_match_lines "$LAB/query.json" "$PIN"
```

核对工具版本、参数、输入顺序及配额，将专属于这次调用的摘要保存到 `CALL`，然后执行。

```sh
"$BIN" control tools call "$DB" org_example_match_lines "$LAB/query.json" "$PIN" --read --confirm "$CALL"
"$BIN" control knowledge sync "$DB" "$BINDING" --folder "$LAB/Notes" --text
```

调用回执 `result` 是给模型的受限结果。`references` 仅供宿主证据回跳。`bytes` 和 `digest` 对应受限结果的 JSON 编码。同步时仍要以新预览的 `sha256` 和明确序号调用 `--select 1,3 --confirm …`。即使预览后有人替换了文件、改变了目录顺序或推进了绑定版本，旧确认也不能批准新内容。相同确认与序号会使用同一命令 ID，避免两个并行进程重复创建记录。重试前可以先通过 `list` 和资料历史确认先前结果。

| 任务 | 操作与授权 |
| --- | --- |
| 查看工具及历史 | `tools list DB` 返回目录，`tools versions DB NAME` 返回当前版本及可供回退的清单。`tools export DB NAME NEW_FILE` 按扩展名导出清单或单工具包并拒绝覆盖现有文件 |
| 启用或回退 | `tools enable DB NAME` 或 `tools rollback DB NAME VERSION` 先预览。复核后重复命令并带上所有必需的 `--allow CAPABILITY` 及 `--confirm SHA256` |
| 停用或卸载 | `tools disable DB NAME` 或 `tools uninstall DB NAME` 先预览，再加 `--confirm SHA256`。内置工具只能停用 |
| 公开 GitHub | `knowledge github DB OWNER REPO REF NAME study --subdirectory Docs` 只展示联网范围。核对后重复命令，添加 `--github SHA256` 批准此次 GET 读取。此时返回文件预览。提交时重复原命令和 `--github` 确认，再加 `--select 1,2 --confirm FILE_PREVIEW_SHA256`。提交前会再读一次，提交哈希、内容、序号范围或基线不匹配即中止 |
| 更新已绑定仓库 | `knowledge sync DB BINDING_PIN` 先展示目标，后续带 `--github` 和文件审批，流程与首次绑定相同 |
| 解除绑定 | `knowledge detach DB BINDING_PIN` 先预览，再加 `--confirm SHA256`。不会删除已导入的资料。重新绑定会使用新预览和新命令 ID，同样的文件可以再次明确选为独立副本 |

### 交换单独的工具与随包扩展

在工具页选择“导出清单…”中的格式，或使用 `tools export DB NAME NEW_FILE`。扩展名为 `.json` 时保留安装所用的清单原始字节。选 `.yaml`、`.md`、`.csv` 或 `.zip` 时，生成只含该工具声明的标准 `org.lifeos.control` 包。这些格式也可以通过 `control convert` 相互转换。

工具页的“安装工具…”与 `tools inspect DB FILE` 可读取原始 JSON 或这五类完整控制包。包中的内置工具仅用于核对，不进入安装候选。多扩展包返回 `tools.choose`，请用 `tools inspect DB FILE --tool NAME` 再次复核所需工具。确认安装时同样带上 `--tool NAME`。摘要同时覆盖所选工具、原始包的全部字节和当前目录版本。提取过程不创建 Agent、工作流、历史记录或授权。

Swift 客户端可用 `try ToolExchange.encode(tool, as: .zip)` 导出单工具包，再用 `try ToolExchange.candidates(data, as: .zip)` 提取。在选中的候选项上调用 `manifest()` 取回原始清单，接入下方安装流程。

### 连接真实获准资料库的本机 MCP 管道

```sh
"$BIN" control tools mcp "$DB" --tool org_example_match_lines "$PIN" --calls 8 --bytes 65536 --seconds 90
```

先以本地宿主身份复核完整输入、工具和预算，把摘要保存到 `SESSION`。可重复 `--tool NAME` 指定多个工具。只有明确批准后，标准输入才切换为受限 MCP 管道。

```sh
"$BIN" control tools mcp "$DB" --tool org_example_match_lines "$PIN" \
  --calls 8 --bytes 65536 --seconds 90 --read --confirm "$SESSION"
```

程序按行接受 JSON-RPC。先发以下新版发现请求，之后用获准的固定 `ref` 调用，参数使用 `query` 和 `ref`。不要把供模型使用的 `index` 传给原始 MCP 请求。

```json
{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
```

两套协议和错误码见 [Tools.md](Tools.md)。工具管道串行处理，一次只有一行在执行。需要并发在途取消时用下文的 Swift actor 接口。CLI 关闭输入、会话过期或进程退出时释放访问权。其他窗口或进程修改目录后，旧会话下次核对时会关闭。即使后来还原了旧清单，原授权也不会恢复。连接真实资料时只读打开库，CLI 不自动额外写入运行记录。需要保留执行历史和消费额度的工作应使用控制中心调度器。`mcp-sample` 仍只开放隔离合成资料。

## 开发一张声明式清单

扩展使用 UTF-8 JSON，最大 16 KiB。字段名、大小写和类型严格匹配。不接受额外字段、重名键、尾逗号、`null` 占位符、浮点版本、脚本、命令、URL、环境变量或扩展自带的提示词。原始清单按字节保留。修改发布过的清单须增加版本号。

| 字段 | v1 约束 |
| --- | --- |
| `format`、`api`、`schema` | 分别固定为 `org.lifeos.tool`、整数 1、整数 1。未来不兼容的主版本拒绝安装 |
| `version` | 发布版正整数，最大 1,000,000。同 ID 同版本要求相同原始字节 |
| `id` | 3 至 64 个 ASCII 字节，小写字母开头，后续可用小写字母、数字和下划线。`lifeos_` 为内置保留前缀。建议包含自己的组织名 |
| `name` | 非空显示名，最多 160 个 UTF-8 字节。拒绝控制、换行和格式化控制字符。显示名不传入模型 |
| `capabilities` | 本版第三方模板均要求精确的 `["readSelection"]`。安装同意不授予任何资料 |
| `operation` | 下面三种宿主内置运算之一。输入输出 JSON Schema 和面向模型的说明由宿主生成 |
| `caseSensitive` | `matchingLines` 和 `countOccurrences` 必填布尔值。其他模板省略 |
| `maxResults` | `matchingLines` 和 `headings` 必填 1 至 32 的整数。其他模板省略 |

| operation | 工具节点参数 | 成功结果在 `status` 和 `index` 之外的字段 |
| --- | --- | --- |
| `matchingLines` | `{"index":1,"query":"周三"}` | `matches` 为命中行，`truncated` 表示超过行数上限。用字面量匹配 |
| `headings` | `{"index":1}` | `matches` 为 Markdown ATX 标题形式的行，`truncated` 指示截断。识别最多 3 个缩进空格和 1 至 6 个井号，不完整解析 Markdown |
| `countOccurrences` | `{"index":1,"query":"周三"}` | `count` 为不重叠匹配次数。无正文、路径、标题 |

所有模板都只读取一个获批片段或整件的正文，最多 32,768 个 UTF-8 字节。扩展的查询词必填且非空，最多 512 个 UTF-8 字节。没有读取整个目录、访问凭据、网络、系统执行、回传原件或写入的能力。若需新增一种资料类型及原生字段映射，另见 [LifeExtensions 数据扩展](Extensions.md)。两类清单互相独立。

## 受信宿主的目录与调用

下例函数需要由 UI 或本地可信命令完成预览后调用。宿主从界面取得授权集合、实际主体、目的、模型和时间预算，不能把扩展清单自报的权限或客户端提供的引用直接当作批准。生产工作流使用控制中心共享的调度器，它承担整个运行的预算、逐次授权和回执。

```swift
import Foundation
import LifeAgent
import LifeCore

func installAfterReview(
    _ manifest: Data, approvals: Set<ToolCapability>, registry: ToolRegistry
) async throws -> ToolDefinition {
    let candidate = try ToolDefinition.decode(manifest)
    guard !candidate.isBuiltin else { throw ToolboxError.permissionDenied }
    _ = try await registry.negotiate(manifest, allowing: approvals)
    return try await registry.install(manifest, approving: approvals)
}

func queryAfterReview(
    registry: ToolRegistry, pins: [Reference], approved: ToolDefinition
) async throws -> ToolResult {
    let json = Data(#"{"index":1,"query":"周三"}"#.utf8)
    try approved.validateArguments(json, inputCount: pins.count)
    let session = try await registry.open(
        inputs: pins, tools: [approved.id], maxCalls: 1, maxBytes: 131_072,
        validFor: 60, expected: [approved]
    )
    do {
        let result = try await session.invoke(name: approved.id, arguments: json)
        await session.revoke()
        return result
    } catch {
        await session.revoke()
        throw error
    }
}
```

- 用 `ToolRegistry(library: library)` 管理当前物理库。用 `catalog()` 取内置及已安装工具，包括停用项。`ToolDefinition.manifest()` 导出扩展的原始字节。内置清单只用于核对，禁止覆盖系统工具。
- `snapshotCatalog()` 在同一次目录读取中返回 `ref` 和 `tools`。`checkpoint()` 仅取目录固定版本。目录尚未创建时为 `nil`。仍可能调用工具的工作流把记录版本加入 `CommitConstraints.current`，首用时改用 `absent: [registry.catalogRef.object]`。目录变化使相关的旧批准失效。工具管理界面把原始快照传给变更方法的 `reviewed:` 参数，跨物理副本或目录过期时拒绝提交。
- `ControlTicket.tools` 只含仍可调用的工具。已完成且不会被循环再次访问的工具不需要重新授权。后续无工具步骤时 `catalogRevision` 为空。原始清单保留在 `run.value.toolBindings`，重新审批时不能替换仍可能执行的工具清单。即使工具被停用，既有回执和证据都可以复核。
- `open` 只保留明确点名且启用的工具。`expected` 必须是本次请求允许的那组准确版本，包含安装代次。传入 `reviewed` 可以同时约束目录版本和物理副本。已打开的会话在每次请求前后都检查创建时的目录固定版本。输入限定同库 1 至 64 个互异的固定引用。权限还要与 Agent 空间、节点分配和工具能力取交集。打开资料库、选择目录或恢复旧档案都不会新建会话。
- `runtime()` 的 `openSessions` 和 `activeRequests` 是当前宿主的瞬时计数。`await session.usage` 含正在执行的工具名、剩余次数、总响应字节余额、到期时间和关闭状态。历史以持久运行记录为准。
- `await session.revoke()` 停止单次会话。`await registry.revokeAll()` 撤销该目录实例当前所有会话及正在申请的旧会话。使用 `disable(id)` 可持久停用一个工具，重新 `enable(id, approving: grants)` 需重新批准。禁止撤权后切换工具绕过拒绝。
- 管理工具请使用“停用”或“卸载”。如果误把整个工具登记记录放入回收站，请先恢复该记录。永久清空后库内会保留擦除标记，原库无法再使用该登记标识，初始内置工具权限也不会复活。请用清空前的备份恢复到单独的资料库，再核对工具和授权。
- `install` 也负责升级。使用 `rollback(id, to: version, approving: grants)` 从同库历史选回已知版本。每次升级、回退、重新启用或安装产生新代次。`uninstall(id)` 将扩展移出可用目录，保留其清单历史和摘要。已安装扩展上限 32 个，单库保留最多 128 个登记 ID，每个 ID 最多 256 个发布版摘要。
- `ToolboxError` 的清单错误包括 `malformedManifest`、`incompatibleAPI`、`versionConflict`、`damagedCatalog`。运行错误包括 `permissionDenied`、`unavailable`、`invalidArguments`、`quotaExceeded`、`timeout`、`revoked`、`changed` 和 `invalidResponse`。并发提交与取消还可能返回 `LibraryError` 或 `CancellationError`。

## 同一套 MCP 的两个边界

[只读 MCP 协议](Tools.md)的两套版本、握手、错误码、撤权、游标、帧大小和配额保持兼容。原 `ScopedToolSession` 独立入口仍只提供六个内置工具。新 `ToolSession.handle(_ frame: Data)` 面向受信宿主管道，`tools/list` 只列出本次获准的内置与声明式工具，每项都有 `inputSchema`、`outputSchema` 和只读注解。扩展调用使用 `ref` 传入同一授权集内的固定 `lifeos://` 引用。普通客户端只收本次明确授权的投影。

查询结束后，调用器在同一笔 LifeCore 读取事务里复核结果涉及的固定引用，以及通过注册表开立会话时的目录版本或初始未登记状态。任何一条相关权限已失效都不能交出这份结果。无关且不可见的输入仍按原协议隐藏。

模型的 `ToolSession.invoke` 由宿主组装 JSON-RPC 帧，复用同一个受限 MCP 执行器。只给模型 `ToolDefinition.modelTool` 和成功响应中的 `ToolResult.text`。不要将 `handle`、`Library`、`ToolResult.references`、目录清单或授权对象传给模型。面向模型的参数及结果按以下规则投影。

| 工具 | 参数和输出 |
| --- | --- |
| `lifeos_locate` | `index` 从 1 起按本步输入顺序。返回 `index`、`kind` 和 `status`，不自动跳到新版本 |
| `lifeos_read` | 与定位相同，另含 `text`。指定片段时只含引文 |
| `lifeos_search` | `query` 允许空字符串。可选 `kind`、`limit`、`page`。仅搜索已选文字。同时获准使用 `lifeos_read` 时才附预览文字及 `textTruncated` |
| `lifeos_neighbors` | `index` 和可选的 `direction`。要求关系及两端均获准。结果用 `index` 标识关系，`fromIndex`、`toIndex` 保留原方向 |
| `lifeos_explore` | 起点 `index`。可选 `targetIndex`、`direction`、`kinds`、`depth`、`limit` 和 `page`。检查 `status`、`depthBoundary`、`hops` 及可选的 `path` |
| `lifeos_evidence` | `index` 和可选的 `budget`。根来源、共同来源、循环、证据缺口及反证均返回批准序号。核验事实状态保持 `unverified` |

模型的 `nextPage` 只在同一会话内有效，继续查询时将它作为 `page` 并重复其余参数。不得用 URL、UUID、旧会话游标或自定义范围替代输入序号。`ToolResult.references` 保留本次来源和命中的固定引用。`bytes` 与 `digest` 对应返回给模型的 JSON 文字。线上的 MCP 响应还包括协议封装，按完整响应扣除字节额度。两套调用都需要检查上限和失权，不能自动给模型扩大范围。

导入的关系名或核验标签可能包含自由文本。模型只会收到宿主认识的关系类型和核验状态。未知关系以 `other` 表示，未知核验状态以 `unverified` 表示。此规则同样适用于多跳路径中的每一条关系。受信 MCP 客户端在明确获批的范围内仍可取得原始标签。

## 绑定及更新知识库

```swift
import Foundation
import LifeAgent
import LifeCore

func stageFolder(_ directory: URL, in knowledge: KnowledgeBase) async throws -> KnowledgePreview {
    try await knowledge.preview(
        directory: directory, name: "课程资料", space: .study
    )
}

func stageRemote(in knowledge: KnowledgeBase, approval: @escaping ModelAuthorization) async throws -> KnowledgePreview {
    let source = try GitHubSource(owner: "fixture", repository: "study",
                                  ref: "codex/review", subdirectory: "Docs")
    return try await knowledge.preview(
        github: source, name: "课程资料", space: .study, authorize: approval
    )
}

func confirm(_ preview: KnowledgePreview, selected: Set<UUID>, in knowledge: KnowledgeBase) async throws -> KnowledgeSync {
    try await knowledge.commit(preview, selected: selected)
}
```

用 `KnowledgeBase(library: library)` 建立本次会话的服务，传给上面的函数。示例中的远端名称是合成占位值。导入与同步需要逐次确认。选择本地目录时要明确挑选用户愿意预览的目录。可直接使用本机 GitHub 工作副本，隐藏的 `.git` 不参与。重新同步需在系统面板重选目录。用户可在项目外部保留任何未导入的文件和提交历史。

1. `bindings()` 列出当前库内有效的逻辑绑定。更新时把上次载入的 `binding.ref` 作为 `updating:`，复用原来的名称、空间和远端配置。换来源或换空间时另建绑定。
2. 预览冻结实际文件内容，列出 `items`、`skipped`、可选的 `commitSHA` 和过期时间。每个文件显示相对路径、字节数、正文、建议对应的旧版本和匹配依据。默认集合 `suggested` 只含 `new`。用户自行取舍。
3. `duplicate` 表示字节重复，明确选择后建立独立对象。`changed` 必须由人对照 `previous` 后勾选。只有路径相似时标为 `pathCandidate`。路径不成为永久身份。可使用下方显式键让重命名后仍能提出旧对象候选。`unchanged` 不产生新版本。`missing` 保留库内旧件。`conflict` 不允许覆盖，请先核对外部文件、资料库编辑与授权，再重新预览。想同时保留冲突双方时，可以在另一目录独立导入副本。
4. `commit` 要求同一 `Library` 实例和预览中的具体勾选 ID。10 分钟后或调用 `preview.revoke()` 后需重新申请。选中的数据、目录结构、原件和绑定在同一事务提交。基线冲突整批回滚。重复提交同一有效请求和相同选择返回原回执。预览后外部文件再改动也不会改变已展示的内容。
5. 从 `KnowledgeSync.records` 取得本次写入的具体版本。从 `binding.folder` 打开世界树的绑定目录。在超级时间线上可按入库记录时间查看。从正文选择片段并加入收集栏后，仍需另行批准给 Agent。目录、绑定和文件路径都不授予 Agent 读取权。
6. `detach(binding.ref)` 只解除逻辑绑定并写入历史，保留库内资料和外部仓库。旧预览因版本变化失效。不会向目录写回文件、执行 Git、提交或推送。
7. 需要统一撤销时，宿主应保留同一物理库的 `KnowledgeBase` 实例。`close()` 同步撤销它发出的预览和后续读取许可。唤醒或重新打开资料库后创建新实例，重新取得用户确认。应用在暂停、休眠和最后一个窗口关闭时还会取消在途读取。关闭单个窗格只取消本窗格的操作。
8. `latestEnrollment(named:)` 返回同名绑定的最近修订，包括已解除的绑定。新建绑定的命令行摘要包含这项基线。即使内容完全相同，解除后也要再次审阅。其他工具的启停不会改变这项文件确认。

**可选外部键**。JSON 顶层对象可用 `"lifeosID":"7C4FE522-0A71-48C4-97D4-732026349A75"`。Markdown 可在文件开头的两行 `---` 之间放一个顶格的 `lifeosID: 7C4FE522-0A71-48C4-97D4-732026349A75`。这里只读取这一行，不运行 YAML 构造器。键只在当前绑定内标识文档。缺键时不靠相似度自动改写身份。重复、冲突或格式无效的键会阻止覆盖。JSON 内部记录/字段仍使用 [OpenFormats](Formats.md) 的显式键规则，旧的固定引用始终指向原版本。

### 文件和网络范围

- 支持 UTF-8 Markdown、MD 与 JSON，要求原生解析器能完整建立定位表。每件最多 1 MiB，每次最多 16 MiB。最多 256 个文档、256 个库内目录，包含绑定根目录。相对路径最多 16 段、2,048 个 UTF-8 字节。目录扫描最多检查 16,384 个条目。拒绝越界路径、符号链接、硬链接、特殊文件、别名和包，跳过隐藏条目。实际文件读取通过已打开的父目录逐层解析，读前读后检查文件状态。
- 远程只支持 GitHub.com 公开仓库。审批须展示精确 owner、repository、ref、子目录和目的地 `api.github.com`。只发只读 GET，先把 ref 固定到提交，再读树和入选文件对应的 blob，不发本地正文、认证令牌或系统书签。分支可用斜线分段，最多 8 段。子目录只在宿主按 UTF-8 原始字节筛选，不拼入网络路径。显示相同但编码不同的 Git 目录必须分别授权。宿主逐次复核授权，拒绝重定向、截断的树、对象 ID 或长度不匹配的响应。请求都通过 [模型网络隔离层](Providers.md) 的仓库专用操作。
- 提交描述与单个 blob 的 JSON 各限 2 MiB，递归树 JSON 限 8 MiB、16,384 项。未认证的 GitHub API 有服务端限流。限流、断网、超限或权限过期时不提交半份结果。大库或私有仓库可选择本机已检出的资料子目录。不会自动读取 SSH、Git、GitHub CLI 或 Keychain 的登录信息。
- 收到的 SHA 与大小用于检查同一批响应是否关联到预定对象。保存原件时使用 LifeCore 的 SHA-256。这里不验证 Git 提交签名、仓库所有权或资料真实性。请在预览中自行核对外部文本是否包含不应保存的内容。

## 持久化与迁移

| 记录 | 版本、定位和兼容性 |
| --- | --- |
| `org.lifeos.tool-registry` | schema 1，私密。稳定对象 ID 由当前库 UUID 与命名空间生成，避免两个初装命令创建两份目录。每次更改追加版本，正文可读，`Content.payload` 保留受限清单、版本摘要、状态和代次。安装/升级时 `original` 留存原清单。恢复历史不恢复会话，分叉或合并产生新库 UUID 后需重新安装。 |
| `org.lifeos.knowledge` | schema 1，私密。正文保留来源类别和数量，payload 存相对目录、文档键、内容摘要和可选公开 GitHub 坐标。所有库依赖在 `content.links`，先是目录，接着是文档。登记引用固定在加入绑定时的版本，后续更新比较实时对象与上次导入的内容摘要。所有权移交或归档恢复后仍须重新选目录或批准网络。 |
| `folder`、`text` | 沿用现有对象、不可变修订、文本锚点、原件与搜索索引。保留相对来源路径和可选提交 SHA。每次获准更新追加版本。移动现有资料不会被下次同步自动纠正。 |

无需增加 SQLite 表或更改 `lifeos://`、资料包 v1。遇到未知主版本，停止解释专用结构，保留可读正文、原件和历史，后续迁移必须追加兼容版本。导出完整资料库会保留历史清单与相对来源信息，应按私密文件保管。共同来源限制、隔离、回收站和受限范围复核均使用既有 [安全边界](Security.md)。

## 可重复验收

```sh
swift test --filter 'Toolbox|ScopedToolsTests'
swift test -c release --filter 'Toolbox|ScopedToolsTests'
swift build --product lifeos
python3 Tools/test_mcp.py "$(swift build --show-bin-path)/lifeos"
python3 Tools/test_control_resources.py "$(swift build --show-bin-path)/lifeos"
swift test --filter 'ControlResourcesTests|ControlResourceSuspensionTests'
```

默认测试使用隔离库和合成资料，不访问公网。覆盖两个 MCP 版本、模型序号投影、工具安装及撤权、跨进程版本冲突、重复请求、源文件更改、历史证据、图形视图共用的资料投影、完整资料包恢复及分叉。CLI 测试在首次运行前和人工审批期间分别停用工具，检查仍需用到该工具的旧确认失效，以及已完成的工具始终只保留一张回执。

如果已安装 Python MCP SDK，可用 `python3 Tools/test_control_resources.py "$(swift build --show-bin-path)/lifeos" --sdk` 增测真实命令行和第三方客户端握手、三项工具发现、分页、阅读与独立扩展调用。

GitHub 单元测试使用合成响应。若允许访问 `api.github.com`，可单独执行下列命令。该选项明确批准两次只读访问，分别用于预览和提交前复核。每次读取公开仓库 `airanluo-dot/LifeOS` 的基线提交 `e6625a1b3826fa2f9e945ec2cec53d6cd95c7f41`、目录树和 `Examples/Extensions/Reading` 的两个合成 JSON 文件。脚本先核对主机、范围和两个已知 SHA-256，随后在临时库逐件用 `lifeos_read` 复核正文，最后解除绑定。不会发送令牌或本地正文。网络受限或 GitHub 限流时该项可能无法完成。

```sh
python3 Tools/test_control_resources.py "$(swift build --show-bin-path)/lifeos" --public-github
```

### 0.3.0 开发实测记录

2026-12-29 在 Debian 13 x86_64、Swift 6.2.3、Python 3.12.14 上用 Debug 命令行程序执行本机隔离验收。此次构建的 `lifeos` SHA-256 为 `95b57b2c3862b3b0ce53b1433e0bb586e2695fe0a63095741e09e6a75b6ac053`。后续构建的指纹会变化。

| 范围 | 实际操作与结果 |
| --- | --- |
| 本机隔离库 | `--sdk` 运行 85 条成功命令和 39 条预期拒绝。拒绝必须以受控错误退出。另经独立标准输入输出管道发送 4 帧 MCP，确认未选资料不可读、选中资料可读、另一进程停用工具后旧会话返回 1001。没有访问外部资料源。 |
| 运行恢复 | 搜索执行前停用再启用，旧摘要失效。搜索完成后在人工关口再次停用，预览中的可用工具为空，历史工具清单仍在，额外申请旧工具遭拒。只批准关口即可完成，原工具回执保持不变，尝试次数为 1。 |
| 解绑与工具启用 | 用相同文件连续解除并重新绑定两次，旧摘要失效，两次产生不同的请求 ID 和新对象。工具变更不影响文件摘要。停用的同版工具提示单独启用，旧安装摘要不能代替启用许可。 |
| 开放格式 | 真实安装、升级、回退和卸载示例扩展。原始 JSON 按字节保留，YAML、Markdown、CSV、ZIP 导出后能提取相同清单。多扩展包需要显式选项，包中其他内容改变后旧批准失效。 |
| 第三方 MCP 客户端 | Python SDK 1.29.0 协商 `2025-11-25`。另在独立目录用 SDK 2.4.1 调用同一脚本的 `verify_sdk`，协商 `2026-07-28`。两者都发现 3 项获准工具，完成两页搜索、正文读取和示例扩展调用，得到两行匹配。 |

此前在同一环境用另一份开发构建单独运行 `--public-github`，11 条命令成功。该二进制的 SHA-256 为 `d38c23be7e2f5d726e5043b9b714052d17763fa9abbe879a15dd2d5c84fcc907`。分别批准预览和提交前复核，两次均从同一公开提交读取目录树和两个合成文件。检查原始字节和导入后 `lifeos_read` 的正文摘要，再解除绑定，绑定列表为空。上表对应的新构建仅做离线测试，未再次访问 GitHub。

公开样例的 `article.json` SHA-256 为 `577065cc871ca40bd5449a7a70ab92d489d843392241a1b332f7fef3e90279fe`，`manifest.json` 为 `9e33ef76d6fbba7d222b37f2dd4716265f5020e0ee8c0c47834577a55342b760`。可用以下命令从本地 Git 基线核对。

```sh
for file in article.json manifest.json; do
    git show "e6625a1b3826fa2f9e945ec2cec53d6cd95c7f41:Examples/Extensions/Reading/$file" | shasum -a 256
done
```

以上记录只覆盖工具、资料库和调度器的命令行联调。macOS 图形界面、系统授权窗口、XPC 网络隔离和 Keychain 需在 Mac 上另行验收。公开样例只验证无凭据的读取，未测试私有仓库登录、任何写入或推送。

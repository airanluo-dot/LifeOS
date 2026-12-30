# LifeOS 0.3.0 模型与连接

## 选择模型

在智能体控制中心新建智能体，或编辑已有智能体。在「模型」中选择一种方式。保存会写入智能体的新版本。更换模型后请重新查看工作流和本次请求，旧任务的回执仍记录原模型。

| 方式 | 需要配置 | 执行位置 |
| --- | --- | --- |
| 逐字核对原文 | 无 | 宿主按已有规则核对，不调用语言模型 |
| Apple 基础模型 | 在系统设置开启 Apple 智能并等待模型可用 | 本机 Foundation Models 的默认设备模型 |
| LM Studio | 在开发者面板启动本机服务，加载模型，设置服务根地址，发现并选择模型 ID | 仅字面回环地址 |
| OpenAI 兼容服务 | 指定可信服务的根地址和完整模型 ID，需要时单独保存密钥 | 字面回环或 HTTPS 服务 |

1. LM Studio 的常用根地址是 `http://127.0.0.1:1234/v1`。IPv6 回环可用 `[::1]`。不要填写完整的 `/chat/completions`，也不要把密钥放进地址、角色、任务或资料。只信任已自行核对的服务和端口。回环服务也可能代用户转发到云端。
2. 发现模型时只向确认的根地址追加 `/models` 并执行 GET。此请求不含资料。若当前资料库副本、提供方和根地址已绑定密钥，服务会收到该密钥。选择结果或手动填写模型 ID。没有自动选中、自动切换或静默重试。
3. 分别选择任务结果和模型支持的响应方式。任务结果可以是证据报告、Markdown 文档或 JSON 对象。原文核对只生成证据报告。模型响应方式中的「JSON Schema」要求服务支持严格模式，「JSON 对象」要求输出对象，「按提示词」只发送结构说明，适合不能同时接受工具和约束语法的服务。三种响应方式都要通过任务结果的校验。
4. 核对上下文、最大输出、超时和单价，按需要允许使用回环或远程服务。只开启准备使用的工具。工具输入、授权空间、记忆、可使用的固定版本及预算会在执行时再次检查。远程发送前需确认具体目的地与本次请求内容。
5. 保存后在工作流中使用该智能体。任务控制中心会显示验证后的引用、模型调用回执和用量。流式预览只用于观察进度，完整输出通过验证后才可生成报告。检查结论时请打开其固定来源。

若使用支持该指令的 Qwen3，可在模型设置中勾选 `请求 Qwen3 跳过推理`。它向系统消息末尾添加可审核的 `/no_think`，默认关闭，更换服务或模型后重置。模型可能忽略提示，仍要配置足够的输出上限和超时。命令行创建合成示例时可在 `--local MODEL ROOT_URL` 后附加 `--qwen-no-think`。不要对任意模型自动加上该指令。

## 任务结果怎么选

| 结果 | 适用例子 | 校验与使用边界 |
| --- | --- | --- |
| 证据报告 `evidence` | 核对「先试两周」是否表示长期承诺 | 至少一份获准的原始证据。结论须给出有效编号，宿主才能连接到固定版本 |
| Markdown 文档 `markdown` | 根据前一步结果起草下周的复习计划 | 允许没有原始资料。正文供人复核，不产生已验证的引用 |
| JSON 对象 `json` | 输出 `{"title":"复习计划","days":14}`，供下游映射字段 | 允许没有原始资料。根节点必须是对象，数组和纯文本会被拒绝 |

文档任务仍需要明确填写角色和任务。每一轮的资料原文、编号、映射值和工具结果都在待核对请求内，模型按数据处理这些内容。不要把密钥或不希望外发的文字放进任何字段。普通文档中的数字或脚注不代表来源核对成功。模型生成的内部地址不会取得资料权限。

### 让下游步骤稳定读取 JSON 字段

需要把指定字段交给下一步时，在上游智能体选择 JSON 对象，声明必填字段名。例如，资料摘录员只声明 `excerpt`，任务要求「逐字复制获准资料全文到 excerpt 字段」。当资料为「周三晚复习」时，期望对象为 `{"excerpt":"周三晚复习"}`。下游用 `jsonField` 选择 `excerpt` 就能取到字符串。传递的文字不会扩大下游智能体的原文读取权限。

- 每个对象可声明 1 到 16 个不同字段。字段名区分大小写，首位为 ASCII 字母或下划线，后续可含数字，最长 64 个字符。
- 声明后只接受这些字段，所有值都必须是字符串。多余字段、缺少字段、重复键、数字、数组、`null` 和嵌套对象均会导致整份结果被拒绝。已声明字段的内容仍须当作不可信数据处理。
- HTTP 服务的最终内容直接返回该对象。JSON Schema 模式同时向模型发送完整的必填字段和类型约束。Apple 设备模型在 `DeviceDocument.document` 内编码相同对象。两者都在完整对象通过验证后按声明顺序显示字段值。未完成的片段、字段名、工具参数和推理内容不会作为字段预览显示。
- 字段名留空时沿用通用 JSON 文档模式。可以返回数字或数组等字段值，字段名由任务决定。后续步骤依赖固定键时，应先声明这些键，以便在产生输出时发现不匹配。

## 本机工具往返验收

只使用已有[合成模型夹具](Agent.md)中的 Qwen3-4B-Q4_K_M.gguf 和 llama.cpp b7348。权重 SHA-256 应为 `7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5`。此入口不下载、不启动模型，也不读取已有资料库。以下示例在单独的终端启动服务，测试后按 Control-C 停止。

```sh
llama-server --model /absolute/path/Qwen3-4B-Q4_K_M.gguf \
  --alias lifeos-qwen3-4b --host 127.0.0.1 --port 1235 --no-webui \
  --ctx-size 8192 --parallel 1 --threads 2 --threads-batch 2 --threads-http 1 \
  --seed 123 --temp 0 --jinja --reasoning-budget 0 \
  --chat-template-kwargs '{"enable_thinking":false}'
```

确认服务在本机监听后，从仓库根目录单独执行。

```sh
LIFEOS_TEST_MODEL_GATEWAY=1 swift test --filter ProviderLiveTests
```

测试在新的临时合成库中仅许可第 75–80 秒的第二处「先试两周」。先发现指定模型，发送只含该段和 `lifeos_read` 描述的第一轮请求。模型提出读取建议后，由宿主在调用额度为 1 的 MCP 会话内执行，核对版本后撤销会话。第二轮只接收原始片段及工具返回的文字。测试要求模型引用原始序号 1，返回试行期限，并检查实际流式文字、独立回执和两轮令牌用量。

### 实测记录

2026-12-29，在 Debian 13 x86_64 的独立 SwiftPM 合成测试副本中使用 Swift 6.2.3、Intel Xeon Platinum 8573C、两条模型计算线程和上述固定权重，服务仅监听 127.0.0.1。第一次在默认 120 秒内未能完成，测试于 120.784 秒收到 `outcomeUnknown`，没有自动重发。服务端确认已取消任务并释放计算位置后，将该慢机测试的单次超时改为 600 秒，重新发起独立测试。

| 操作 | 实测输入令牌 | 实测输出令牌 | 实际结果 |
| --- | ---: | ---: | --- |
| 模型提议 | 407 | 21 | `lifeos_read {"index":1}` |
| 宿主执行 | — | — | 仅返回已授权片段，核对固定引用后撤销会话 |
| 带引用结论 | 247 | 18 | 试行期限为两周 [1] |

第二次测试通过，用时 195.728 秒，包含模型发现和两轮请求。首轮推理复用了上次取消前的提示缓存。未配置单价，服务未返回费用。该次运行验证的是本机 OpenAI 兼容协议、流式解析和只读工具调用，使用 llama.cpp 服务。LM Studio 应用、Apple 设备模型、XPC、真实云端计费和 macOS 图形交互需分别验收。模型输出只对合成片段负责。

## Apple 设备模型单独验收

在 macOS 27、Apple Silicon、Xcode 27 与已启用 Apple 智能的设备上，按[合成模型入口](Agent.md)确认本机模型可用。测试不读取现有资料库，也不需要打开网络服务。

```sh
LIFEOS_TEST_APPLE_GATEWAY=1 swift test --filter ProviderAppleLiveTests
```

测试在独立临时库中创建一句「The trial lasts 14 days.」。模型先提出一次 `lifeos_read` 建议，宿主用仅允许此项的 MCP 会话读取后立即撤销，再要求模型引用该项。随后两次无原始资料的任务分别生成 Markdown 标题和含整数 `days` 的 JSON 对象。每次调用检查本机目的地、令牌计数和输出类型。没有显式启用，或设备模型不可用时，测试被跳过。跳过不表示设备推理通过。

## Swift 接口

`ModelGateway` 只负责发现和执行单次模型操作。应用的调度器负责冻结来源、检查撤权、预留预算、询问用户并写入审计。以下例子接收已经过投影的请求，并把不可修改的预览对象交给宿主进行审批与发送前复查。

```swift
import LifeAgent

func runRound(
    profile: ModelProfile, request: ModelRequest,
    approveAndReserve: (PreparedModelRequest) async throws -> Void,
    checkDelivery: @Sendable (PreparedModelRequest) async throws -> Void,
    stream: @escaping ModelStream
) async throws -> ModelReply {
    let gateway = ModelGateway()
    let preview = try gateway.prepare(profile: profile, request: request)
    try await approveAndReserve(preview)
    return try await gateway.perform(preview) {
        try await checkDelivery(preview)
    } stream: { text in
        stream(text)
    }
}
```

- `ModelRequest` 带有单次操作 UUID。`format` 默认 `.evidence`。`jsonKeys` 默认空数组，仅 `.json` 可声明非空键列表，如 `ModelRequest(role: "摘录员", task: "逐字复制全文到 excerpt", inputs: inputs, format: .json, jsonKeys: ["excerpt"])`。`inputs` 只含从 1 开始的连续编号、类型和获准文字，最多 64 项。宿主在本地保管 `Reference` 对照表。任务说明、工具声明和上一轮结果同样会进入请求。
- `PreparedModelRequest` 不能由外部文件解码。`destination` 对应实际目的地，`payload` 是发送的原始 JSON 字节。头部中的 Bearer 密钥由隔离服务单独附加。调用时应将 `id`、目的地、载荷摘要、授权范围和预算绑定到同一张回执。
- `discover(profile:authorize:)` 返回模型 ID。`setCredential(_:for:)` 将当前服务的密钥保存在钥匙串，传 `nil` 删除。`hasCredential(for:)` 仅返回存在状态。`verifyIsolation()` 检查内嵌服务，不读取钥匙串，也不发 HTTP 请求。
- `ModelReply` 只会返回一类内容，即通过校验的 `findings`、文档正文 `document` 或待审批的 `toolCalls`。工具建议只含名称和 JSON 参数。宿主须验证已安装工具、参数模式、授权和调用额度，再由 `ToolSession.invoke(name:arguments:)` 执行，并将经过投影的文字放入下一次 `ModelRequest.toolResults`。每轮生成新的操作 ID 和审批体。最后一轮不提供工具。详见[工具系统](Toolbox.md)。
- 引用报告的 JSON 形如 `{"findings":[{"statement":"原话只提及试行两周","citations":[1]}]}`。声明不能包含链接、引用标记或多行文字。主张、记忆和既有报告不可充当原始证据。回执仅含操作 ID、请求摘要和响应摘要。网络事件、推理字段与密钥不进入回执。
- 未指定 `jsonKeys` 时，HTTP 文档响应的 `message.content` 使用单一字符串字段。例如，Markdown 的内容为 `{"document":"## 下周计划\n\n先复核目标"}`，通用 JSON 对象的内容为 `{"document":"{\"days\":14}"}`。`ModelReply.document` 直接返回内层正文，后一例为 `{"days":14}`。指定 `jsonKeys` 时，`ModelReply.document` 保留已校验的完整对象原文。两种文档必须非空，正文和响应内容分别限制为 131,072 个 UTF-8 字节。JSON 对象最多 16 层、512 个键，拒绝重复键、尾随逗号和伪造的 `lifeos:` 地址。解码后的键和值也要检查。
- Apple 设备模型使用 Foundation Models 的类型化报告或文档。`toolCalls` 数组只能为空或提出一个只读工具，此时报告附空数组，文档附空字符串。设备会话本身不持有可执行工具。宿主侧仍需单独核验、授权和执行。
- `OrderedModelStream` 为每个运行建立一个主线程消费者，保持各并行任务的片段顺序。关闭运行时调用 `cancel()` 丢弃待显示片段。正常结束时 `await finish()` 等待最后一个片段。设备超时或取消后，迟到的输出不会进入下一次运行。

## 上下文、费用和中断

默认上下文 8,192，最大输出 768，温度 0，超时 120 秒。准备请求时按完整载荷字节数另加 128 个输入令牌预留模板开销，设备模型另加 512。再加最大输出后必须在配置的上下文以内。设备模型还检查实际分词和系统上下文大小。超过限制会停止，应缩小资料范围、减小请求或在核实服务能力后调整配置。不会悄悄截断输入或删除工具。

服务返回正数 `usage.prompt_tokens` 与 `usage.completion_tokens` 时记录实测值。没有用量或非空内容的计数值为零时，按每 3 字节约 1 个令牌向上取整并标明估算，输出估算受上限限制。已报告的累计用量和费用不能在同一流内倒退。若有 `usage.cost_usd`，显示服务报告的美元金额。否则按输入和输出每百万令牌的单价分别计算，缺少任一单价时费用未知。只有确认本机服务不计费时才应填写两个零。预算预留依据配置单价，服务端的最终账单仍需向供应商核对。

服务的金额和令牌计数是两项独立证据。计数完整时，预算按实测令牌和服务报价或单价估算结算。计数不完整时，保留完整令牌预留，费用取预留和可用金额的较高值。服务可能在响应时才报告更高的价格。运行超额时保留回执、停止提交该步产物，并在下一次发送前重新检查全局额度。用户拒绝或经核实未发送的请求不会占用预算。

| 观察到的情况 | 如何处理 |
| --- | --- |
| 未建立连接，确认没有发出正文 | 显示离线。检查服务是否在运行，核对地址与网络 |
| HTTP 429 或生成开始前的明确限流事件 | 保留 `Retry-After` 秒数或 HTTP 日期，也接受 `retry-after-ms`，不足一秒向上取整。设备端使用系统重置时间。最长记录七天 |
| 已发出推理请求后，连接断开、应用取消、超时、流提前损坏、收到 HTTP 408、409 或 5xx | 外部结果可能不明。先查服务日志和账单，再决定如何处理，避免重复执行 |
| 有完整结束信号但结论、工具或文档格式不符合约定 | 拒绝接收产物。核对所选模型、响应方式、工具能力或任务要求 |

若服务已明确报告有效费用但答案未通过校验，仍保留该笔服务端报告费用，不生成产物，也不把未知的 token 数写成已测量值。未实际授权发送的请求不记为外部收费；已发出但结果不明的请求仍需核对。

发送使用 `Idempotency-Key`，但兼容服务未必支持幂等。服务端可能已经完成仍未返回回执的请求。请勿仅凭控制中心没有显示正文就推断请求未发生。

## 隔离和凭据

应用主进程无网络权限。`LifeOSNetwork.xpc` 使用独立沙盒，仅有传出连接权限，无资料库文件权限。双方在通信前检查实际嵌入二进制的签名要求。开发包临时签名可能随构建变化，钥匙串可能再次请求授权。服务缺失、签名不匹配或中断均会停止请求。

密钥按本机资料库副本、模型提供方和服务根地址共同绑定。副本凭据标识来自本机书架，不来自可导入的资料库 UUID。正常重开保留标识；同一路径换入恢复副本或另一物理文件时重新生成，旧书架缺乏物理标识时也会要求重新绑定。资料库内部的本机标记不进入可移植资料包，书架同时核对物理文件标识。不要在应用打开时直接覆盖 SQLite 文件。主机名统一小写，末尾单个斜线被移除。不同路径或端口单独存储。仅三项都相同的智能体共用密钥。备份恢复为新副本、切换提供方或首次使用旧版未分库的配置时，需重新绑定。密钥不会随智能体、工作流、资料库或回执一起导出。

密钥更改立即作用于钥匙串，取消编辑或删除智能体不会撤回更改。切换资料库前可在原地址删除密钥。如怀疑泄漏，另在服务端撤销。应用从本机书架传入 `ModelGateway(credentialScope:)`。默认 `ModelGateway()` 匿名。独立 CLI 和 SwiftPM 测试只能匿名连接，不会读取或请求应用钥匙串。

macOS 向字面回环地址请求时禁用连接代理。Linux 命令行使用 libcurl。如果环境已经配置代理，请同时将 `127.0.0.1,::1` 加入 `no_proxy` 与 `NO_PROXY` 的例外列表。检测到回环地址可能经环境代理转发时，客户端会在发送前拒绝请求。

服务不跟随重定向，不保存 cookie，不提供任意 HTTP 接口。聊天和模型列表最多接收 2 MiB。GitHub 公共知识源只允许独立的匿名 GET 访问 `api.github.com` 下的提交、树和 blob，单次最多 8 MiB。参考 [Apple Foundation Models](https://developer.apple.com/documentation/foundationmodels)、[Apple 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)、[macOS 钥匙串](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) 和 [LM Studio OpenAI 兼容接口](https://lmstudio.ai/docs/developer/openai-compat)。

### 开发者单独验证钥匙串

仅在 Apple Silicon、macOS 27、Xcode 27 和已解锁的可写测试登录钥匙串中显式执行。

```sh
LIFEOS_TEST_EPHEMERAL_KEYCHAIN=1 ./script/test-keychain.sh
```

脚本和临时程序都会检查开关，且不接受参数。临时程序只编入隔离服务使用的钥匙串实现、数据类型和测试逻辑。测试禁用交互式提示，使用随机副本 UUID、随机 `.invalid` 根地址和一次性随机值。不编入 HTTP 客户端，不打开资料库，也不打印密钥或账号。随机账号中任何一项已存在就停止。测试分别更改副本、提供方和根路径，核对四个条目互不覆盖，再验证替换和撤销。无论成功或抛错，都尝试删除并复查所有本次写入的条目，恢复原交互策略，清除临时程序。未确认清理成功时测试失败。

这一步验证真实钥匙串的读写与隔离。主应用沙盒、服务签名和 XPC 通信另由 `NetworkIsolationUITests` 验收。没有 macOS 条件时，Linux 上的内存校验和语法检查不能代替上述两项。

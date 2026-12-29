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
2. 发现模型时只向确认的根地址追加 `/models` 并执行 GET。此请求不含资料，若当前地址绑定了密钥，服务会收到密钥。选择结果或手动填写模型 ID。没有自动选中、自动切换或静默重试。
3. 选择输出方式。「JSON Schema」要求服务支持严格模式。「JSON 对象」要求输出对象。「按提示词」只发送结构说明，适合不能同时接受工具和约束语法的服务。三者都需要符合相同的引用结构。若响应不合格，当前调用失败，需人工核对后才可重新执行。
4. 核对上下文、最大输出、超时和单价，按需要允许使用回环或远程服务。只开启准备使用的工具。工具输入、授权空间、记忆、可使用的固定版本及预算会在执行时再次检查。远程发送前需确认具体目的地与本次请求内容。
5. 保存后在工作流中使用该智能体。任务控制中心会显示验证后的引用、模型调用回执和用量。流式预览只用于观察进度，完整输出通过验证后才可生成报告。检查结论时请打开其固定来源。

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

- `ModelRequest` 带有单次操作 UUID。`inputs` 只含从 1 开始的连续编号、类型和获准文字。每次至少需要一个原始证据，最多 64 项。宿主在本地保管 `Reference` 对照表。任务说明、工具声明和上一轮结果同样会进入请求。
- `PreparedModelRequest` 不能由外部文件解码。`destination` 对应实际目的地，`payload` 是发送的原始 JSON 字节。头部中的 Bearer 密钥由隔离服务单独附加。调用时应将 `id`、目的地、载荷摘要、授权范围和预算绑定到同一张回执。
- `discover(profile:authorize:)` 返回模型 ID。`setCredential(_:for:)` 将当前服务的密钥保存在钥匙串，传 `nil` 删除。`hasCredential(for:)` 仅返回存在状态。`verifyIsolation()` 检查内嵌服务，不读取钥匙串，也不发 HTTP 请求。
- `ModelReply` 包含通过验证的 `findings` 或待审批的 `toolCalls`。工具建议只含名称和 JSON 参数。宿主须验证已安装工具、参数模式、授权和调用额度，再由 `ToolSession.invoke(name:arguments:)` 执行，并将经过投影的文字放入下一次 `ModelRequest.toolResults`。每轮生成新的操作 ID 和审批体。最后一轮不提供工具。详见[工具系统](Toolbox.md)。
- 引用报告的 JSON 形如 `{"findings":[{"statement":"原话只提及试行两周","citations":[1]}]}`。声明不能包含链接、引用标记或多行文字。主张、记忆和既有报告不可充当原始证据。回执仅含操作 ID、请求摘要和响应摘要。网络事件、推理字段与密钥不进入回执。

## 上下文、费用和中断

默认上下文 8,192，最大输出 768，温度 0，超时 120 秒。准备请求时按完整载荷字节数另加 128 个输入令牌预留模板开销，设备模型另加 512。再加最大输出后必须在配置的上下文以内。设备模型还检查实际分词和系统上下文大小。超过限制会停止，应缩小资料范围、减小请求或在核实服务能力后调整配置。不会悄悄截断输入或删除工具。

服务返回 `usage.prompt_tokens` 与 `usage.completion_tokens` 时记录实测值。缺失时按每 3 字节约 1 个令牌向上取整并标明估算，输出估算受上限限制。若有 `usage.cost_usd`，显示服务报告的美元金额。否则按输入和输出每百万令牌的单价分别计算，缺少任一单价时费用未知。只有确认本机服务不计费时才应填写两个零。预算预留依据配置单价，服务端的最终账单仍需向供应商核对。

未建立连接显示离线。明确拒绝、重定向和 HTTP 429 分别报告，限流支持 `Retry-After` 秒数及 HTTP 日期。发送后如连接中断、流未完整结束、超时、取消或收到 5xx，请先核对外部操作结果。发送使用 `Idempotency-Key`，但兼容服务未必支持幂等。重新运行前应核查服务日志与账单。

## 隔离和凭据

应用主进程无网络权限。`LifeOSNetwork.xpc` 使用独立沙盒，仅有传出连接权限，无资料库文件权限。双方在通信前检查实际嵌入二进制的签名要求。开发包临时签名可能随构建变化，钥匙串可能再次请求授权。服务缺失、签名不匹配或中断均会停止请求。

密钥按服务根地址绑定，主机名统一小写，末尾单个斜线被移除。不同路径或端口单独存储。同一服务根地址下的智能体共享同一把密钥。密钥更改立即作用于钥匙串，取消编辑或删除智能体不会撤回更改。可在同一地址删除密钥。如怀疑泄漏，另在服务端撤销。CLI 和 SwiftPM 测试只能匿名连接，不能使用应用钥匙串。

macOS 向字面回环地址请求时禁用连接代理。Linux 命令行使用 libcurl。如果环境已经配置代理，请同时将 `127.0.0.1,::1` 加入 `no_proxy` 与 `NO_PROXY` 的例外列表。检测到回环地址可能经环境代理转发时，客户端会在发送前拒绝请求。

服务不跟随重定向，不保存 cookie，不提供任意 HTTP 接口。聊天和模型列表最多接收 2 MiB。GitHub 公共知识源只允许独立的匿名 GET 访问 `api.github.com` 下的提交、树和 blob，单次最多 8 MiB。参考 [Apple Foundation Models](https://developer.apple.com/documentation/foundationmodels)、[Apple 签名要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)、[macOS 钥匙串](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains) 和 [LM Studio OpenAI 兼容接口](https://lmstudio.ai/docs/developer/openai-compat)。

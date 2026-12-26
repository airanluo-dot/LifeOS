# LifeAgent · 本地证据复核

## 用户现在可以做什么

用同一个选择集固定资料版本，查看要交给本地复核的文本，然后选择只读这些文本并生成一份本地草稿。没有勾选两项授权、请求外发、输入已隔离或超过预算时，任务会停止。报告里的编号按选择顺序生成。选择第二次出现的同一句话，引用会指向第二个时间段。报告中可核查的发现也有独立文本片段。

“原文核对”用中文、英文词语和精确文本做有限的对照，标出时间、试行、长期、否定、变化和缺口。它无法判断两句是否指同一件事，也无法证明事实。可选的 Apple 设备端模型生成另一组单独标出的判断。模型不可用、输出不合规或超时会留下失败或取消记录，不切换到其他服务。模型内容需由人核对。

应用内复核只在运行中的宿主执行。退出后没有后台代理继续处理。宿主可以通过 Swift API 管理有依赖的多任务复核、定时与资料变更提醒、外部操作回执。当前没有云端发送、支付、系统设置变更、MCP 服务或可安装模型代码。批处理、提醒和外部操作日志尚无专用图形界面。

## 一次授权的生命周期

```swift
import LifeAgent
import LifeCore

// 在受信宿主中准备。生产界面应先按 .selection 展示投影、用途和预算。
let engine = ReviewEngine(library: library)
let ticket = try await engine.prepare(inputs: pinnedReferences)

// 用户看完 ticket.inputs、modelName、maxBytes、expires 后明确授予两项操作。
let result = try await engine.approve(ticket, read: true, draft: true, send: false)
let draft = result.artifact
let sources = draft.content.links
```

需要取消时，在同一个实例调用 `try await engine.revoke(ticket.id)`。选择设备模型用 `ReviewEngine(library: library, model: AppleReviewModel())`。它只在 macOS 并可导入 FoundationModels 时编译。每次复核使用新的 `LanguageModelSession`，使用 [SystemLanguageModel.default](https://developer.apple.com/documentation/foundationmodels/systemlanguagemodel) 和[结构化生成](https://developer.apple.com/documentation/foundationmodels/generating-swift-data-structures-with-guided-generation)，不提供工具或之前的对话。

| 边界 | 必须满足的条件 | 失败行为 |
| --- | --- | --- |
| 请求 | 同库、已固定版本、1 至 64 条不重复引用。有效期默认 600 秒，上限 3600 秒 | 拒绝动态、跨库或重复引用 |
| 审批 | 同一个宿主实例、同一票据、一次使用。必须允许读取和写草稿，拒绝发送 | 失效后不能继续使用，恢复资料库不给新授权 |
| 数据 | 只允许 `Access.selection` 的准确引用。当前和历史的受限空间、隔离、删除及来源限制均生效 | 不透露不可见内容。取消或失败时不发布产物 |
| 模型 | 只有有序编号、类型和正文或片段引文。不携带库句柄、其他片段、标题、原件、凭据、工具或本机路径 | 提供商错误转成有限错误码，正文不写入运行日志 |
| 预算 | 以输入文本 UTF-8 字节计，通用上限 131072，设备模型上限 4096。设备模型另有编码后提示和上下文限制 | 超额直接失败，不截取部分文本假装全部完成 |
| 结果 | 逐项校验引用编号、数量、长度、重复、控制字符和伪造链接。仅引用主张或逐字复述主张不能当作模型核验结果 | 未通过时丢弃整份输出，不启动工具 |
| 发布 | 复核记录、草稿、运行结束版本一起提交。写事务末尾再验证每条输入及内存授权 | 任意一项失败，整批回滚。写入最终检查后无法通过撤权撤销已提交结果 |

等待模型时使用连续时钟和墙上时间检查到期。撤权会取消任务，并拒绝迟到的输出。无法强制收回已经交给提供商的字节。未配合取消的模型可能在其内部运行至返回。受信的随应用构建的 Swift 适配器和宿主处在同一进程，接口约束不能替代操作系统隔离。禁止通过该协议加载第三方代码。

## 数据与重放

- `run` 保留请求、批准、输入核对及结束版本。字段含任务版本、模型、范围、输入数量、字节上限、实际字节、读写外发决策、状态及必要的失败码。未测到的令牌或费用为 `unknown`。这里的外发次数为零，因为本地复核没有发送工具。
- `review` 保存正文、按顺序固定的来源和模型生成的 `[ModelFinding]` JSON。没有模型时该数组为空。核对级别为 `source`，事实状态为 `unverified`。保存公开输出，排除隐藏推理和凭据。
- `artifact` 保存可读草稿、相同的固定来源和独立片段。载荷是 `FindingIndex` v1，每项记录片段 UUID、来源类别和从 1 开始的引文编号。编号只用于显示与检索，在该版本的 `content.links` 内解析。用 `FindingIndex.sources(for:in:)` 取得该条发现的引用，每次打开都要重新鉴权。
- 已完成运行的 `links` 先列批准的输入，再列此次复核记录及产物的固定版本。更改旧转录只会触发影响查询。重新核对要取得新票据，并明确选历史版本或最新版本。
- 中断后调用 `pauseInterrupted(_:)` 将单次运行转为暂停，原授权不会延续。处于历史记录中的「批准」是当时的事实，不能用作下一次执行权限。

## 只复核受影响的一条发现

宿主取得原稿及某来源的 `RevisionDifference` 后，用 `FindingIndex.affected(in:by:)` 查直接引用了变更片段的发现。仅重排且锚点、引文未变时不会把每一条都标为待复核。按历史重查和基于新材料复核分别使用以下输入。

```swift
let plan = try await FindingRecheck.preview(findingReference, in: library)
let original = plan.historicalInputs
let proposed = try plan.proposedInputs(confirming: userChoices)
```

`userChoices` 将旧引用映射到用户明确选定的候选引用。改文和歧义没有默认值，不能把片段换成整件。缺失或撤权会阻止生成新方案。返回内容只包括该条发现的证据和发现本身。宿主再次展示实际范围，并用同一套 `prepare` 和 `approve` 请求新授权。历史报告保持原样，只有新草稿会看到确认后的新版本。程序接口的变更预览本身没有授权效力。

## 多任务与回执

`ReviewBatch` 的受信宿主入口接收 1 至 16 个 `ReviewWorker`，每个成员有独立的角色、模型、允许的固定引用和并发上限。最多 32 个 `ReviewStep` 构成无环图。依赖决定执行顺序，不会向后继传递数据。每一步的输入都要预先列出并单独满足授权范围。调度按批次进行，每批至多 4 个步骤，同时遵守各成员在该执行器内的并发限制。

根任务预先检查所有步骤上限之和。在每批开始前扣除各步骤的完整上限。已启动但未成功的步骤也会占用这份预算。实际字节留在对应运行中。父任务版本保留步骤、状态、预算和运行链接。独立分支能在其他分支失败后完成。失败步骤的后继不执行。调用 `stop(id:pause:)` 会先撤销共同授权。重启后，宿主显式调用 `recoverInterrupted(_:)` 核对所有子运行。已完成的步骤不会因父任务尚未来得及更新而重新执行。

`prepareRetry(_:)` 只提交尚未完成的步骤供重新批准，并用剩余预算限制新任务的总字节数。旧任务的版本检查阻止两个窗口分别花掉同一份余额。重试会产生新任务并保留原任务。宿主尚无后台常驻、远程配额或供应商计费。

`ReviewSchedule` 提供前台提醒接口。用 `register(inputs:trigger:maxBytes:)` 保存规则，`arm(_:)` 激活用户核对过的确切版本，宿主在计时、唤醒或资料变化时调用 `poll(atMS:)`。时间用 UTC 毫秒间隔，错过多个周期时选择跳过或合并为一条申请。编辑提醒只监视用户选定的整件来源，拒绝把片段扩为整件。它忽略运行和产物，对非用户写入停止处理。每次触发只创建待审批记录，必须由用户核对实际版本并明确批准。推进游标和创建申请在同一事务内完成，两个窗口不能重复消费。调用 `disarm()` 停用规则并撤销待处理申请。退出或恢复后需重新激活，先处理旧的未结束任务。尚未在 Mac 界面注册计时器或系统唤醒服务。

`EffectJournal` 只处理受信宿主的操作预留与回执。操作指纹绑定请求 ID、主体、用途、工具、目标、输入版本、字段、载荷摘要与长度。审计保存指纹，不存目标路径、正文或原始回执。审批后任何目标、内容、范围或工具变化都需要重新授权。预留写入后即进入 `reconciling`。即便这时崩溃，也只能凭核实后的匹配回执结算，不能无条件重发。该组件本身不发送内容，也不会自行验证远端回执的真实性。正式接入外部服务前还需完成凭据隔离、传输授权、目的地验证、服务端幂等约定及真实回执校验。

## 复测

普通测试不联网。模型测试单独选择，默认跳过。

```bash
swift test --filter LifeAgentTests
swift test -c release --filter LifeAgentTests
```

使用 macOS 27、Apple Silicon、Xcode 27 与已可用的 Apple Intelligence 设备模型时运行以下测试。系统模型变化可能影响结论或措辞，需查看输出并人工核对。

```bash
./script/model-review.sh --apple
```

在 Linux 或其他已配置 Swift 和 SQLite 的开发主机上，可使用测试专用的 [llama.cpp b7348](https://github.com/ggml-org/llama.cpp/releases/tag/b7348) 与 [Qwen3-4B Q4_K_M](https://huggingface.co/Qwen/Qwen3-4B-GGUF/tree/bc640142c66e1fdd12af0bd68f40445458f3869b)。仅使用自行核实过的可执行文件，保留同一版本的配套动态库。权重及可执行文件不随仓库分发，脚本不自动下载。传入的路径必须是绝对路径。

```bash
./script/model-review.sh /path/to/llama-completion /path/to/Qwen3-4B-Q4_K_M.gguf
```

- 模型文件 SHA-256 为 `7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5`。本次使用的 Ubuntu x64 压缩包 SHA-256 为 `49068268746f11c6da2678986900b3900e0f3aae224720f7f9112857f46b9fdf`。
- 2026-12-26，Debian 13 x86_64、Swift 6.2.3、AMD EPYC 9V74 云主机、CPU 两线程、种子 123、温度 0。使用库中的合成录音、PDF 和待核主张。模型单独给出「先试两周」对应第一项、「周三晚复习」对应第二项、长期持续时间证据不足并引用两项。测试断言检查模型原始结构化结果，另行检查宿主逐字核对和档案恢复。完整 A–G 的根包实测用时 40.803 秒，含后续周六决定、订正并重排录音转录、关联影响、书签、路径、选择、恢复与原件逐字节核对。时长包含真实模型推理与数据往返，不是 Mac 性能指标。早期 1.5B 模型曾把主张本身作为结论或唯一证据，已加入拒绝和回归测试。
- 真实推理运行在本地 CPU 的测试适配器内，Mac 应用没有嵌入该运行时。此环境没有执行 Apple 系统模型、Mac 图形交互、云端联调或真实外发。合成文本的结果不能外推为通用事实核验准确率。

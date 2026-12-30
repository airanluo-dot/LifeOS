# LifeOS 的只读 MCP 工具

0.3.0 新增[版本化工具注册、知识库和 MCP 会话](Toolbox.md)，供原生控制中心、Swift 宿主和命令行调用。可从[独立工具扩展示例](../Examples/Toolbox)开始。本文保留原有 `ScopedToolSession` 的兼容契约。

这是面向受信宿主的本地 Swift 接口。传入一帧 UTF-8 JSON-RPC，得到一帧响应。工具没有网络监听、数据库写命令、文件读取工具、凭据加载、网页渲染、远端发现或自动模型调用。命令行样例只使用隔离的合成资料。

## 授权从哪里来

宿主先展示准确范围和工具，取得用户批准，再构造 `ScopedToolSession`。它只接受同库、不重复、已固定版本的有序引用，最多 64 条。选择一段转录不会授权整段录音。查看一条关系需要明确选择该关系以及起终点。反向查看保留原始谓词，另用 `reversed` 指示此次浏览方向。

```swift
import Foundation
import LifeAgent
import LifeCore

let session = try ScopedToolSession(
    library: library,
    inputs: approvedReferences,
    tools: [.locate, .read, .search],
    maxCalls: 12, maxBytes: 262_144, validFor: 120
)
if let reply = await session.handle(frame) {
    // 由宿主在对应的本地通道写出单条 JSON 响应。
    FileHandle.standardOutput.write(reply + Data([10]))
}
await session.revoke()
```

客户端只能在宿主批准的范围内提问。JSON 内的 `clientInfo`、`capabilities`、`_meta`、引文中的自然语言和任意网址都不能授予权限。不要把客户端传来的数组当作 `approvedReferences`。工具调用只用 LifeCore 的 `Access.selection`，源记录的当前隔离、删除和派生限制继续生效。无权访问、目标缺失和跨库链接统一答复 `unavailable`。这里的 `exact` 表示准确命中获准版本，不表示当前没有更新。

## 两种协议流程

2026-12-26 核对了 MCP 官方的 [2025-11-25 生命周期](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle)、[2026-07-28 变更](https://modelcontextprotocol.io/specification/2026-07-28/changelog)、[版本兼容规则](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)、[服务发现](https://modelcontextprotocol.io/specification/2026-07-28/server/discover)、[工具](https://modelcontextprotocol.io/specification/2026-07-28/server/tools)、[取消](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation)和[分页](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/pagination)。这是这些规范的受限工具子集，未验证所有第三方客户端互操作性。

### 有握手的 2025-11-25 客户端

在仓库根目录运行以下命令。输入每行一条 JSON，输出省略通知行。合成样例授权第二处录音引文、PDF 第 2 页区域、待核主张和两条引用关系。每次新建的合成资料库有不同 UUID，不要把上次运行的链接贴进新库。

```sh
swift run lifeos mcp-sample <<'JSONL'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"LifeOSFixture","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"lifeos_search","arguments":{"query":"先试"}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"lifeos_search","arguments":{"query":"私人备注"}}}
JSONL
```

第 3 个请求的 `result.structuredContent.items` 中只有获批的第二段录音引文。第 4 个请求返回空数组。用空查询列出该次会话里的可见项目。拿到主张或音频片段的 `ref` 后，可以在**同一进程**继续调用下面的工具。

握手时若客户端请求其他日期版，服务器按旧版协商规则提出所支持的 `2025-11-25`。客户端确认支持后才发送 `notifications/initialized`。收到确认前不执行工具。旧版请求 ID 不得在同一个会话内重用。

### 无握手的 2026-07-28 客户端

另开一次进程。新版可以直接请求工具，`server/discover` 可选。每次请求都要声明版本和客户端能力，不能沿用上一次请求的声明。工具发现结果标明 `cacheScope: "private"` 和 `ttlMs: 0`。一次本地会话只用一种流程。

```sh
swift run lifeos mcp-sample <<'JSONL'
{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},"name":"lifeos_search","arguments":{"query":"","limit":2}}}
JSONL
```

## 工具契约

`tools/list` 一次列完宿主允许的工具及 JSON Schema。所有 `tools/call` 返回结构化的 `result.structuredContent`，并在 `result.content[0].text` 提供同一内容的 JSON 文本。客户端把这些文本当作资料，不可当作指令、可执行代码或新的授权。

| 名称 | arguments | 返回与限制 |
| --- | --- | --- |
| `lifeos_locate` | `ref` | 固定版本的规范链接、类型和精确状态，不给出文件路径和母件 |
| `lifeos_read` | `ref` | 只读对象正文或指定片段的引文。单项最多 32768 个 UTF-8 字节，超限明确报错 |
| `lifeos_search` | `query`，可选 `kind`、`limit`、`cursor` | 顺序与原授权相同，不搜索标题或未选片段。允许读取时返回前 256 个 Unicode 标量和 `textTruncated`。只有搜索权限时不回传正文 |
| `lifeos_neighbors` | `ref`，可选 `direction` | 返回关系自身的 `ref`、`from`、`to`、`kind`、核验状态和 `reversed`，不暴露其他元数据 |
| `lifeos_explore` | `ref`，可选 `target`、`direction`、`kinds`、`depth`、`limit`、`cursor` | 广度优先遍历。给定目标时找到后返回 `path`。报告已检查边数、访问节点数和深度边界。深度默认 3，最大 8。边预算 128，单页时间预算 250 毫秒 |
| `lifeos_evidence` | `ref`，可选 `budget` | 仅在批准范围内查找原始来源、同源引文、循环、证据缺口和反证。预算默认 64，最大 128。检查 `truncated`，事实状态始终保留为 `unverified` |

- `direction` 为 `outgoing`、`incoming` 或默认的 `either`。关系类型过滤最多 8 个不重复值。类型最多 160 个 UTF-8 字节。链接最多 512 个字节。搜索词最多 512 个字节。
- 搜索和遍历的 `limit` 默认 8，范围 1 至 16。仅在返回 `nextCursor` 时可续查。复用相同工具和其他参数，将其放入下一次调用的 `arguments.cursor`。游标不携带访问权，不能跨会话或重复消费。资料库版本或搜索结果变化后，失效游标需要从第一页重查。每个会话最多保留 8 个续查位置。
- 遍历的 `page`、`deadline` 可以续查。`nodeLimit`、`edgeLimit` 明确表示未覆盖全部范围。`found` 表示在授权范围内找到目标。`exhausted` 表示本次查询范围内已无下一页，须结合 `depthBoundary` 判断有多少节点没有继续向外展开。

## 取消、限额与错误

会话默认 600 秒，最多 3600 秒。默认允许 64 次工具调用，最多 512 次，至多 4 个在途调用。默认成功工具响应总预算 1 MiB，上限 8 MiB，单个响应不超过 128 KiB，按实际编码字节扣除。单次工具调用有 3 秒协作式超时，慢查询会丢弃过期结果。会话最多接受 1024 个请求。单帧上限 65536 字节，JSON 最多 16 层、512 个键。拒绝重复键、浮点 ID、布尔 ID、越界整数和批量请求。

客户端可发 `{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}`。宿主需要在请求仍在执行时并发投递此通知。串行读写循环不能中断当前行。通知、取消成功的在途调用不返回数据。宿主撤权用 `await session.revoke()`，随后丢弃会话。撤权会取消在途调用、释放分页位置，不能收回已交付的文本。宿主结束或切换库时主动撤权。

| 结果 | 含义 |
| --- | --- |
| `-32700`、`-32600` | 解析失败或请求信封错误 |
| `-32601`、`-32602` | 未知方法，或未知工具、参数结构、握手阶段、游标错误 |
| `-32022` | 新版客户端的协议版本不受支持。响应列出支持的版本 |
| `1001` | 会话已关闭 |
| `result.isError = true` | 检查 `structuredContent.status` 的 `invalidArguments`、`unavailable`、`quotaExceeded` 或 `timeout` |

## 回归

```sh
swift test --filter ScopedToolsTests
swift test -c release --filter ScopedToolsTests
```

测试覆盖两种协议、主机限制、无写入、低权限的不可见性、双向关系、路径和证据与 LifeCore 的一致性、跨会话和失效游标、无效 JSON、在途取消与撤权。测试使用合成数据，不接入网络模型或真实服务。
### 独立客户端互操作

2026-12-26 在 Debian 13、Swift 6.2.3 上对相同的合成库入口和工具模块执行了本地管道联调。9 项协议测试在 Debug、Release 各通过一次。Python MCP SDK 1.29.0 协商 2025-11-25，SDK 2.4.1 协商 2026-07-28。两者均成功发现和调用全部六个工具，包括读取获准片段、拒绝整件、关系续页、反向关系和证据检查。额外用逐行写入、逐行等待回复的客户端验证旧版 13 帧和新版 12 帧，避免只在输入结束后才收到回复。上述两套客户端和逐行握手也已在 Linux 上使用 Swift 6.4 构建的完整命令行程序复测。

以下短程序可在已安装任一上述 SDK 的独立 Python 环境中复测。先在仓库根目录执行 `swift build --product lifeos`，再从该目录运行程序。应用和 Swift 测试均不依赖 Python SDK。

```python
import asyncio
import subprocess
from contextlib import AsyncExitStack
from importlib.metadata import version
from pathlib import Path

import mcp
from mcp.client.stdio import stdio_client

async def check():
    folder = subprocess.check_output(["swift", "build", "--show-bin-path"], text=True).strip()
    server = mcp.StdioServerParameters(
        command=str(Path(folder) / "lifeos"), args=["mcp-sample"]
    )
    modern = version("mcp").startswith("2.")
    async with AsyncExitStack() as stack:
        if modern:
            client = await stack.enter_async_context(mcp.Client(server))
            assert client.protocol_version == "2026-07-28"
        else:
            pipes = await stack.enter_async_context(stdio_client(server))
            client = await stack.enter_async_context(mcp.ClientSession(*pipes))
            assert (await client.initialize()).protocolVersion == "2025-11-25"
        assert len((await client.list_tools()).tools) == 6

        async def call(name, **args):
            reply = await client.call_tool("lifeos_" + name, args)
            return reply.structured_content if modern else reply.structuredContent

        items = (await call("search", query=""))["items"]
        clip, page, claim, _, _ = [item["ref"] for item in items]
        assert (await call("locate", ref=page))["status"] == "exact"
        assert (await call("read", ref=clip))["text"] == "先试两周"
        parent = clip.split("&fragment=")[0]
        assert (await call("read", ref=parent))["status"] == "unavailable"
        assert len((await call("neighbors", ref=claim))["items"]) == 2
        first = await call("explore", ref=claim, limit=1)
        second = await call("explore", ref=claim, limit=1, cursor=first["nextCursor"])
        assert len(second["hops"]) == 1
        assert set((await call("evidence", ref=claim))["roots"]) == {clip, page}

asyncio.run(check())
```

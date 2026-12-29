# 控制中心交换格式 v1

在另一台电脑复用工作流、用脚本核对两次导出或在电子表格中检查字段时，可以使用这里的五种格式。它们承载同一份结构化文档。导出内容可能包含任务说明、固定引用、运行记录和产物正文，分享前请逐项检查。要备份原始资料及全部历史，请使用[资料包](Archive.md)。

## 用独立工具核对文件

在仓库根目录运行以下命令。CLI 会新建输出文件，请使用尚不存在的文件名。模板命令生成无私人资料的三智能体示例，后面的循环逐一转换并比较。校验脚本使用 Python 3.10 以上的标准库，支持 macOS 和 Linux。只读本地普通文件，拒绝最终路径为符号链接的输入，不需要安装 LifeOS、打开资料库或访问网络。

```sh
study_dir="$(mktemp -d)"
swift run lifeos control template study "$study_dir/study.json"
for ext in yaml md csv zip
do
    swift run --skip-build lifeos control convert "$study_dir/study.json" "$study_dir/study.$ext"
    python3 -B Tools/verify_exchange.py "$study_dir/study.$ext" --compare "$study_dir/study.json"
done
python3 -B Tools/test_verify_exchange.py -v
```

独立校验器输出单行 JSON，只列出是否有效、每类条目数量及差异所在的分组。带上 `--compare` 时会按值比较两份文件。对象字段顺序、缩进及等值数字的写法可以不同，数组顺序、字符串和布尔类型必须一致。

| 退出码 | 含义 |
| --- | --- |
| 0 | 格式有效，指定比较时内容相同 |
| 1 | 读取失败、结构非法、存在敏感字段或超过限制 |
| 2 | 两份有效文件有内容差异，或命令行参数无效 |

校验器只检查封装、版本、限额和重复键。即使通过检查，宿主仍须验证 Agent、工具、工作流依赖、来源和目标资料库，展示导入预览并取得确认。导入历史不能代替本机新运行的授权或回执。

## JSON 文档

`org.lifeos.control` 的根对象必须含以下七个字段。下面是测试编解码器用的空文档。

```json
{
  "format": "org.lifeos.control",
  "version": 1,
  "agents": [],
  "workflows": [],
  "tools": [],
  "runs": [],
  "artifacts": []
}
```

每组都是有序数组，每项都是含整数 `version: 1` 的对象。工具条目的 `manifest` 是一份保留原始字节的 JSON 字符串，内部工具版本可以独立演进。根对象可携带额外的元数据。编解码器保留未知字段，但业务层是否接受它们由各自的版本契约决定，见[控制中心设计](ControlArchitecture.md)。不要把 `true`、`1.0` 或字符串 `"1"` 用作版本号。

JSON 输出按键排序，去掉多余空白。解析时保留数字文字的有效位，科学计数法补齐小数点和指数符号，便于其他 YAML 读取器识别。往返保证结构和值，文件字节、换行和注释可能变化。

## Swift 接口

将 `LifeAgent` 加入现有 SwiftPM 目标的依赖后，可在内存里校验并转换文件。调用方负责读写授权路径，先检查文件大小，再分配有界的缓冲区。传入 `pathExtension` 时不含点。

```swift
import Foundation
import LifeAgent

func studyTemplate() throws -> Data {
    let sample = try ControlBundle.study()
    let package = try sample.encoded(as: .zip)
    let restored = try ControlBundle.decode(package, as: .zip)
    guard restored == sample else { throw ExchangeError.malformed }
    return package
}

func convert(_ input: Data, usingExtension ext: String, to target: ExchangeFormat) throws -> Data {
    guard let source = ExchangeFormat(pathExtension: ext) else {
        throw ExchangeError.malformed
    }
    let json = try ControlExchange.decode(input, as: source)
    return try ControlExchange.encode(json, as: target)
}

func verifyRoundTrips(_ json: Data) throws {
    let source = try ControlExchange.decode(json, as: .json)
    for format in ExchangeFormat.allCases {
        let file = try ControlExchange.encode(source, as: format)
        guard try ControlExchange.decode(file, as: format) == source else {
            throw ExchangeError.malformed
        }
    }
}
```

处理较大文件时请在后台任务中调用编解码方法，可通过任务取消中止解析。错误类型包括 `malformed`、`duplicate`、`unsupportedVersion`、`quota`、`sensitive` 和 `invalidArchive`，另需处理任务取消。请勿回显用户提交的原文。

## 在资料库中使用

`ControlBundle` 在编解码之上验证业务对象。每个包至少含一项，最多含 256 个 Agent、128 个工作流、128 个工具、128 次运行及 4,096 个产物。工作流引用的 Agent 须在同一个包内。示例中的空文档只能用于底层格式测试。

- 用 `ControlStore.bundle(for:includeOutputs:)` 从固定引用生成可验证的包。传入工作流会包含绑定的 Agent。导出运行时默认省略产物正文，需要正文时才显式开启 `includeOutputs`。
- 用 `ControlStore.reviewImport(_:as:)` 先生成预览，向用户显示内容、校验摘要和 `needsRebinding`。批准后调用 `install(_:)`，只在生成该预览的当前资料库安装。
- 导入会为可用定义分配新身份，重写工作流内部的 Agent 引用。涉及原库固定资料的 Agent 将停用并清空原记忆与资料白名单。远程 Agent 也需重新启用。请核实新资料范围、模型及工具后再保存工作流。
- 原文件保存在受限空间。导入的历史、产物和回执只供查阅，不会发起调用。导入工具清单不自动安装、启用或授权工具。

## 各格式的可移植写法

### YAML

`.yaml` 和 `.yml` 使用 YAML 1.2 的受限子集。可以写块映射、块序列、单行 JSON 数组和对象、JSON 标量以及简单的无歧义文本。双引号使用 JSON 转义，单引号用两个连续单引号表示内部引号。建议一律把日期、编号、路径和易混淆的文本写成双引号字符串。

```yaml
---
format: "org.lifeos.control"
version: 1
agents: []
workflows: []
tools: []
runs: []
artifacts: []
...
```

序列可用单独的 `-` 换行后缩进，也可写 `- version: 1` 后在下行对齐其余字段。空集合写 `[]` 或 `{}`。每个键需要值。支持独立的注释行、可选的文档首尾标记和整份 JSON 对象。禁止多个文档、合并键、标签、锚点、别名和块标量。正文中的换行、Tab、控制符及 Unicode 分段符请写成双引号字符串中的 JSON 转义，例如 `\n`、`\t` 或 `\u2029`。导出默认使用两空格缩进。

### Markdown

`.md` 和 `.markdown` 的一级标题须为 `# LifeOS Agent Control Center`。后面依次使用二级标题 `## manifest`、`## agents`、`## workflows`、`## tools`、`## runs`、`## artifacts`。每节只有一个由三个反引号包围、标记为 `json` 的代码块。

`manifest` 的代码块是除五组数组外的根对象。五个分组的代码块分别包含完整数组，即使为空也要保留。标题与代码块之间允许空行。其他正文、HTML 或多余代码块会导致拒绝。这样可以直接浏览和修改各组内容，任务说明中的图片、链接和反引号保持为 JSON 数据。

### CSV

`.csv` 使用逗号分隔和 RFC 4180 双引号转义，输出为 CRLF。每条记录的每个顶层字段占一行，适合筛选和重排。下面的示例与前面的空文档等值。

```csv
section,index,field,value
manifest,0,"format","""org.lifeos.control"""
manifest,0,"version","1"
```

| 列 | 规则 |
| --- | --- |
| `section` | `manifest` 或五个数组名之一。没有数据行的分组还原为空数组 |
| `index` | 组内从 0 开始的连续十进制序号，不能跳号，`manifest` 只能是 0 |
| `field` | 字段名。ASCII 字母或下划线开头、后续为字母、数字、下划线、点、连字符的名称直接写，其他名称写成 JSON 字符串 |
| `value` | 单个 JSON 值，可为嵌套数组或对象。字符串保留 JSON 自带的双引号 |

同一组、序号和字段不能重复。负数导出时会额外加一个前置单引号，导入时只对负数去除此标记。以 `=`、`+`、`-`、`@` 开头的文本始终保持 JSON 字符串的外层引号，避免表格软件把内容当作公式。在电子表格中请按文本导入，保留双引号并关闭自动转换，保存后再运行一次比较。

### ZIP

`.zip` 只含一个名为 `control.json` 的普通文件。支持 STORE 或原始 DEFLATE，只允许标志位为 0 或 0x0800，校验 CRC-32、文件长度、中央目录与本地头是否一致及压缩流是否完整。导出使用固定日期，省略本地路径、账号和主机信息。

第三方可用 Python 标准库生成兼容文件。写入前先验证 JSON 并控制在 8 MiB 内。

```python
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED

with ZipFile("study.zip", "x", compression=ZIP_DEFLATED) as package:
    package.writestr("control.json", Path("study.json").read_bytes())
```

拒绝目录、符号链接、附加文件、ZIP64、分卷、加密、额外字段、注释、数据描述符、前缀和尾随数据。通用压缩软件可能默认写入这些字段。遇到此情况请使用上述写法重新封装。读取过程不提取到磁盘。CRC 只用于发现损坏，文件来源仍需用户确认。

## 上限与隐私

| 资源 | 上限 |
| --- | --- |
| 输入或输出文件 | 24 MiB，Swift 常量为 `ControlExchange.maximumFileBytes` |
| 规范化的紧凑 JSON、ZIP 解压结果 | 各 8 MiB |
| 五组条目合计 | 8,192 项 |
| 根深度为 0 的文档 | 48 层、160,000 个值，含容器 |
| 单个键、数字文字 | 分别 512、128 个 UTF-8 字节，数字须能表示为有限的 Double |
| YAML 和 Markdown | 320,256 个换行符，YAML 缩进至多 96 个空格 |

文本使用 UTF-8，允许一个起始 BOM 和 LF 或 CRLF 换行。拒绝 NUL、重复字段以及仅 Unicode 规范化或转义方式不同的同名字段。解码器递归拒绝常见凭据键，包括 `api_key`、`accessToken`、`password`、`Authorization`、`privateKey`、`secret` 和 `token`。键名检查忽略大小写和常见分隔符。自由正文、工具参数字符串或自定义字段仍可能含有私人资料。请把密钥留在系统钥匙串中，分享前自行查看导出预览。

如遇限额，请按工作流和相关 Agent 拆分导出，完整历史另存为资料包。不要通过修改版本号绕过拒绝。遇到不支持的版本请保留原文件，并使用相应版本的读取器。

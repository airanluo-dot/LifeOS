# 独立校验与资料包对比

[verify.py](../Tools/verify.py) 只读结构化资料包目录。需要 Python 3.10 或更新版本，运行于 macOS 或 Linux。常规模式只用内存。大库可加 `--bounded`，使用 Python 标准库的 `sqlite3` 临时记录校验进度。两种模式均无需启动 LifeOS、打开应用数据库、连接网络、加载插件或调用模型。

## 先验包，再比较

在仓库根目录执行以下命令。把第二条命令的比较目标替换为恢复后重新导出的资料包，可以核对迁移结果。

```sh
python3 -B Tools/verify.py Examples/Study.lifeos
python3 -B Tools/verify.py --bounded Examples/Study.lifeos --compare Examples/Study.lifeos
python3 -B Tools/test_verify.py -v
```

| 退出码 | 如何处理 |
| --- | --- |
| 0 | 校验已完成。带 `--compare` 时，两侧结构等价 |
| 1 | 校验未完成或输入不合规。查看 JSON 的 `error`，检查读取权限、临时磁盘和资料包。保留原包 |
| 2 | 两侧均通过校验但有差异。先查看差异路径。命令行参数错误也会由 argparse 返回 2，此时错误写到标准错误流 |

成功结果中的 `inventory` 统计左侧资料包。`objects` 包含独立关系对象，`versions` 包括历史版本。`links` 统计全部版本的有序引用和关系的两个端点，排除项和回执另行校验。`bytes` 只统计去重后的原件字节数。`partial` 为真的包可以通过校验，单包通过不能证明全库完整。

指定 `--compare` 时，两侧都要通过全部检查。报告增加 `equivalent`、总差异数 `differenceCount` 和前 1,000 个路径 `differences`。例如 `/order/2` 表示第三个版本的提交顺序不同，`/records/{版本 UUID}/content/edge/to/revision` 指向关系终点所引用的版本。字段名位于 `fields` 时用其 UTF-8 SHA-256 的前 16 个十六进制字符表示。报告不输出正文、字段值或任意输入文件路径。仍可能包含库内标识和原件摘要，请按私人文件保管。

两个包可以采用不同的 JSON 键顺序、空白和分块方式。回执按请求身份匹配，回执清单的排列可以不同。提交顺序、有序引用、片段顺序、关系方向、各字段值、回执内的版本顺序都会参与对比。扩展载荷按完整字节保存和比较。修改选择集排除项时，差异路径落在 `content/payload`。比较原件时，分别重新读取两侧的实际字节并核对长度及 SHA-256，再比对摘要清单。

## 公开格式 v1

可结合 [历史示例](../Examples/Study.lifeos/manifest.json) 和 [统一引用与锚点](References.md) 阅读。目录中所有被读取的文件均为普通文件，文件名由固定规则生成。验证器不跟随成员文件的符号链接，不接受资料包指定的任意路径，不访问清单以外的文件。

| 文件 | 结构与验证规则 |
| --- | --- |
| `manifest.json` | UTF-8 JSON 对象，最大 64 MiB。`format` 固定为 `org.lifeos.archive`，`version` 为整数 1，`library` 为库 UUID，`partial` 为布尔值，`versions` 为非负整数，`records` 和 `receipts` 为按读取顺序排列的块摘要数组，`originals` 为摘要到原件字节数的映射 |
| `{摘要}.jsonl` | 每块最多 32 MiB 加一个字节。每行一个 UTF-8 JSON 对象，使用 LF 结束，包括末行。拒绝空行。摘要覆盖整个文件，包括换行符 |
| `{摘要}.bin` | 原件的完整字节，单件最多 256 MiB。每个被引用的原件必须在清单中出现，清单中的原件都须被引用 |

所有文件摘要均为 SHA-256，写作 64 个小写十六进制字符。UUID 使用大写的 8-4-4-4-12 格式。整数使用有符号 64 位范围。拒绝重复 JSON 键、非有限数字和未知核心字段。扩展数据应放在 `fields` 字符串映射、`payload` 的标准 Base64 字节或原件中。

### 记录与回执

- 按 `records` 的块序和行序读取每个版本。必需键为 `library`、`id`、`kind`、`space`、`schema`、`revision`、`recordedMS`、`author`、`reason` 和 `content`。首版省略 `previous`，后续版本必须引用同一对象的上一个版本。版本 UUID 全库唯一，类型和空间不变，模式号为正且不回退，记录时间不倒退。
- `content` 必含非空标题 `title`、正文 `text`、有序片段 `fragments`、有序引用 `links` 和字符串字典 `fields`。可含 `edge`、`payload`、`original`、`occurredMS`、`timeZone`、`validFromMS`、`validUntilMS`、`knownMS`、`precision` 和 `uncertaintyMS`。有效区间不得倒置，不确定范围不得为负。每版至多 10,000 个片段和 100,000 条直接引用。
- 固定引用由 `library`、`object`、`revision` 和可选 `fragment` 组成。目标必须已在本包较早的记录中出现。片段 UUID 须在目标版本内精确命中。只有 `relation` 使用 `edge`，它含 `from`、`to`、`kind` 和 `status`。
- 每个片段含 `id`、非空 `quote` 和单一标签的 `anchor`。检查文本 UTF-16 范围、引文及前后文，检查媒体轨道与毫秒区间、PDF 页码与归一化区域和旋转值、网页来源与快照、结构化记录键和节点标识。文本检查会拒绝断开的代理对和常见的组合符、换行、变体及肤色修饰符切分。Python 标准库未完整实现 Swift 的字素分割，含复杂连字的文本还需用应用验证。
- 对 `kind=selection` 且 `fields.selection="1"` 的内容，解码 `payload` 的 JSON。`items` 必须逐条等于 `links`，`excluded` 为另一个有序固定引用数组。所有项均须存在，两个数组内及彼此之间不允许重复。排除项不成为任务输入。
- `kind=folder` 的版本保存直接子项的有序整件引用。逐版本检查名称、结构、重复项、片段及不可用目标。全部记录读完后再校验当前树的唯一父级及无环，避免把一次移动的中间顺序当成冲突。档案仍使用 v1，见[文件夹语义](Folders.md)。
- 每条回执包含唯一请求 UUID `id`、由 64 个小写十六进制字符组成的 `fingerprint` 和非空 `versions` 数组。后者仅含已出现的整件固定版本。每个版本最多归属一个回执，完整包还要求每个版本都有回执。部分导出可能未包含同一命令的全部产物，允许省略对应回执。

校验器可以发现断链、重复身份、版本异常、原件损坏及结构变化。它无法从缺少外部信任依据的清单证明作者身份、完整历史或回执所声称的操作真实发生。它不解析加密私人备份，不确认媒体内容与引文的事实关系，也不验证运行时权限。请单独检查原件、恢复后的隔离设置及模型授权。

## 大库的资源与隐私

`--bounded` 的工作内存随单份清单、当前块、当前记录及其解码成本变化。索引按版本数增长的部分存放在磁盘。清单和单行 JSON 仍须完整解码。64 MiB 和 32 MiB 是输入文件限制，实际进程内存可能更高。原件逐个按 1 MiB 读取。比较时最多同时保留两侧的清单、临时索引缓存与当前差异记录。常规模式把所有版本留在内存，适合小包。中断后需重新执行校验。

每侧使用系统临时目录下单独的 `lifeos-verify-*` 私有目录，SQLite 页缓存目标为每侧 24 MiB，关闭内存映射。临时表保存二进制 UUID、对象与版本对应关系、类型、空间、模式、记录时间、片段标识、已删除标记、文件夹父子 ID 及回执覆盖状态。比较时额外记录版本顺序、每行所在块、字节偏移、长度和行摘要。按 UUID 合并扫描两侧索引，对内容不同的行重新读取、复核摘要，再按字段比较。临时表不写入原件、标题、正文、引文、作者、原因、任意字段值或载荷。

建议将 `TMPDIR` 指向有足够可用空间的本地私有卷。正常结束、校验出错及 Python 引发的键盘中断会关闭并移除临时索引。断电或进程被强制终止后，临时目录可能残留。请先确认对应校验已停止再清理。执行期间不要更换资料包文件。

## 合成数据实测

2026-12-26 UTC，Debian GNU/Linux 13 x86_64，AMD EPYC 9V74，容器配额 4 核、16 GiB，Python 3.12.14，SQLite 3.53.1。命令均用同一份 Swift 端到端基准导出的合成包。共 100,000 个笔记对象和 1,000,000 个关系对象，1,100,000 个版本、2,000,000 条引用、100,000 个片段、2,400 条回执，无二进制原件。清单加 177 个记录块和 40 个回执块共 904,554,806 字节。该次合成包的清单 SHA-256 为 `9e52d7506a158dd9d07f86857b48027cf7cfd24db519cdd6fc639d572cce306b`。基准完成后临时包会被删除，新生成的样本使用不同 UUID。

每项执行一次，未清系统缓存。墙钟时间用 `time.perf_counter()` 测量，CPU 和峰值常驻内存用独立父进程的 `resource.getrusage(resource.RUSAGE_CHILDREN)` 读取，临时文件逻辑大小每 250 毫秒采样一次，可能略低于实际峰值。测试只覆盖独立 Python 验证器，结果不能代表 Mac 应用和其他规模的性能。

| 操作 | 墙钟秒 | 用户态 CPU 秒 | 系统态 CPU 秒 | 峰值 RSS MiB | 临时文件采样峰值 MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| 单包 `--bounded` | 70.672 | 59.176 | 11.292 | 45.75 | 126.12 |
| 同包双侧 `--bounded --compare` | 169.043 | 136.159 | 29.798 | 63.40 | 393.30 |

两项均退出 0，临时目录均已清理。大包比较对同一份包分别创建两个索引、独立校验后合并比对，差异数为 0。此项测量不覆盖大库恢复与再次导出。可在本机用以下命令测量自己的包。macOS 的 `ru_maxrss` 单位为字节，Linux 为 KiB。

```sh
python3 -B - Examples/Study.lifeos <<'PYTHON'
import resource, subprocess, sys, time

start = time.perf_counter()
code = subprocess.call([sys.executable, "-B", "Tools/verify.py", "--bounded", sys.argv[1]])
elapsed = time.perf_counter() - start
usage = resource.getrusage(resource.RUSAGE_CHILDREN)
rss = usage.ru_maxrss / (1024 ** 2 if sys.platform == "darwin" else 1024)
print(dict(exit=code, seconds=elapsed, user=usage.ru_utime, system=usage.ru_stime, peakMiB=rss))
sys.exit(code)
PYTHON
```

另用 Swift 命令行工具的合成样例执行导出、恢复、索引重建和再次导出。两个模式均核对 15 个对象、19 个版本、8 个片段、33 条引用、8 条回执、两份原件共 54,237 字节，结构化差异为 0。[独立回归测试](../Tools/test_verify.py) 还覆盖历史样例、真实字段差异、改动提交顺序和关系方向、回执与排除项错误、分块和 JSON 格式等价、原件损坏、符号链接、差异数量上限、临时数据及清理。

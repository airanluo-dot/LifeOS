# 资料包、备份与恢复手册

## 选择出口

- **交给普通应用**。选择一项，导出原件可取回最初的精确字节。纯文本导出仅含当前正文。编辑、关系、历史、局部标记和权限不会写回原文件。
- **长期保存或迁移**。使用“导出资料库”建立可直接读取的文件夹。里面包含私人资料和历史，默认没有加密。不要放入公开仓库或无关的同步空间。
- **私人备份**。使用“加密备份”建立一个 `.lifeosbackup` 文件。密码需要 12–4096 个 UTF-8 字节。建议使用密码管理器生成的独立高强度密码并另行保管。LifeOS 不保存也无法找回它。

部分资料包以明确选择的**整个对象及其历史**为单位。选择片段不会暗中包含整件。导出预览列出版本数、原件与缺少的依赖，包括选择的排除项、独立派生关系与其来源。每次扩展都需用户确认。仍有悬空目标时禁止导出。完整包不会隐式包含外部账户、Mac 文件权限、钥匙串、活跃授权或已安装扩展。窗口位置与临时导航历史只留在本机，若需随包携带，先保存书签、路径与选择。用户主动保存的画布布局属于对象内容。

## 文件夹和视图

文件夹按 `kind=folder`、`schema=1` 写入普通版本记录，直接成员是有序的完整版本引用。导出使用写入时的版本，恢复当前目录时按对象 UUID 读取最新状态。这样既能回看先前目录，也能在当前树上看到已改名或修订的资料。只导出文件夹时，需要显式补齐所有被固定引用的成员及其依赖。只导出一个独立文件不会据此取得上级目录或其他文件。完整规则和导入限制见[文件夹与导入](Folders.md)。

时间线的事件与记录时刻随记录迁移。缩放、平移、临时折叠、排序方向与聚焦分支只保存在本机窗口。概览取样、连接线、时间标记和内存缓存均由目标库重建。

## 公开档案 v1

[可检验样本](../Examples/Study.lifeos) 只含合成资料。用任何支持 UTF-8 的文本工具即可阅读。以下是解析一个目录所需的全部内容。

| 文件 | 读取规则 |
| --- | --- |
| `manifest.json` | UTF-8 JSON，format 必须为 `org.lifeos.archive`，version 为整数 1。library 为逻辑库 UUID，partial 表示有意选出的子集，versions 是记录行数 |
| `<hash>.jsonl` | 按 records 数组顺序读取版本块，再按 receipts 数组顺序读取命令回执块。每行一个 JSON 对象，行尾 LF。无空白行。hash 是整个文件的 SHA-256 小写 64 位十六进制值 |
| `<hash>.bin` | originals 是以 SHA-256 为键、原始字节数为值的映射。必须逐件核对长度和摘要。原件名称保存在相应版本的 content.fields.filename 中，不能当成解包路径。同一原件可有多个独立逻辑对象 |

清单不控制任意相对路径。不解开 ZIP 或 Office 容器，不抓取 URL，不自动执行宏、HTML、工作流或模型输出。限制清单 64 MiB、记录块 32 MiB 加一个 LF、单个原件 256 MiB。写出时以约 4 MiB 为目标分块。优先在同一文件系统的本地私有目录操作，Mac 恢复使用同卷独占重命名，建议使用 APFS。符号链接原件或目录中的设备文件会被拒绝。

### 从版本记录重建

按记录块和行的自然顺序追加。每一行表示不可变快照。字段 `library,id,revision,previous,kind,schema,space,author,reason,recordedMS,content` 对应库、对象、版本、前序、类型、模式、空间、作者、原因、写入时刻及完整内容。首版没有 previous。对于同一对象，前序必须正好等于上一条已读版本，类型和空间不变，模式及写入时间不倒退。不可按时间排序取代记录顺序。space 为 personal、study、work 或 restricted。

- content 必有 title、text、fragments、links、fields。title 为标题，text 为正文，fields 是字符串字典。payload 为可选 Base64 数据。未识别的类型、字段字典中的其他键、未知载荷及原件原样保留。新版核心增加的未识别结构字段会导致当前恢复器拒绝，避免静默丢失。
- original 指向原件摘要。occurredMS、timeZone、knownMS、validFromMS、validUntilMS、precision、uncertaintyMS 区分不同时间语义。所有数值时间均为 Unix 毫秒。锚点及链接规则见[引用协议](References.md)。
- fragments 数组元素含 id、quote、anchor。anchor 的唯一键为类型，值为该类型的定位参数。查文本片段时首先验证 UTF-16 范围、引文和上下文。PDF 的页号从 1 开始。媒体时间段左闭右开。
- relation 的 content.edge 保留 from、to、kind、status，反向查询只建立索引。普通 links 是有序的固定引用。应能精确命中已读版本和片段。切勿将 UUID 改写成文件名。
- selection v1 的 payload 解码为 items、excluded 两个引用数组，items 必须与 links 完全一致。两组不交叠，排除项只用于恢复选择状态。书签与路径可在 fields.visits 的 JSON 中保留视图、理由、位置、倍率、筛选和检查器。画布 payload.nodes 的 ref 列表等于 links，各节点保有独立摆放 ID 和坐标。
- run、review、artifact 也使用此格式。恢复执行记录只用于追溯。禁止把历史里的批准字段当成当前授权或运行触发器。报告中的引文通过 links 固定，分条结论的映射见[Agent 手册](Agent.md)。扩展在缺失时仍有标题、正文、原件与关系。
- 每条回执是 `id,fingerprint,versions`，分别表示请求 UUID、请求摘要及按事务输出顺序排列的固定整件引用。完整包每个版本恰属于一条回执。部分包只带齐全的事务回执，恢复后再导出仍保留 partial。回执只用于幂等与审计，不能作为身份凭证。

读完后按对象取最后一条版本，重建当前头、时间、关系邻接、依赖、全文与中日韩短词索引。把所有引文重新投影，对比完整版本值和原始数据。摘要能检测损坏，不证明作者身份。明文清单和块同时被替换时需要另存的可信摘要才可鉴别。

## 加密封装 v1

固定格式由字节串 `LIFEBK01`、32 字节随机盐、4 字节大端加密索引长度、加密索引及连续加密文件块构成。按密码原始 UTF-8 字节用 PBKDF2-HMAC-SHA256、600000 次迭代与该盐产生 32 字节密钥。每次备份产生新的独立随机盐。加密使用 AES-256-GCM，nonce 为四个零字节加八字节大端计数器，索引从 0 开始，全文件连续递增。每帧为密文紧随 16 字节认证标签。无额外附加数据。索引是 UTF-8 JSON，包含 summary 与有序 entries 数组，每项为 name、size。按顺序每 1 MiB 原文一帧，末帧只取实际余数。空文件不产生数据帧。预览只认证索引并核对总长，恢复才验证所有数据帧与内层资料包。Mac 使用 CommonCrypto 和 CryptoKit，Linux 合约测试使用 OpenSSL。

加密备份和恢复会在当前账户的私有临时目录暂存完整明文包，目录权限 0700。成功、报错和正常取消都会清理。强制终止、磁盘快照、备份软件和 SSD 物理擦除不受上述保证。敏感资料建议启用 FileVault，预留明文包、目标库、索引和 WAL 的空间。若中途退出，先关闭所有进程，辨认本次遗留的 LifeOS 临时目录和 `.lifeos-restore-*`，核对最后成功的备份，在移除具体残留目录前确认其不是工作库。没有通用递归清空命令。

## 实际恢复与核对

1. 旧机保存需要迁移的临时选择和路径。保留原库不动。导出到新的空位置。加密备份之外，至少保留一份能用独立工具在安全位置检验的资料包。
2. 新机选择“从资料包恢复”或“恢复加密备份”。核对库、版本数、原件数与字节数，确认复制到新库。遇错从原包重新开始，不替换工作库。禁止直接复制正在使用的 SQLite 主文件。
3. 在新库打开旧链接、历史版本、第二次出现的原话、路径和已存选择，核对原件。可运行“检查资料库”。只对派生索引问题提供修复。修复前明确选择未加密恢复点，修复后重验。出现版本、权限、摘要或链接错误时保留来源，停止自动修复。
4. 打开本机保存的其他同库副本或保持其在受管理位置可读。Mac 宿主在新库登记前将能核实的排除与删除记录映射为新隔离版本，不改原历史。其他设备或外部不可访问副本上的更新无法从旧包推断。恢复库的复核请求会提示再次核对。原样往返测试使用无额外本地策略的干净库。
5. 重新检查扩展清单与权限，重新允许本地模型。外部账户、云 API 密钥、外部磁盘书签、Spotlight 权限、定时运行的激活和已批准任务均不随包接入。当前产品不发送外部请求。

```sh
swift build -c release --product lifeos
bin="$(swift build -c release --show-bin-path)/lifeos"
work="$(mktemp -d)"
python3 Tools/verify.py Examples/Study.lifeos
"$bin" restore Examples/Study.lifeos "$work/Library.sqlite"
"$bin" check "$work/Library.sqlite"
"$bin" repair-index "$work/Library.sqlite" "$work/Recovery"
"$bin" export "$work/Library.sqlite" "$work/RoundTrip"
python3 Tools/verify.py Examples/Study.lifeos --compare "$work/RoundTrip"
```

## 分叉与合并

“恢复”保留原逻辑库 ID。“分叉或合并资料库”接受一个或多个完整明文资料包，每个不超过 10 万个版本，建立全新逻辑库。先验证输入，再在新库事务中写入。冲突的对象、版本与回执分配新 UUID，关系、书签、选择集、路径、画布和宿主已知的结构化引用同步转换。正文中的旧链接和扩展未知字节保持原样。迁移映射本身是 restricted 空间中的数据。不得根据摘要合并语义身份。再次分叉保留候选。所有来源原封不动。旧链接存在多个位置时必须人工选择，不能只取首项。不同库内即使拥有相同实体也不做推断式合并。

```sh
"$bin" compose "$work/Fork.sqlite" Examples/Study.lifeos
"$bin" routes "$work/Fork.sqlite" "$(python3 -c 'import json; print(json.load(open("Reports/sample.json"))["second"])')"
```

# LifeCore

- 唯一持久真相是每库 SQLite 的不可变版本、原件、回执与元数据。heads、docs、terms、glyphs、edges、dependencies 都能重建。任何写冲突核对必须查 revisions，不能只信当前索引。
- 只允许 Library 在隔离域内持有 Database。读操作的嵌套辅助方法共享外层快照。事务中不得 await。写操作以请求 ID、指纹、整笔事务和预期版本为界，提交前检查取消、权限与授权有效期。禁止将路径、SQLite rowid 或 UI 比例编码为永久身份。
- 新增模式先写迁移失败回滚和重试测试。公开档案主版本与内部 user_version 相互独立。核心新增字段必须考虑旧读取器，未知扩展字段放入字段表或原始 payload。引用和权限影响必须进入 archiveTargets、预览、审计、修复、迁移及独立验证器。同步更新 Docs/Archive.md 与 Docs/References.md。
- 不要让永久清除成为日常撤销路径。清除前需要确认当前资料库实例与实际完整集合。范围变化、历史依赖、系统回执和共享字节都有独立检查。仅在隔离临时库测试。
- 变更索引必须测试写入、重建、旧库迁移和删除后的查询等价。执行 swift test --filter LifeCoreTests，再运行 ./script/validate.sh。性能改动记录实际系统、二进制版本、库规模、样本及冷热边界。

文件夹是直接成员的有序版本快照。移动与分组对最终层级执行唯一父级和无环校验。文件夹位置不授予下级可见权限。AtlasItem 与 atlasSnapshot 仅供当前物理资料库所有者生成视图，不能给模型或扩展当作查询入口。连接观察标记仅用于当前实例的可丢弃缓存。

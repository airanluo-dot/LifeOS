# 新增资料类型

先看 ../../Docs/Extensions.md 和 ../../AGENTS.md。每个例子在独立目录维护 manifest.json 与合成 article.json。只提供声明式 JSON，不让未知代码、脚本或文件路径进入执行路径。

- 新命名空间和稳定类型名。发布后不改现有版本字节。升级增加 version，模式与字段含义变化要同步增加 schema。
- 字段只映射明确可检索的正文。先确认最小能力，再独立选择本次授权给 Agent 的引用。原件与未知字段须完整留存。
- 在仓库根运行 LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions/Reading" swift test --filter extensionHandoff，替换为新目录。运行 swift test --filter LifeExtensionsTests 和 swift test -c release --filter LifeExtensionsTests。
- 不为例子修改 LifeCore、资料包或应用路由。协议改变应另建版本，保留旧清单和恢复测试。原生界面和真实模型验收独立报告。

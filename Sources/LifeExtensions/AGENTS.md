# LifeExtensions

只解释 Docs/Extensions.md 声明的有限数据结构。拒绝代码、远端资源和隐式权限。扩展只收取投影数据，不能获得数据库路径、文件句柄、凭据或任意宿主命令。变更清单结构先更新版本协商、权限差异、失效预览和兼容测试。卸载不能移除资料与原件，缺失模块时输出可读替代内容。

新增类型优先交付独立清单和脱敏样例。执行 swift test --filter LifeExtensionsTests，并将 LIFEOS_EXTENSION_SAMPLE 指向新目录运行 extensionHandoff，再执行 Release。

# 独立工具样例

`MatchLines/tool.json` 是一张可以单独分发的 LifeOS v1 工具清单。`notes.md` 只含合成资料，供安装后试用。先在空的测试库核对清单和只读能力，再导入笔记。给本次工具节点单独授权 `org_example_match_lines` 和这份笔记，参数用 `{"index":1,"query":"周三"}`。

从仓库根目录运行 `swift test --filter ToolboxTests`，可验证样例的安装、发现、调用、停用、回退和卸载。输入、输出、权限及第二种工具的接入方法见 [开发说明](../../Docs/Toolbox.md)。样例不含可执行代码，不需要模型服务或联网。

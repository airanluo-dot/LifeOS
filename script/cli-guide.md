# LifeOS 0.3.0 命令行开发包

适用于 macOS 27 与 Apple Silicon。开发包使用本地临时签名，未公证。请核对下载来源与 SHA-256。若系统不允许运行，请从可信源码构建。将 `lifeos` 与 `LifeOS_LifeCore.bundle` 保持在同一目录。打开终端，进入展开后的目录。

```sh
./lifeos --version
./lifeos control help
./lifeos control inspect Examples/Control/Study.json
./lifeos control sample ./Study
./lifeos control list ./Study/LifeOS.sqlite runs
./lifeos check ./Study/LifeOS.sqlite
```

示例仅创建合成资料和等待批准的任务。若 Study 已存在，请换一个全新的目录。命令行与应用共用资料协议。命令行是以你的终端权限运行的单独进程，不能读取应用的 Keychain 项。建议从独立副本开始，不要在命令行自动批准包含私人资料或外发目标的请求。先阅读 [命令行与 SDK](Docs/ControlSDK.md)、[运行契约](Docs/ControlArchitecture.md)、[模型](Docs/Providers.md)、[工具与资料](Docs/Toolbox.md) 和 [交换](Docs/Exchange.md)。`Schemas/` 附两份标准 JSON Schema，`Tools/verify_exchange.py` 是可选的独立只读核对器。带有源码、验收记录或完整示例工程的相对链接请在同版源码包中打开。

[开发分支说明与使用手册](https://github.com/airanluo-dot/LifeOS/tree/codex/lifeos-agent-control-center/Docs)

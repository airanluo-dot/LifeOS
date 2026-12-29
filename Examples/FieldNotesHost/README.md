# 用样线访花记录复核一次离线交接

本示例用[合成资料](../Extensions/FieldNotes)与[只读工具](../Toolbox/FieldNotes/tool.json)建立全新资料库。资料类型和工具均为声明式数据，独立 SwiftPM 宿主负责授权、交接和核对。运行目录为仓库根。依赖和受信边界详见[控制中心开发指南](../../Docs/ControlSDK.md)和[扩展接入说明](../../Docs/Extensions.md)。

## 先审阅样本

- `manifest.json` 定义 `org.example.fieldnotes.transect` v1。显示样线名，依次映射晨间、傍晚和观察局限。每段可以独立引用。仪器信息只留在 `article.json` 原件。
- [tool.json](../Toolbox/FieldNotes/tool.json) 是只读工具的 UTF-8 JSON 清单。工具目录与资料分开，安装时只选工具清单。请通过资料扩展导入原件，整目录作为通用知识库扫描会把类型清单也列为候选。工具执行字面匹配，只对本步第 1 项使用 `{"index":1,"query":"[访花]"}`，最多返回八行。实际审批只给傍晚记录员傍晚段。
- `--approve-synthetic` 仅适用于随样例发布的三份固定文件和新目录。它授权在本地安装、导入、卸载资料扩展，安装和停用只读工具，搜索傍晚段并检查越权请求被拒绝。两位核对员各获准读取一个时段并保存本地结果，只有傍晚记录员能提取匹配行。模型调用、令牌和费用上限均为零，禁止外发。
- `--accept-gate` 在重开资料库核对前面结果后批准按傍晚、晨间的顺序保存选择，并导出含产物的控制包。`--reject-gate` 则拒绝本次整理。两个选项只用于自动验收合成数据。实际用户应在每次审批时查看当前请求和范围。

## 复验

使用 Swift 6、SQLite、zlib，Linux 还需要 OpenSSL 开发库。资料包和控制包的独立校验需要 Python 3.10 或更高版本。下面的命令只在新目录保存合成数据，使用明文。逐条检查退出码。

```sh
LAB="$(mktemp -d)"
SAMPLE=Examples/FieldNotesHost
swift build --package-path "$SAMPLE" --scratch-path "$LAB/build" --product fieldnotes-host
HOST="$(swift build --package-path "$SAMPLE" --scratch-path "$LAB/build" --show-bin-path)/fieldnotes-host"
swift build --scratch-path "$LAB/cli" --product lifeos
BIN="$(swift build --scratch-path "$LAB/cli" --show-bin-path)/lifeos"

CASE="$LAB/Case"
"$HOST" demo "$CASE" --approve-synthetic --accept-gate
"$HOST" demo "$LAB/Rejected" --approve-synthetic --reject-gate
python3 -B Tools/verify_exchange.py "$CASE/Review.zip"
"$BIN" export "$CASE/FieldNotes.sqlite" "$CASE/Archive"
"$BIN" restore "$CASE/Archive" "$CASE/Restored.sqlite"
"$BIN" repair-index "$CASE/Restored.sqlite" "$CASE/Recovery"
"$BIN" check "$CASE/Restored.sqlite"
"$HOST" verify "$CASE" --read-synthetic
"$BIN" export "$CASE/Restored.sqlite" "$CASE/Again"
python3 -B Tools/verify.py "$CASE/Archive" --compare "$CASE/Again"
python3 -B Tools/verify.py --bounded "$CASE/Archive" --compare "$CASE/Again"
```

批准路径要求 `state=completed`，拒绝路径要求 `state=cancelled`。两条路径都要求工具只执行一次、模型调用为零。宿主会检查同一对象上两个片段的顺序、每条发现的引用、工具的两行原文及停用后保留的回执。重建索引后，`verify` 只读打开恢复库并将运行、工具、产物及工作流与原控制包比对。最后检查两份整库资料包的 `equivalent` 为真且 `differenceCount` 为 0。样例演示来源核对，不能据此推断真实访花频率。

也可在恢复库把这次运行重新导出为其他格式。每次比较都应得到 `equivalent` 为真、`changed` 为空数组。

```sh
"$BIN" control list "$CASE/Restored.sqlite" runs > "$CASE/Runs.json"
PIN="$(python3 -c 'import json,sys; run,=json.load(open(sys.argv[1])); print(run["ref"])' "$CASE/Runs.json")"
for ext in md csv yaml json; do
    "$BIN" control export "$CASE/Restored.sqlite" "$PIN" "$CASE/Restored.$ext" --include-outputs &&
        python3 -B Tools/verify_exchange.py "$CASE/Restored.$ext" --compare "$CASE/Review.zip" || break
done
```

另可执行资料扩展公共交接测试，单独检查搜索、排除项、读取拒绝、逐字节原件、卸载、重装及整库恢复。

```sh
export LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions/FieldNotes"
swift test --filter extensionHandoff
swift test --filter LifeExtensionsTests
swift test -c release --filter LifeExtensionsTests
```

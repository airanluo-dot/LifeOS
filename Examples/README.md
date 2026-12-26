# 隔离样本与兼容性约定

这里的文字、录音、课程、计划、维修记录及测试账号均为合成资料，没有真实课程或个人录音。测试内容不下载网络资源，不需要账号。不要把自己的资料放入此目录。

## 复现

- 在 LifeOS 选择“体验独立示例”。每次都会建立一个全新的库，包含两段引文、PDF 区域、计划、私人备注、待核主张以及两条引用关系。
- 若要自己导入，复制 [trial.m4a](../Sources/LifeCore/Fixtures/trial.m4a)、[trial.srt](../Sources/LifeCore/Fixtures/trial.srt) 和 [plan.pdf](../Sources/LifeCore/Fixtures/plan.pdf) 到一个临时目录。一次选中录音与同名字幕，让导入器进行匹配。随后导入 PDF，第 2 页框选“周三晚复习”。
- 若要查看已经完成复核和后续修订的历史，选择“从资料包恢复…”并指定 [Study.lifeos](Study.lifeos)。对应的固定链接在 [sample.json](../Reports/sample.json)。应用内每次新建的示例有自己的 UUID，不应使用旧包链接判断另一个独立示例的位置。
- 若要生成另一个完整的 A–G 合成故事，运行以下命令。目录须是尚不存在的新路径。

```sh
root="$(mktemp -d)"
swift run lifeos sample "$root/Case"
python3 -B Tools/verify.py "$root/Case/Study.lifeos" --compare "$root/Case/RoundTrip.lifeos"
```

- [Study-backup-v1.bin](Study-backup-v1.bin) 由 Linux 的 Swift 实现与 OpenSSL 加密生成。公开测试密码为 `LifeOS synthetic fixture 01`，仅供互操作测试，绝不能用于私人备份。若使用 Finder 的文件选择器，先复制并更名为 `Study.lifeosbackup`。
- [阅读摘录](Extensions/Reading) 和 [维修记录](Extensions/RepairLog) 分别展示首次接入及独立交接。扩展只包含声明式清单和合成原件。按[开发指南](../Docs/Extensions.md)安装。

## 夹具来源

82 秒单声道 AAC 文件由本地 sherpa-onnx 的 VITS 中文语音合成生成。模型为 `vits-zh-hf-fanchen-C`，只生成“先试两周”一句，置于静音轨的第 18 秒和第 75 秒，再用 FFmpeg 编码为 24 kHz M4A。模型及其运行时不随应用分发。引文时间窗分别为 18–24 和 75–80 秒，包含尾部静音。PDF 是程序绘制的两页合成学习记录。区域以未旋转页面左下为原点，归一化矩形为 (0.09, 0.76, 0.28, 0.065)。运行时从应用自带资源读取，不需要语音模型、FFmpeg 或 PDF 生成工具。

历史夹具请追加版本，不覆盖。公开档案升级后继续用旧包执行恢复、重建、复核和独立对比。补充数据时禁止使用真实个人文件、凭据或平台书签。

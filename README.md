# Hy会议

在 Apple 芯片 Mac 上录音、转写中文会议，按发言人查看逐字稿。点击时间戳可回听原声，重叠发言会提示复核。可选用本机声纹库，在新会议中自动匹配已录入的发言人。

- **现场会议**　点击「开始录音」，可暂停、继续，点击「结束并转写」保存录音并生成逐字稿。
- **线上会议**　点击「选择录音或视频」导入腾讯会议等软件生成的本地文件。内置录音只采集麦克风，戴耳机时可能录不到对方声音。
- **会后复盘**　可在转写前指定人数。完成后用「标注姓名」替换发言人编号，另存署名逐字稿。

## 本机声纹库

1. 打开新旧会议均可。先回听确认发言人，再点击「标注姓名」。仅填写姓名时，标注只对本场生效。
2. 获得本人同意后，勾选对应的「存入声纹库」，点击「保存并录入声纹」。软件从本场回听音频中选取独立发言，排除重叠和过短的片段。可用语音不足 4 秒时只保存本场姓名。
3. 下次录音或导入新会议后，应用会在转写完成时自动匹配。结果在界面和署名逐字稿中标为「自动识别」。相似度较低或多个候选接近时保留发言人编号。已有记录不会被批量改写。
4. 在「标注姓名」中核对并修改结果。保存即确认本场姓名，只有再次勾选才会补充样本。相同称呼按同一人处理，请为同名的人使用不同称呼。每人保留最近 5 份样本，重复录入同一录音的同一编号只更新该样本。

点击左侧「声纹库」查看人数和样本数，或删除某人的全部声纹。删除声纹不会抹去历史署名，删除会议也不会删除已单独录入的声纹。噪声、多人共用麦克风、设备变化或错误分段都可能导致漏认或误认，请回听核实重要发言。

声纹库独立存放在 `~/Library/Application Support/HyMeeting/Voiceprints/`，包含称呼、去重用的样本标识和声纹特征，不另存音频。目录和数据文件分别使用 700 和 600 权限，应用没有额外加密该文件。请勿分享或提交该目录。

## 管理会议记录

点击左侧会议旁的「…」或右键点击该条记录。录音和转写期间，管理操作暂时停用。

- **重命名**　输入新名称，按回车保存。列表和详情页会同步更新。名称保存在这份记录的 `标题.txt` 中，原始文件名和记录文件夹名保持不变。
- **删除**　核对会议名称，确认后整份记录文件夹会移到 macOS 废纸篓，包括逐字稿、姓名标注和回听音频。「本机录音」中的原始录音和从其他位置导入的源文件会保留。

如需恢复，在清空废纸篓前将记录文件夹放回「会议记录」目录，然后重新打开应用。

## 在本机构建

需要 macOS 14 或更新版本、Apple 芯片、Swift 6.2 或更新版本的开发工具、Python 3.12 和 FFmpeg。应用会查找 `~/.local/bin/ffmpeg`、`/opt/homebrew/bin/ffmpeg`、`/usr/local/bin/ffmpeg` 及进程的 PATH。

在项目根目录执行下列命令。首次构建和下载模型需要联网。

```sh
python3.12 -m venv .venv
.venv/bin/python -m pip install -r 程序/requirements.lock
./build.sh
```

### 准备模型

以下命令只下载模型到本机。请先阅读各模型的许可和使用条件。已有对应文件时可直接放到相同目录，保留文件名及子目录结构。

```sh
.venv/bin/hf download Qwen/Qwen3-ASR-1.7B --local-dir models/Qwen3-ASR-1.7B
.venv/bin/hf download Qwen/Qwen3-ForcedAligner-0.6B --local-dir models/Qwen3-ForcedAligner-0.6B
.venv/bin/hf download FluidInference/speaker-diarization-coreml \
  --revision 7eab74f3463c736418d0eb10296261ae581146c9 \
  --local-dir models/community-1 \
  --include 'Segmentation.mlmodelc/*' 'FBank.mlmodelc/*' 'Embedding.mlmodelc/*' \
  'PldaRho.mlmodelc/*' 'plda-parameters.json' 'LICENSE' 'NOTICE.md' 'PROVENANCE.md'
open ./Hy会议.app
```

构建脚本会编译 SwiftUI 应用和基于 FluidAudio 的说话人分析工具。请将应用保留在项目根目录，与 `程序`、`.venv` 和 `models` 同级。如需从桌面启动，可在访达中创建替身。首次录音需允许使用麦克风。

## 数据与隐私

模型就绪后可以离线转写。录音前请告知参会者并取得同意。

| 本地目录 | 内容 |
| --- | --- |
| 本机录音 | 麦克风录制的音频 |
| 会议记录 | 回听音频、原文、逐字稿、姓名映射、时间戳及包含原始文件路径的会议数据 |
| models | 语音识别、时间对齐及说话人分析模型 |

这些数据默认不纳入版本控制。`.gitignore` 仅放行列出的源码、构建文件、图标、说明和依赖许可。请勿强制添加会议资料，或将本地工作目录整体打包分享。需要备份时请单独妥善保管录音与会议记录。

## 主要依赖

- [FluidAudio](https://github.com/FluidInference/FluidAudio) 和 [Community-1 Core ML](https://huggingface.co/FluidInference/speaker-diarization-coreml) 用于区分发言人。
- [Qwen3-ASR](https://huggingface.co/Qwen/Qwen3-ASR-1.7B) 和 [Qwen3-ForcedAligner](https://huggingface.co/Qwen/Qwen3-ForcedAligner-0.6B) 通过 MLX 在本机执行识别和时间对齐。
- 相关第三方许可见 [程序/许可证](程序/许可证)。模型权重及 FFmpeg 需另行安装。

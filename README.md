# 论文带读助手

运行在 Apple 芯片 Mac 上的原生 App：导入论文，调用你自己配置的大模型，以审稿人的视角逐篇带读。分**计算机科学**和**传播学**两个版本，各有一套提示词和评审标准。

- 纯 Swift，只用系统框架（SwiftUI、PDFKit、Vision），没有 WebView 和第三方依赖。App 约 2.7 MB。
- 实测内存占用（活动监视器里的"内存"）：空闲和阅读分析时约 55 MB，同时开着原文 PDF 时约 83 MB。
- 所有数据都是普通文件，每篇论文一个文件夹。

## 构建和安装

```bash
./build.sh             # 构建到 dist/论文带读助手.app
./build.sh --install   # 构建后安装到 /Applications 并打开
```

只需要命令行工具（`xcode-select --install`），不需要完整的 Xcode。没有 Xcode 时脚本会自动改用上一版 SDK：macOS 27 SDK 里 SwiftUI 的 `@State` 是宏，命令行工具缺少对应的宏插件。

没有开发者证书时用 ad-hoc 签名，只能在本机使用。每次重新构建后，系统会要求重新确认一次钥匙串访问；想避免的话，在「钥匙串访问」里创建一个自签名的代码签名证书，然后 `SIGN_IDENTITY="证书名" ./build.sh`。

## 功能

**带读**
- 11 个模块按依赖关系编排：论文档案 → 速览 → 动机 / 方法 / 实验 / 创新性（并行）→ 不足 → 模拟审稿 → 研究启发 → 自测。
- 三种阅读模式（速读、精读、审稿），可以自己增减模块。
- 模拟审稿可选单审稿人，或三位侧重点不同的审稿人加 AC（传播学版是责任编辑）汇总。
- 每个判断都要求模型附上原文引句，App 在论文文字里逐条核对：绿色表示核对到了，橙色表示有相近的句子，红色表示没找到。点击标签跳到原文并高亮那句话。
- 选中任意文字右键追问、摘录到笔记；在原文上框选图、表、公式让多模态模型讲解。

**两个学科版本**
- 计算机科学：按顶会审稿的标准（技术正确性、实验证据、创新性、可复现性）。
- 传播学：按期刊匿名评审的标准（理论对话、研究设计、测量与抽样、证据与替代解释、贡献与语境），适配定量、定性、计算和思辨性论文。
- 每篇论文可以单独切换。提示词在「设置 → 提示词」里可以直接修改和恢复默认。

**模型**
- OpenAI 兼容和 Anthropic 兼容两种协议，预置 MiniMax 订阅 Plan（国内 / 海外）、OpenAI、Claude、Gemini、DeepSeek、Kimi、通义、智谱、豆包、硅基流动、OpenRouter、Ollama，也可以填任意地址。
- 主力、快速、问答、多模态、备用五种用途分别指定模型和思考强度。
- MiniMax 订阅额度：可以查询；额度用尽时先查额度再决定，等到窗口重置后自动继续，或者切到备用模型。
- 参数不被接受时自动调整重试（`max_tokens`、`temperature`、思考强度），限流和网络错误自动退避重试。
- API Key 存在系统钥匙串里。

**导入**
- 把 PDF 拖进窗口或 Dock 图标；粘贴 arXiv、OpenReview 或 PDF 链接；CSV 清单（兼容 Zotero 导出的列，包括本地附件路径）。
- 知网：粘贴 EndNote、RefWorks、NoteExpress 或 GB/T 7714 格式的导出题录；之后把下载的 PDF 拖进来，会按文件名和标题自动对上题录。扫描版 PDF 用系统自带的文字识别（在本机完成）。CAJ 格式不支持。
- OpenReview：内置浏览器会话，第一次需要你完成人机验证，之后自动取回 PDF、评分、审稿意见和讨论。

**发现（计算机科学）**
- arXiv 任意分类最近 1、3、7 天的新论文（默认 cs.CV）。
- 顶会顶刊：检索 arXiv 上作者注明被录用的论文（CVPR、ICCV、ECCV、NeurIPS、ICML、ICLR、SIGGRAPH、TOG、TPAMI 等）。
- CVF 官方完整录用列表（CVPR、ICCV、WACV）。
- 本地关键词筛选，再让快速模型按你的研究方向打相关度并写一句话总结；选中的加入资料库或直接速读；可以导出简报。

**文件管理**
- 资料库是一个文件夹，位置可以改。每篇论文一个 `标题 [编号]` 文件夹：`paper.pdf`、`notes.md`、`analysis/各模块.md`、`chat.json`、`reviews.md` 等。
- 分析、笔记和全文文字很小，始终在本地。PDF 可以归档到一个文件夹（iCloud 云盘、同步盘、移动硬盘、NAS）或 WebDAV 网盘，也可以释放后按原始链接重新下载。
- 可以设本地 PDF 总大小上限，超出时自动处理最久没打开的。手动导入的、做过标注的唯一副本不会被自动删除。
- PDF 不在本地时，带读、问答和引文核验照常可用；打开原文时自动取回。

## 开发

```bash
swift run devtool                 # 核心逻辑自测（151 项，用进程内的模拟模型服务，不联网）
swift run devtool --sections F.pdf   # 查看某个 PDF 的章节识别结果
swift run devtool --icon          # 重新生成图标
```

没有完整 Xcode 时，`swift build` / `swift run` 需要加 `--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`（原因同上）。PDF 相关的自测需要在 `_tmp/fixtures/` 下放测试用的 PDF，文件名见 `Sources/devtool/Checks.swift`。

```
Sources/PaperCore/     不依赖界面的逻辑：存储、PDF 解析与文字识别、引文核验、模型客户端、带读流程、文件管理、发现
Sources/PaperReader/   SwiftUI 界面
Sources/devtool/       自测、演示数据、图标生成
Resources/prompts/     提示词：cs/ 和 comm/ 是两个学科版本，根目录下的是共用的
```

## 说明

- 论文内容只会发给你自己配置的模型服务。审稿中的未公开稿件请先确认会议或期刊是否允许使用第三方模型。
- 模型的分析可能出错，引文核验只能确认"这句话在原文里"，不能确认模型的解读是对的。

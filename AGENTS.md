# 项目约定

- 构建：`./build.sh`。只装了命令行工具时，`swift build` / `swift run` 要加 `--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`（macOS 27 SDK 的 SwiftUI `@State` 宏在命令行工具下编不过）。
- 自测：`swift run --sdk <上面的 SDK> devtool`，改了 `Sources/PaperCore` 之后必须全绿。没有 XCTest，测试写在 `Sources/devtool/*Checks.swift`。
- 界面自检：`PAPER_DATA_DIR=<演示库> PAPER_NO_KEYCHAIN=1 PAPER_SNAPSHOT=<目录>` 启动 App，会把窗口渲染成图片后退出；加 `PAPER_SHOW_SETTINGS=1 PAPER_SETTINGS_TAB=model|reading|prompts|storage` 同时渲染设置窗口，`PAPER_SHEET=discover` 渲染找论文窗口。`swift run devtool --demo <目录>` 生成演示库。
- 内存实测用 `footprint <pid>`（活动监视器的"内存"口径），不要用 RSS；注意 `$!` 拿到的可能是 env 包装进程，用 `pgrep -f` 找 App 的 pid。
- 逻辑放 `PaperCore`（不依赖 SwiftUI），界面放 `PaperReader`。不引入第三方依赖，不使用 WebView 渲染内容。
- 自测里不要访问真实钥匙串和真实网络：用 `MemorySecrets` 和 `MockLLM.session()`。
- 提示词在 `Resources/prompts/`，只有一套，不分学科。每篇论文的评审身份由 `_persona.md` 那一步生成（`Sources/PaperCore/Persona.swift`），模块提示词里不要写死学科。
- `devtool --caps`（不读钥匙串）列出各用途的模型支持哪些思考强度、实际发什么；`--caps --keys` 再向服务商的模型列表接口确认；`--probe <用途>` 逐档发极短的请求看服务端接受哪些档位；`--vision` 给读论文和对话的模型各发一张小图，看能不能读图。模型能力的内置摘录在 `Sources/PaperCore/ModelCaps.swift`，新增模型时按官方文档补充。
- API Key 由 `FileSecrets` 存在 `~/Library/Application Support/com.wenjune.paperreader/secrets.json`（0600）。第一次运行时会从旧的钥匙串条目迁移一次（这一次可能弹授权窗口），之后不再访问钥匙串。`devtool --live / --ask / --dig / --find / --quota / --caps --keys / --probe` 读的也是这个文件。
- 代码注释和界面文案用中文。
- 模型只有两个用途：读论文（roles["strong"]）和对话（roles["chat"]，可空），外加备用（roles["backup"]，额度用尽时自动切换、恢复后切回，见 `Engine.call`）。fast、vision 由 `AppConfig.role(_:)` 推出来，不要再在界面上加单独的用途。
- 云端同步在 `Sources/PaperCore/CloudSync.swift`：同步记录在资料库的 `.sync/state.json`（上传过的文件的大小和修改时间、只在云端的论文），云端结构和本地资料库一致。对论文发起任何任务前，`Engine.start` 会先 `ensureLocal` 把只在云端的论文取回。`devtool --sync` 用真实配置同步并下载回来比对（不删本地文件）；devtool 不读 App 的资料库位置设置，要用 `PAPER_DATA_DIR` 指定，否则会用默认位置。
- 版本号在 `VERSION`，构建时写进 Info.plist；发布用 `./release.sh`（测试版）或 `./release.sh --stable`，更新说明写在 `CHANGELOG.md`。App 内更新逻辑在 `Sources/PaperCore/Updater.swift`：查 GitHub Releases，下载 `PaperReader-<版本>-arm64.zip`，核对 Bundle ID 和版本号后用脚本替换并重启。安装包文件名必须保持这个格式。
- CI：`.github/workflows/ci.yml`，每次推送到 main 都会下载测试 PDF、跑 `swift run devtool` 和 `./build.sh`。
- 签名：本机钥匙串里有自签名证书"PaperReader Local Signing"时，`build.sh` 默认用它签名（每次构建身份一致）；证书备份在 `~/Library/Application Support/com.wenjune.paperreader/signing/`。App 内更新会核对新版本是同一个证书签的。
- 模型调用超过 `LLMClient.idleLimit`（180 秒）没有任何数据就当作卡住，只重试一次，之后交给备用模型。

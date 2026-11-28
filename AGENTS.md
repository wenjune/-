# 项目约定

- 构建：`./build.sh`。只装了命令行工具时，`swift build` / `swift run` 要加 `--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`（macOS 27 SDK 的 SwiftUI `@State` 宏在命令行工具下编不过）。
- 自测：`swift run --sdk <上面的 SDK> devtool`，改了 `Sources/PaperCore` 之后必须全绿。没有 XCTest，测试写在 `Sources/devtool/*Checks.swift`。
- 界面自检：`PAPER_DATA_DIR=<演示库> PAPER_NO_KEYCHAIN=1 PAPER_SNAPSHOT=<目录>` 启动 App，会把窗口渲染成图片后退出；`swift run devtool --demo <目录>` 生成演示库。
- 逻辑放 `PaperCore`（不依赖 SwiftUI），界面放 `PaperReader`。不引入第三方依赖，不使用 WebView 渲染内容。
- 自测里不要访问真实钥匙串和真实网络：用 `MemorySecrets` 和 `MockLLM.session()`。
- 提示词在 `Resources/prompts/`：`cs/`、`comm/` 是学科版本，模块 id 在两个版本里必须一致。
- 代码注释和界面文案用中文。

// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PaperReader",
    platforms: [.macOS(.v14)],
    targets: [
        // 纯逻辑：存储、PDF 解析、引文核验、模型客户端、带读流程。不依赖 SwiftUI，方便自测。
        .target(name: "PaperCore", path: "Sources/PaperCore"),
        // SwiftUI 界面
        .executableTarget(name: "PaperReader", dependencies: ["PaperCore"], path: "Sources/PaperReader"),
        // 开发期自测与图标生成（不打包进 .app）。纯 CommandLineTools 没有 XCTest，所以不用 swift test。
        .executableTarget(name: "devtool", dependencies: ["PaperCore"], path: "Sources/devtool"),
    ]
)

import Foundation
import PaperCore

// 开发期自测。运行：
//   swift run devtool                核心逻辑自测（不联网）
//   swift run devtool --sections F   打印某个 PDF 的章节切分结果
//   swift run devtool --icon         生成 App 图标

let args = Array(CommandLine.arguments.dropFirst())

if args.first == "--sections" {
    for f in args.dropFirst() { Checks.printSections(f) }
    exit(0)
}
if args.first == "--icon" {
    exit(0)
}
await Checks.runAll()

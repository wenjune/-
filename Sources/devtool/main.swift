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
    let ok = IconMaker.make()
    print(ok ? "图标已生成：Resources/AppIcon/AppIcon.icns" : "图标生成失败")
    exit(ok ? 0 : 1)
}
if args.first == "--demo", args.count > 1 {
    await Checks.demo(args[1])
    exit(0)
}
if args.first == "--dig", args.count >= 3 {
    await Checks.liveDig(args[1], args[2])
    exit(0)
}
if args.first == "--find", args.count >= 2 {
    await Checks.liveFind(args[1])
    exit(0)
}
if args.first == "--caps" {
    await Checks.liveCaps(useKeys: args.count > 1 && args[1] == "--keys")
    exit(0)
}
if args.first == "--probe", args.count >= 2 {
    await Checks.liveProbe(args[1])
    exit(0)
}
if args.first == "--vision" {
    await Checks.liveVision()
    exit(0)
}
if args.first == "--sync" {
    await Checks.liveSync()
    exit(0)
}
if args.first == "--update-check" {
    await Checks.liveUpdate()
    exit(0)
}
if args.first == "--quota" {
    await Checks.liveQuota()
    exit(0)
}
if args.first == "--ask" {
    await Checks.liveAsk(Array(args.dropFirst()))
    exit(0)
}
if args.first == "--live" {
    await Checks.live(args.count > 1 ? args[1] : "brief", paper: args.count > 2 ? args[2] : "")
    exit(0)
}
await Checks.runAll()

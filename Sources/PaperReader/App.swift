import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct PaperReaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var state = AppState(secrets: ProcessInfo.processInfo.environment["PAPER_NO_KEYCHAIN"] == nil ? FileSecrets() : MemorySecrets())

    var body: some Scene {
        Window("论文带读助手", id: "main") {
            RootView().environmentObject(state)
                .onAppear {
                    delegate.state = state
                    state.engine.openReviewFetch = { forum, wantPDF, log in
                        try await OpenReviewSession.shared.fetch(forumID: forum, wantPDF: wantPDF, log: log)
                    }
                    delegate.selfTestIfRequested()
                }
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { Task { await state.checkForUpdates(manual: true) } }
            }
            CommandGroup(replacing: .newItem) {
                Button("导入论文…") { state.sheet = .importer }.keyboardShortcut("i")
                Button("全库搜索…") { state.sheet = .search }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("打标签…") { state.openTags() }.keyboardShortcut("t")
                Button("检查所有论文的来源和等级") { state.engine.identifyVenues(nil, force: true) }
                Button("关闭当前标签页") { if let c = state.currentID { state.closeTab(c) } }.keyboardShortcut("w", modifiers: [.command, .shift])
                Button("找论文…") { state.discoverSource = "find"; state.sheet = .discover }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandMenu("带读") {
                Button("一键带读") { state.runPipeline() }.keyboardShortcut("r")
                Button("上一步") { state.stepTab(-1) }.keyboardShortcut("[")
                Button("下一步") { state.stepTab(1) }.keyboardShortcut("]")
                Divider()
                Button("上一篇") { state.stepPaper(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("下一篇") { state.stepPaper(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Divider()
                Button("显示或隐藏原文") { state.togglePDF() }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("框选图表提问") { if !state.showPDF { state.togglePDF() }; state.regionMode = true }.keyboardShortcut("g", modifiers: [.command, .shift])
                Divider()
                Button("存储管理…") { state.sheet = .storage }
            }
        }
        Settings { SettingsView().environmentObject(state) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var state: AppState?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// 把 PDF 拖到 Dock 图标上
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in urls.filter { $0.pathExtension.lowercased() == "pdf" }.forEach { self.state?.importFile($0) } }
    }

    /// 开发自检：PAPER_SNAPSHOT=目录 时把主窗口渲染成图片后退出；PAPER_OPENREVIEW_TEST=论文id 时在后台试一次 OpenReview 获取
    @MainActor func selfTestIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["PAPER_LIGHT"] != nil { NSApp.appearance = NSAppearance(named: .aqua) }
        if let pid = env["PAPER_OPEN"], let state {
            state.selection = [pid]
            state.open(pid, tab: env["PAPER_TAB"])
            if (env["PAPER_SHOW_PDF"] != nil) != state.showPDF { state.togglePDF() }
            if let p = env["PAPER_CITE_PAGE"].flatMap(Int.init), let q = env["PAPER_CITE_QUOTE"], let pages = state.pages {
                let c = pages.check(Citation(page: p, label: "", quote: q))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { state.jump(CiteTarget(page: c.page, range: c.range, found: c.range != nil)) }
            }
        }
        if env["PAPER_SHEET"] == "discover" { state?.sheet = .discover }
        // 自检：启动后相当于点一次"AI 整理"
        if env["PAPER_TEST_ACTION"] == "organize" { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak state] in state?.organize() } }
        if env["PAPER_SHOW_SETTINGS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                // 设置窗口的菜单项在应用菜单里，直接触发它
                if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
        }
        if let dir = env["PAPER_SNAPSHOT"] {
            // 界面自检：PAPER_WINDOW_SIZE=宽x高 把主窗口调到指定大小，检查小窗口下有没有挤出、截断
            if let sz = env["PAPER_WINDOW_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), sz.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if let w = NSApp.windows.first(where: { $0.isVisible }) { w.setContentSize(NSSize(width: sz[0], height: sz[1])) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(env["PAPER_SNAPSHOT_DELAY"] ?? "") ?? 2.5)) {
                for (i, w) in NSApp.windows.enumerated() where w.isVisible {
                    guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                    v.cacheDisplay(in: v.bounds, to: rep)
                    // 视图本身不带窗口底色，补上再保存
                    let img = NSImage(size: v.bounds.size)
                    img.lockFocus()
                    NSColor.windowBackgroundColor.setFill()
                    v.bounds.fill()
                    rep.draw(in: v.bounds)
                    img.unlockFocus()
                    if let tiff = img.tiffRepresentation, let out = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? out.write(to: URL(fileURLWithPath: dir).appendingPathComponent("window\(i).png"))
                    }
                }
                // 记录原文面板的状态，确认引文跳转真的生效了
                func find(_ v: NSView) -> ReaderPDFView? { (v as? ReaderPDFView) ?? v.subviews.lazy.compactMap(find).first }
                if let pv = NSApp.windows.compactMap({ $0.contentView.flatMap(find) }).first, let doc = pv.document {
                    let page = pv.currentPage.map { doc.index(for: $0) + 1 } ?? 0
                    let hl = pv.highlightedSelections?.first?.string ?? ""
                    try? "pdf_pages=\(doc.pageCount) current_page=\(page) highlight=\(hl.prefix(60))\n".write(to: URL(fileURLWithPath: dir).appendingPathComponent("pdf.txt"), atomically: true, encoding: .utf8)
                }
                if self.state?.sheet != nil { exit(0) }   // 开着弹窗时正常退出会被拦住
                NSApp.terminate(nil)
            }
        }
        if let forum = env["PAPER_OPENREVIEW_TEST"], let out = env["PAPER_OPENREVIEW_OUT"] {
            Task { @MainActor in
                var lines: [String] = []
                do {
                    let p = try await OpenReviewSession.shared.fetch(forumID: forum, wantPDF: true, interactive: false) { lines.append($0) }
                    let r = OpenReviewFormat.format(notesJSON: p.notesJSON, forumID: forum)
                    lines.append("OK title=\(r?.title ?? "-") scores=\(r?.scores ?? "-") reviews=\(r?.reviewCount ?? 0) pdf=\(p.pdf?.count ?? 0)")
                } catch { lines.append("FAIL \(error.localizedDescription)") }
                try? lines.joined(separator: "\n").write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @State private var showJobs = false

    var body: some View {
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 420)
        } detail: {
            Group {
                if state.detail != nil { PaperView() } else { WelcomeView() }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { state.sheet = .importer } label: { Label("导入", systemImage: "plus") }.help("导入论文（⌘I）")
            }
            ToolbarItemGroup {
                if let pid = state.currentID, state.detail != nil {
                    if state.engine.activeRun(pid, "pipeline") == nil {
                        Menu {
                            ForEach(state.config.modes) { m in Button("\(m.name)（\(m.modules.count) 个模块）") { state.runPipeline(mode: m.id) } }
                            Divider()
                            Button("全部重新生成") { state.runPipeline(force: true) }
                        } label: { Label("一键带读", systemImage: "play.fill") } primaryAction: { state.runPipeline() }
                            .help("按「\(state.config.mode(state.config.defaultMode).name)」模式带读，已生成的模块会跳过（⌘R）")
                    }
                    Button { state.togglePDF() } label: { Label("原文", systemImage: "doc.richtext") }.help("显示或隐藏原文（⇧⌘P）")
                    Menu {
                        Button("编辑论文信息…") { state.sheet = .editMeta }
                        Button("重新获取全文") { state.fetchText() }.disabled(state.detail?.hasText == true)
                        Button("导出 Markdown") { state.export([pid]) }
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([state.store.paperDir(pid)]) }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }
                }
                Button { state.sheet = .compare } label: { Label("对比", systemImage: "square.split.2x1") }.help("多篇对比")
                Button { showJobs.toggle() } label: {
                    Label("任务", systemImage: state.engine.activeCount > 0 ? "arrow.triangle.2.circlepath.circle.fill" : "list.bullet.circle")
                }
                .help("后台任务").popover(isPresented: $showJobs) { JobsPopover().environmentObject(state) }
            }
        }
        .sheet(item: $state.sheet) { kind in
            Group {
                switch kind {
                case .importer: ImportSheet()
                case .compare: CompareSheet()
                case .search: SearchSheet()
                case .storage: StorageSheet()
                case .editMeta: EditMetaSheet()
                case .discover: DiscoverSheet()
                case .tags: TagsSheet()
                }
            }.environmentObject(state)
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast {
                Text(t).font(.callout).padding(.horizontal, 14).padding(.vertical, 9).foregroundStyle(.white)
                    .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 9)).padding(.bottom, 46).frame(maxWidth: 520)
                    .onTapGesture { state.toast = nil }.transition(.opacity)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        if url.pathExtension.lowercased() == "csv", let s = try? String(contentsOf: url, encoding: .utf8) {
                            state.importRows(CSVImport.parse(s), fetch: state.config.autoFetch, run: false)
                        } else { state.importFile(url) }
                    }
                }
            }
            return true
        }
    }
}

struct WelcomeView: View {
    @EnvironmentObject var state: AppState
    static let steps: [(String, String)] = [
        ("配置模型", "在设置里粘贴一个 API Key 就能用：自动识别服务商、选好模型和支持的思考强度。支持 MiniMax、DeepSeek、OpenAI、Claude、Gemini、Kimi、通义、智谱等，以及任何兼容 OpenAI 或 Anthropic 协议的服务。"),
        ("找论文、导入论文", "左上角「找论文」：输入标题、链接或一段研究要求，大模型联网检索并筛选。也可以把 PDF 拖进窗口，或导入知网、Zotero 的题录。"),
        ("由浅入深地读", "速读 → 思想与方法 → 启发。每一步先通读、再撰写、最后核对和原文是否一致；阅读目的决定写得概括还是精细，启发会结合你的研究方向。需要评审时再用后面的「审稿评价」。"),
        ("对照原文", "每个判断都附原文引句并自动核对：绿色表示核对到了，红色表示可能是模型编的。点击跳到原文并高亮那句话。"),
        ("批注与追问", "在原文上选中文字就能高亮、写批注、翻译（译过的句子会记住）；可以翻译全文并保留版式，扫描件自动加文字层；分析下方的问答框可以随时追问。"),
        ("多设备同步", "设置云存储（如坚果云）后，论文、分析、笔记、批注都自动同步，多台设备填同一个地址就像登录了同一个账号；本地只是缓存。"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("论文带读助手").font(.largeTitle.weight(.semibold))
            Text("以审稿人的视角逐篇深读论文。").foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                ForEach(Array(Self.steps.enumerated()), id: \.0) { i, s in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(i + 1)  \(s.0)").font(.headline)
                        Text(s.1).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12).frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            HStack {
                SettingsLink { Text(state.config.isConfigured ? "模型设置" : "第一步：配置模型") }
                Button("导入论文…") { state.sheet = .importer }
            }
            Spacer()
        }.padding(30).frame(maxWidth: 940, alignment: .leading)
    }
}

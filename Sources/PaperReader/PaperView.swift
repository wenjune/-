import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

struct PaperView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                HeaderView()
                StepBar()
                Divider()
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 420)
            if state.showPDF { PDFPane().frame(minWidth: 340, idealWidth: 560) }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in state.importFile(url, into: state.detail?.hasText == true ? nil : state.currentID) }
            }
            return true
        }
    }

    @ViewBuilder var content: some View {
        switch state.tab {
        case "chat": ChatTab()
        case "notes": NotesTab()
        case "reviews": ReviewsTab()
        default: ModuleTab()
        }
    }
}

struct Chip: View {
    var text: String
    var color: Color = .secondary
    var body: some View {
        Text(text).font(.caption).padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule()).foregroundStyle(color)
    }
}

struct HeaderView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let d = state.detail, let pid = state.currentID {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(d.meta.title).font(.system(size: 21, weight: .bold, design: .serif)).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button { state.toggleStar(pid) } label: { Image(systemName: d.meta.starred == true ? "star.fill" : "star") }
                        .buttonStyle(.borderless).foregroundStyle(d.meta.starred == true ? .yellow : .secondary).help("星标")
                }
                HStack(spacing: 6) {
                    if d.hasText {
                        Chip(text: "全文 \(d.nPages) 页", color: .green)
                        if d.isPDF, d.pdfState != "local" { Chip(text: d.pdfState == "archived" ? "PDF 在云端" : d.pdfState == "released" ? "PDF 已释放" : "无 PDF", color: .blue) }
                    } else { Chip(text: "缺全文", color: .orange) }
                    Menu(Field.name(d.meta.field ?? state.config.defaultField)) {
                        ForEach(Field.all) { f in Button(f.name + "：" + f.hint) { state.setField(pid, f.id) } }
                    }.menuStyle(.borderlessButton).fixedSize().font(.caption).help("学科版本：决定带读用哪一套提示词和评审标准")
                    if !d.meta.score.isEmpty { Chip(text: "评分 \(d.meta.score)") }
                    if !d.meta.venue.isEmpty { Chip(text: d.meta.venue) }
                    ForEach(d.meta.tags, id: \.self) { Chip(text: $0) }
                    if d.usage.input + d.usage.output > 0 { Chip(text: "\(kilo(d.usage.input)) / \(kilo(d.usage.output)) tok").help("已用 token（输入 / 输出）") }
                    if !d.meta.url.isEmpty, let u = URL(string: d.meta.url) { Link("原始链接", destination: u).font(.caption) }
                    Spacer()
                }
                if let run = state.engine.activeRun(pid, "pipeline") { PipelineLine(run: run) }
                else if let run = state.engine.activeRun(pid, "fetch") ?? state.engine.activeRun(pid, "openreview") { FetchLine(run: run) }
                if !d.meta.note.isEmpty { Text(d.meta.note).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 10)
            .background(LinearGradient(colors: [Color.accentColor.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom))
        }
    }

    func kilo(_ n: Int) -> String { n >= 10000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)" }
}

struct PipelineLine: View {
    @ObservedObject var run: LiveRun
    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(run.done), total: Double(max(run.total, 1))).frame(width: 140)
            Text(run.total == 0 ? (run.log.last ?? "准备中…") : "一键带读 \(run.done)/\(run.total)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button("停止") { run.cancel() }.controlSize(.small)
        }
    }
}

struct FetchLine: View {
    @ObservedObject var run: LiveRun
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(run.log.last ?? run.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button("取消") { run.cancel() }.controlSize(.small)
        }
    }
}

struct StepBar: View {
    @EnvironmentObject var state: AppState
    static let primary = ["brief", "method", "experiments", "weaknesses", "review"]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    // 常用的几步直接显示，其余收进"更多"
                    ForEach(state.modules.filter { Self.primary.contains($0.id) }) { m in step(m.id, m.title, icon(m.id)) }
                    Menu {
                        ForEach(state.modules.filter { !Self.primary.contains($0.id) }) { m in
                            Button { state.setTab(m.id) } label: { Label(m.title, systemImage: state.detail?.results[m.id] != nil ? "checkmark.circle" : "circle") }
                        }
                    } label: {
                        Text(state.modules.first { $0.id == state.tab && !Self.primary.contains($0.id) }?.title ?? "更多").font(.callout)
                    }.menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 6)
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    ForEach(AppState.extraTabs, id: \.0) { id, title in step(id, title + badge(id), nil) }
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            .onChange(of: state.tab) { _, t in withAnimation { proxy.scrollTo(t, anchor: .center) } }
        }
    }

    func badge(_ id: String) -> String {
        guard let d = state.detail else { return "" }
        if id == "chat", !d.chat.isEmpty { return " \(d.chat.count / 2)" }
        if id == "reviews", !d.reviews.isEmpty { return " ●" }
        if id == "notes", !d.notes.isEmpty { return " ●" }
        return ""
    }

    func icon(_ mid: String) -> (String, Color)? {
        guard let d = state.detail, let pid = state.currentID else { return nil }
        if state.engine.activeRun(pid, mid) != nil { return ("circle.dotted", .orange) }
        guard d.results[mid] != nil else { return ("circle", .secondary.opacity(0.5)) }
        if d.progress.read.contains(mid) { return ("checkmark.circle.fill", .green) }
        if d.stale.contains(mid) { return ("exclamationmark.circle", .orange) }
        return ("circle.fill", .accentColor)
    }

    func step(_ id: String, _ title: String, _ icon: (String, Color)?) -> some View {
        let on = state.tab == id
        return Button { state.setTab(id) } label: {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon.0).font(.system(size: 9)).foregroundStyle(on ? .white : icon.1) }
                Text(title).font(.callout)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(on ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.06)), in: Capsule())
            .foregroundStyle(on ? .white : .primary)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).id(id)
    }
}

// MARK: - 模块内容

struct ModuleTab: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        if let pid = state.currentID, let d = state.detail, let m = state.modules.first(where: { $0.id == state.tab }) ?? state.modules.first {
            let run = state.engine.activeRun(pid, m.id)
            VStack(spacing: 0) {
                if let run {
                    LiveModule(run: run, identity: "\(pid)/\(m.id)/live")
                } else if let r = d.results[m.id] {
                    resultView(pid, m, r, stale: d.stale.contains(m.id))
                } else {
                    empty(pid, d, m)
                }
                Divider()
                QuickAsk(pid: pid, context: m.title)
                Divider()
                footer(d, m, hasResult: d.results[m.id] != nil, running: run != nil)
            }
        }
    }

    func resultView(_ pid: String, _ m: ModuleDef, _ r: ModuleResult, stale: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(metaLine(r)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let st = state.pages?.stats(CiteParser.extract(r.text).cites), st.total > 0 {
                    Text("引文 \(st.total)：核对到 \(st.exact)" + (st.approx > 0 ? "，相近 \(st.approx)" : "") + (st.missing > 0 ? "，未找到 \(st.missing)" : ""))
                        .font(.caption).foregroundStyle(st.missing > 0 ? .orange : .secondary)
                        .help("绿色标签：原文中核对到了这句话。橙色：有相近的句子。红色：没有找到，可能是模型编造或改写的。点击标签跳到原文。")
                }
                if stale { Text("前置模块已更新，建议重新生成").font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r.text, forType: .string); state.show("已复制 Markdown") }
                Menu("重新生成") {
                    Button("按默认设置") { state.runModule(m.id) }
                    Button("用主力模型") { state.runModule(m.id, role: "strong") }
                    Button("用快速模型") { state.runModule(m.id, role: "fast") }
                    if (state.config.roles["backup"]?.model ?? "").isEmpty == false { Button("用备用模型") { state.runModule(m.id, role: "backup") } }
                }.fixedSize()
            }
            .controlSize(.small).padding(.horizontal, 20).padding(.vertical, 5)
            MarkdownView(source: .doc(r.text, streaming: false), pages: state.pages, identity: "\(pid)/\(m.id)",
                         onCite: state.jump, onAsk: state.ask, onExcerpt: { state.excerpt($0) })
        }
    }

    func metaLine(_ r: ModuleResult) -> String {
        var parts = ["\(r.meta.provider) / \(r.meta.model)"]
        if r.meta.seconds > 0 { parts.append("\(Int(r.meta.seconds)) 秒") }
        if r.meta.usage.input > 0 { parts.append("\(r.meta.usage.input)+\(r.meta.usage.output) tok") }
        if r.meta.truncated { parts.append("全文按章节截取") }
        if r.meta.style == "panel" { parts.append("三位审稿人 + AC") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder func empty(_ pid: String, _ d: PaperDetail, _ m: ModuleDef) -> some View {
        VStack(spacing: 12) {
            Spacer()
            if !d.hasText {
                Image(systemName: "arrow.down.doc").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("还没有全文").font(.headline)
                Text("点「获取全文」自动下载（原链接 → OpenReview 内置浏览器 → 按标题检索 arXiv），\n或者把 PDF 拖到这个窗口里。").multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button("获取全文") { state.fetchText() }.disabled(state.engine.activeRun(pid, "fetch") != nil)
                    Button("选择文件…") { pickFile() }
                }
            } else if m.needsReviews, d.reviews.isEmpty {
                Text("需要真实审稿意见").font(.headline)
                Text("在「真实审稿」里从 OpenReview 获取或粘贴审稿意见，然后回来生成对照分析。").foregroundStyle(.secondary)
                Button("去获取") { state.setTab("reviews") }
            } else {
                Text(m.desc).font(.headline).multilineTextAlignment(.center)
                let missing = m.deps.filter { d.results[$0] == nil }.compactMap { id in state.modules.first { $0.id == id }?.title }
                if !missing.isEmpty { Text("建议先生成：\(missing.joined(separator: "、"))（会作为参考输入）").foregroundStyle(.secondary) }
                if m.id == "review" { Text(state.config.reviewStyle == "panel" ? "当前是三位审稿人 + AC 汇总（可在设置里改）" : "当前是单审稿人（可在设置里改成三位审稿人 + AC）").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("生成本模块") { state.runModule(m.id) }.keyboardShortcut(.defaultAction)
                    Button("一键带读") { state.runPipeline() }
                }
            }
            Spacer()
        }.padding(30).frame(maxWidth: .infinity)
    }

    func footer(_ d: PaperDetail, _ m: ModuleDef, hasResult: Bool, running: Bool) -> some View {
        let i = state.modules.firstIndex(of: m) ?? 0
        let prev = i > 0 ? state.modules[i - 1] : nil, next = i + 1 < state.modules.count ? state.modules[i + 1] : nil
        return HStack {
            if let prev { Button("← \(prev.title)") { state.setTab(prev.id) } }
            Spacer()
            if let next {
                Button((hasResult ? "已读，" : "跳过，") + "下一步：\(next.title) →") {
                    if hasResult { state.markRead(m.id) }
                    state.setTab(next.id)
                }.keyboardShortcut(.return, modifiers: .command)
            } else {
                Button("完成本篇，读下一篇") {
                    if hasResult { state.markRead(m.id, finish: true) }
                    state.stepPaper(1, unfinishedOnly: true)
                }.keyboardShortcut(.return, modifiers: .command)
            }
        }.padding(.horizontal, 20).padding(.vertical, 8)
    }

    func pickFile() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.pdf, .plainText]
        if p.runModal() == .OK, let u = p.url { state.importFile(u, into: state.currentID) }
    }
}

struct LiveModule: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun
    var identity: String
    @State private var showThink = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !run.think.isEmpty { Toggle("思考过程", isOn: $showThink).toggleStyle(.button) }
                Button("停止") { run.cancel() }
            }.controlSize(.small).padding(.horizontal, 20).padding(.vertical, 5)
            if showThink, !run.think.isEmpty {
                ScrollView { Text(run.think.suffix(4000)).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20) }
                    .frame(maxHeight: 130).background(Color.secondary.opacity(0.06))
            }
            MarkdownView(source: .doc(run.text, streaming: true), pages: state.pages, identity: identity, onCite: state.jump)
        }
    }

    var status: String {
        if let until = run.waitingUntil { return "订阅额度已用尽，等到 \(until.formatted(date: .omitted, time: .shortened)) 重置后自动继续" }
        return [run.model, run.log.last ?? "排队中…"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - 问答、笔记、真实审稿

struct ChatTab: View {
    @EnvironmentObject var state: AppState
    @State private var input = ""

    var body: some View {
        if let pid = state.currentID, let d = state.detail {
            VStack(spacing: 0) {
                if let run = state.engine.activeRun(pid, "chat") {
                    LiveChat(run: run, msgs: d.chat, dir: state.store.paperDir(pid), pid: pid)
                } else if d.chat.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Text("就这篇论文提问").font(.headline)
                        Text("回答会带着全文和已有分析，并标注出处。\n在分析或原文里选中文字后右键，可以针对那段话追问；在原文上框选图表可以让模型讲解。").multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Spacer()
                    }.frame(maxWidth: .infinity)
                } else {
                    MarkdownView(source: .chat(d.chat, live: nil, note: "", dir: state.store.paperDir(pid)), pages: state.pages, identity: "\(pid)/chat",
                                 onCite: state.jump, onAsk: state.ask, onExcerpt: { state.excerpt($0) })
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    if !state.quote.isEmpty {
                        HStack(alignment: .top) {
                            Text(state.quote).font(.caption).lineLimit(3).foregroundStyle(.secondary)
                            Spacer()
                            Button { state.quote = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless)
                        }.padding(6).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack { ForEach(state.config.quickAsks, id: \.self) { q in Button(q) { send(q) }.controlSize(.small).buttonStyle(.bordered) } }
                    }
                    HStack(alignment: .bottom) {
                        TextField("直接问，口语也行。回车发送，⌥ + 回车换行", text: $input, axis: .vertical).lineLimit(1...5).textFieldStyle(.roundedBorder)
                            .onSubmit { send(input) }
                        Button("发送") { send(input) }.keyboardShortcut(.return, modifiers: .command).disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                        if !d.chat.isEmpty {
                            Button("清空") { state.store.saveChat(pid, []); state.reloadDetail() }
                        }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 8)
            }
        }
    }

    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        state.sendChat(t)
        input = ""
    }
}

struct LiveChat: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun
    var msgs: [ChatMsg]
    var dir: URL
    var pid: String

    var body: some View {
        MarkdownView(source: .chat(msgs + [ChatMsg(role: "user", content: "（正在回答上一个问题…）")], live: run.text, note: run.model, dir: dir),
                     pages: state.pages, identity: "\(pid)/chat", onCite: state.jump)
    }
}

struct NotesTab: View {
    @EnvironmentObject var state: AppState
    @State private var text = ""
    @State private var loaded = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("自动保存为论文文件夹里的 notes.md，支持 Markdown。在分析或原文里选中文字后右键可以摘录到这里。").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text).font(.system(size: 14)).scrollContentBackground(.hidden)
                .padding(8).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: text) { _, t in if t != state.detail?.notes { state.saveNotes(t) } }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .onAppear(perform: load)
        .onChange(of: state.currentID) { _, _ in load() }
        .onChange(of: state.detail?.notes) { _, n in if let n, n != text { text = n } }
    }

    func load() { text = state.detail?.notes ?? "" }
}

struct ReviewsTab: View {
    @EnvironmentObject var state: AppState
    @State private var text = ""
    @State private var editing = false

    var body: some View {
        if let pid = state.currentID, let d = state.detail {
            let isOR = CSVImport.openReviewID(d.meta.url) != nil
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if isOR {
                        Button("从 OpenReview 获取审稿意见") { state.engine.fetchReviews(pid); state.syncBusy() }
                            .disabled(state.engine.activeRun(pid, "openreview") != nil)
                    }
                    Button(editing ? "保存" : (d.reviews.isEmpty ? "手动粘贴" : "编辑")) {
                        if editing { state.saveReviews(text) } else { text = d.reviews }
                        editing.toggle()
                    }
                    Spacer()
                    Button("生成「真实审稿对照」") { state.setTab("realreview"); state.runModule("realreview") }.disabled(d.reviews.isEmpty || !d.hasText)
                }
                if editing {
                    Text("在浏览器打开论文的 OpenReview 页面，展开全部评论后全选复制，粘贴到下面即可，不用整理格式。").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $text).font(.system(size: 13)).scrollContentBackground(.hidden)
                        .padding(8).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                } else if d.reviews.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Text(isOR ? "点上面的按钮，App 会用内置浏览器从 OpenReview 取回评分、审稿意见、作者回复和讨论。\n第一次可能会弹出窗口，需要你完成一次人机验证。" : "这篇论文的链接不是 OpenReview 地址。可以手动粘贴审稿意见。")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Spacer()
                    }.frame(maxWidth: .infinity)
                } else {
                    MarkdownView(source: .doc(d.reviews, streaming: false), pages: nil, identity: "\(pid)/reviews", onAsk: state.ask, onExcerpt: { state.excerpt($0) })
                        .padding(.horizontal, -20)
                }
            }.padding(.horizontal, 20).padding(.vertical, 10)
        }
    }
}


/// 分析栏下面的短问答：就着正在看的内容随手问一句，回答显示在输入框上方；完整记录在「问答」里
struct QuickAsk: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var context: String
    @State private var input = ""
    @State private var showAnswer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let run = state.engine.activeRun(pid, "chat") {
                QuickAnswer(run: run)
            } else if showAnswer, let last = state.detail?.chat.last, last.role == "assistant" {
                HStack(alignment: .top) {
                    MarkdownView(source: .doc(last.content, streaming: false), pages: state.pages, identity: "quick/\(last.id)", onCite: state.jump).frame(maxHeight: 190)
                    Button { showAnswer = false } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).foregroundStyle(.secondary)
                }.background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(.secondary)
                TextField(state.quote.isEmpty ? "就这篇论文随手问一句…" : "针对选中的文字提问…", text: $input).textFieldStyle(.plain).onSubmit(send)
                if !input.isEmpty { Button("发送", action: send).controlSize(.small) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        }.padding(.horizontal, 20).padding(.vertical, 8)
    }

    func send() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        state.sendChat("（我正在看「\(context)」这一部分）" + t)
        input = ""
        showAnswer = true
    }
}

struct QuickAnswer: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun
    var body: some View {
        MarkdownView(source: .doc(run.text.isEmpty ? "思考中…" : run.text, streaming: true), pages: state.pages, identity: "quick/live", onCite: state.jump)
            .frame(maxHeight: 190).background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
}

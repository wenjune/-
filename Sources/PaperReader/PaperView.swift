import AppKit
import PaperCore
import SwiftUI
import UniformTypeIdentifiers

struct PaperView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HSplitView {
            GeometryReader { geo in
                VStack(spacing: 0) {
                    if state.openTabs.count > 1 { TabStrip() }
                    HeaderView()
                    StepBar()
                    Divider()
                    // 内容区占剩下的空间；内容自己的最小高度再大也不会把下面的问答栏挤出窗口
                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) { content.frame(maxWidth: .infinity, maxHeight: .infinity) }
                        .clipped()
                    ChatDock(total: geo.size.height)
                }
            }
            .frame(minWidth: 380)
            if state.showPDF { PDFPane().frame(minWidth: 360, idealWidth: 560) }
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
        case "notes": NotesTab()
        case "links": LinksTab()
        case "reviews": ReviewsTab()
        default: ModuleTab()
        }
    }
}

struct Chip: View {
    var text: String
    var color: Color = .secondary
    var body: some View {
        // 不换行：窄窗口下整颗标签换到下一行，而不是被压成一列一个字
        Text(text).font(.caption).lineLimit(1).fixedSize().padding(.horizontal, 7).padding(.vertical, 2)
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
                    ImportanceDots(level: d.meta.importance ?? 0, editable: true, size: 9) { state.setImportance([pid], $0) }.help("重要程度：点第几个就是几分，再点一次清除")
                    Button { state.toggleStar(pid) } label: { Image(systemName: d.meta.starred == true ? "star.fill" : "star") }
                        .buttonStyle(.borderless).foregroundStyle(d.meta.starred == true ? .yellow : .secondary).help("星标")
                }
                FlowLayout(spacing: 6) {
                    if d.hasText {
                        Chip(text: "全文 \(d.nPages) 页", color: .green)
                        if d.isPDF, d.pdfState != "local" { Chip(text: d.pdfState == "archived" ? "PDF 在云端" : d.pdfState == "released" ? "PDF 已释放" : "无 PDF", color: .blue) }
                    } else { Chip(text: "缺全文", color: .orange) }
                    PurposeMenu(pid: pid, current: d.meta.purpose ?? state.config.purpose).help("这次为什么读这篇论文。之后生成的分析和问答会按这个目的取舍内容；已经生成的不会变，需要的话重新生成")
                    ProfileMenu(pid: pid, current: d.meta.profile).help("读这篇论文时用哪份研究画像：「对你有什么用」和「启发」会按它来写。在设置 → 带读里新建和修改")
                    if !d.meta.score.isEmpty { Chip(text: "评分 \(d.meta.score)") }
                    if !d.meta.venue.isEmpty { Chip(text: d.meta.venue) }
                    ForEach(d.meta.tags, id: \.self) { Chip(text: $0) }
                    Button { state.openTags([pid]) } label: { Image(systemName: "tag").font(.caption) }.buttonStyle(.borderless).help("打标签（⌘T）")
                    if d.usage.input + d.usage.output > 0 { Chip(text: "\(kilo(d.usage.input)) / \(kilo(d.usage.output)) tok").help("已用 token（输入 / 输出）") }
                    if !d.meta.url.isEmpty, let u = URL(string: d.meta.url) { Link("原始链接", destination: u).font(.caption) }
                }
                if d.hasText { PersonaLine(pid: pid, persona: d.persona) }
                if let run = state.engine.activeRun(pid, "pipeline") { PipelineLine(run: run) }
                else if let run = state.engine.activeRun(pid, "local") ?? state.engine.activeRun(pid, "fetch") ?? state.engine.activeRun(pid, "openreview") { FetchLine(run: run) }
                if !d.summary.isEmpty {
                    // 速读第一节：这篇论文到底做了什么（200 字以内）
                    Text(String(d.summary.prefix(200)) + (d.summary.count > 200 ? "…" : "")).font(.callout).foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 6).padding(.horizontal, 10)
                        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                } else if !d.meta.note.isEmpty { Text(d.meta.note).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 10)
            .background(LinearGradient(colors: [Color.accentColor.opacity(0.07), .clear], startPoint: .top, endPoint: .bottom))
        }
    }

    func kilo(_ n: Int) -> String { n >= 10000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)" }
}

/// 阅读目的：快速阅读、学习论文、评审论文，或者自己写一个（写过的会保存，下次直接选）
/// 标题下面快速选研究画像
struct ProfileMenu: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var current: String?

    var body: some View {
        let active = state.config.profile(for: current)
        Menu("画像：" + (active.map { $0.name.isEmpty ? "未命名" : $0.name } ?? "无")) {
            ForEach(state.config.profiles) { p in
                Button((active?.id == p.id ? "✓ " : "　 ") + (p.name.isEmpty ? "未命名" : p.name) + (p.id == state.config.activeProfile ? "（默认）" : "")) { state.setProfile(pid, p.id == state.config.activeProfile ? nil : p.id) }
            }
            if !state.config.profiles.isEmpty {
                Divider()
                Button((active == nil ? "✓ " : "　 ") + "不使用画像") { state.setProfile(pid, "none") }
            }
            Divider()
            SettingsLink { Text(state.config.profiles.isEmpty ? "新建研究画像…" : "管理研究画像…") }
        }
        .menuStyle(.borderlessButton).fixedSize()
    }
}

struct PurposeMenu: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var current: String
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        Menu("目的：" + Purpose.get(current).name) {
            ForEach(Purpose.all) { p in Button(p.name) { state.setPurpose(pid, p.id) } }
            if !state.config.customPurposes.isEmpty {
                Divider()
                ForEach(state.config.customPurposes, id: \.self) { t in Button(t) { state.setPurpose(pid, t) } }
            }
            Divider()
            Button("自定义…") { draft = Purpose.get(current).isCustom ? current : ""; editing = true }
        }
        .menuStyle(.borderlessButton).fixedSize().font(.caption)
        .help("这次为什么读这篇论文。之后生成的分析和问答按这个目的取舍内容；已经生成的不会变，需要的话重新生成")
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("这次读这篇论文是为了什么？").font(.headline)
                TextField("例如：找可以借鉴的问卷量表；看它的数据集能不能用在我的研究里", text: $draft, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
                Text("写过的目的会保存在目的菜单里，下次直接选；在设置里可以删除。").font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Button("取消") { editing = false }; Button("使用") { state.setPurpose(pid, draft); editing = false }.keyboardShortcut(.defaultAction).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty) }
            }.padding(14).frame(width: 420)
        }
    }
}

/// 标题下方的一行：AI 用什么身份读这篇论文。点开可以看完整的设定、修改或重新生成
struct PersonaLine: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var persona: String
    @State private var open = false
    @State private var draft = ""

    var body: some View {
        let busy = state.engine.activeRun(pid, "persona") != nil
        let line = Engine.personaLine(persona)
        Button {
            draft = persona
            open = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.text.rectangle").foregroundStyle(Color.accentColor)
                Text(busy ? "正在根据题目、摘要和来源确定阅读身份…" : persona.isEmpty ? "阅读身份：第一次生成分析时，会先根据题目、摘要和来源确定" : "以「\(line.isEmpty ? "自定义身份" : line)」的身份读这篇论文")
                    .lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
            }.font(.caption).foregroundStyle(.secondary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("AI 读这篇论文时的身份和评价标准。它是看了题目、摘要、章节结构和来源之后定的，可以修改")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("阅读身份").font(.headline)
                Text("读之前，AI 先看题目、来源、摘要和章节结构，确定该以哪一类专家的身份、按什么标准读这篇论文。之后的速读、深读、问答和深挖都以它开头。你可以直接改，比如换一个评审角度，或者补充你关心的标准。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $draft).font(.system(size: 12)).frame(height: 250)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                HStack {
                    Button("重新生成") { open = false; state.regeneratePersona() }.disabled(busy)
                    Spacer()
                    Button("取消") { open = false }
                    Button("保存") { state.savePersona(draft); open = false }.keyboardShortcut(.defaultAction)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines) == persona)
                }
                Text("修改或重新生成后，已有的分析不会变；需要的话重新生成对应的步骤。").font(.caption2).foregroundStyle(.tertiary)
            }.padding(14).frame(width: 520)
        }
    }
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

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    // 对照真实审稿只在有审稿意见时出现
                    // 带读：速读 · 思想与方法 · 启发；审稿相关的放在后面：真实审稿 · 审稿评价 ·（有审稿意见时）对照真实审稿；最后是笔记
                    ForEach(state.modules.filter { !AppState.reviewSteps.contains($0.id) }) { m in step(m.id, m.title, icon(m.id)) }
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    step("reviews", "真实审稿" + badge("reviews"), nil)
                    ForEach(state.modules.filter { AppState.reviewSteps.contains($0.id) && (!$0.needsReviews || state.detail?.reviews.isEmpty == false) }) { m in step(m.id, m.title, icon(m.id)) }
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    step("links", "关联", nil)
                    step("notes", "笔记" + badge("notes"), nil)
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            .onChange(of: state.tab) { _, t in withAnimation { proxy.scrollTo(t, anchor: .center) } }
        }
    }

    func badge(_ id: String) -> String {
        guard let d = state.detail else { return "" }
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
                if let dig = state.engine.activeRun(pid, "dig"), dig.moduleID == m.id { DigLive(run: dig) }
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
                        .font(.caption).foregroundStyle(st.missing > 0 ? .orange : .secondary).lineLimit(1).layoutPriority(1)
                        .help("绿色标签：原文中核对到了这句话。橙色：有相近的句子。红色：没有找到，可能是模型编造或改写的。点击标签跳到原文。")
                }
                if stale { Text("前置模块已更新，建议重新生成").font(.caption).foregroundStyle(.orange) }
                Spacer()
                Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(r.text, forType: .string); state.show("已复制 Markdown") }
                Menu("重新生成") {
                    Button("按默认设置") { state.runModule(m.id) }
                    Button("用低思考强度（更快）") { state.runModule(m.id, role: "fast") }
                    if (state.config.roles["backup"]?.model ?? "").isEmpty == false { Button("用备用模型") { state.runModule(m.id, role: "backup") } }
                }.fixedSize()
            }
            .controlSize(.small).padding(.horizontal, 20).padding(.vertical, 5)
            MarkdownView(source: .doc(r.text, streaming: false), pages: state.pages, identity: "\(pid)/\(m.id)",
                         onCite: state.jump, onAsk: state.ask, onExcerpt: { state.excerpt($0) }, onDig: { state.dig(m.id, $0) })
        }
    }

    func metaLine(_ r: ModuleResult) -> String {
        var parts = ["\(r.meta.provider) / \(r.meta.model)"]
        if r.meta.seconds > 0 { parts.append("\(Int(r.meta.seconds)) 秒") }
        if r.meta.usage.input > 0 { parts.append("\(r.meta.usage.input)+\(r.meta.usage.output) tok") }
        if r.meta.truncated { parts.append("全文按章节截取") }
        if r.meta.style == "panel" { parts.append("三位审稿人 + 主审") }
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
                if m.id == "review" { Text(state.config.reviewStyle == "panel" ? "当前是三位审稿人 + 主审汇总（可在设置里改）" : "当前是单审稿人（可在设置里改成三位审稿人 + 主审汇总）").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Button("生成本模块") { state.runModule(m.id) }.keyboardShortcut(.defaultAction)
                    Button("一键带读") { state.runPipeline() }
                }
            }
            Spacer()
        }.padding(30).frame(maxWidth: .infinity)
    }

    func footer(_ d: PaperDetail, _ m: ModuleDef, hasResult: Bool, running: Bool) -> some View {
        // 带读的几步和审稿的几步各自成一串，"下一步"不会从启发跳到审稿评价
        let inReview = AppState.reviewSteps.contains(m.id)
        let seq = state.modules.filter { AppState.reviewSteps.contains($0.id) == inReview && (!$0.needsReviews || !d.reviews.isEmpty) }
        let i = seq.firstIndex(of: m) ?? 0
        let prev = i > 0 ? seq[i - 1] : nil, next = i + 1 < seq.count ? seq[i + 1] : nil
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

/// 逐点深挖进行中：在分析栏底部显示正在写的内容，写完后它会出现在被点的那一条下面
struct DigLive: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在深挖这一条，写完会放到它的下面").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("停止") { run.cancel() }.controlSize(.small)
            }.padding(.horizontal, 20).padding(.top, 6)
            if !run.text.isEmpty {
                MarkdownView(source: .doc(run.text, streaming: true), pages: state.pages, identity: "dig/live", onCite: state.jump).frame(height: 118)
            }
        }.padding(.bottom, 4).background(Color.accentColor.opacity(0.06))
    }
}

// MARK: - 笔记、真实审稿

struct NotesTab: View {
    @EnvironmentObject var state: AppState
    @State private var text = ""
    /// 0 笔记，1 思维导图，2 词云（界面自检时可以用环境变量指定）
    @State private var mode = Int(ProcessInfo.processInfo.environment["PAPER_NOTES_MODE"] ?? "") ?? 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("", selection: $mode) { Text("笔记").tag(0); Text("思维导图").tag(1); Text("词云").tag(2) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Text(mode == 0 ? "自动保存为论文文件夹里的 notes.md，支持 Markdown。选中分析或原文里的文字，右键可以摘录到这里。" : mode == 1 ? "存成论文文件夹里的 mindmap.md；拖动平移，双指捏合缩放。" : "带读分析和笔记里出现得最多的词。")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            switch mode {
            case 1: if let pid = state.currentID { MindMapPane(pid: pid) }
            case 2: CloudView(terms: cloudTerms)
            default:
                TextEditor(text: $text).font(.system(size: 14)).scrollContentBackground(.hidden)
                    .padding(8).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .onChange(of: text) { _, t in if t != state.detail?.notes { state.saveNotes(t) } }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .onAppear(perform: load)
        .onChange(of: state.currentID) { _, _ in load() }
        .onChange(of: state.detail?.notes) { _, n in if let n, n != text { text = n } }
    }

    var cloudTerms: [(word: String, count: Int)] {
        guard let d = state.detail else { return [] }
        // 去掉出处标记再统计
        let all = (d.results.values.map(\.text) + [d.notes]).joined(separator: "\n").replacingOccurrences(of: "【[^】]*】", with: " ", options: .regularExpression)
        return WordCloud.terms(all, limit: 70)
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
                    Button("生成「对照真实审稿」") { state.setTab("realreview"); state.runModule("realreview") }.disabled(d.reviews.isEmpty || !d.hasText)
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


// MARK: - 底部问答栏
//
// 上面的主栏和这里分工不同：
// - 主栏是这篇论文的带读稿，要反复看、要引用，所以只在研究者明确要求时才变：生成或重新生成、按要求改写这一节、把一条回答补充进去。
// - 问答栏是读的过程中随手问的问题：解释概念、核对说法、翻译、讲图表、和别的工作比较。问和答都留在这里，不切走也不改动主栏。

struct ChatDock: View {
    @EnvironmentObject var state: AppState
    /// 主栏的总高度。问答栏默认占四分之一，拖动上沿可以调整，比例会记住
    var total: CGFloat
    @AppStorage("chatDockFraction") private var fraction = 0.25
    @State private var dragFrom: Double?
    /// 问答记录区的高度：问答栏整体占 fraction，减去标题行和输入框
    var height: CGFloat { max(70, total * fraction - 96) }
    @FocusState private var focused: Bool

    var body: some View {
        if let pid = state.currentID, let d = state.detail {
            let run = state.engine.activeRun(pid, "chat")
            VStack(spacing: 0) {
                grip
                bar(d, running: run != nil)
                if state.chatOpen {
                    Group {
                        if d.chat.isEmpty, run == nil {
                            VStack(spacing: 6) {
                                Image(systemName: "bubble.left.and.text.bubble.right").font(.title2).foregroundStyle(.tertiary)
                                Text("读的时候想到什么就在下面问。选中原文或分析里的一段话，右键「追问选中内容」可以就那段话提问；在原文上框选图表可以让 AI 讲解。")
                                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if let run {
                            LiveChat(run: run, msgs: d.chat, pending: state.pendingQuestion, dir: state.store.paperDir(pid), pid: pid)
                        } else {
                            MarkdownView(source: .chat(d.chat, live: nil, note: "", dir: state.store.paperDir(pid)), pages: state.pages, identity: "\(pid)/chat",
                                         onCite: state.jump, onAsk: state.ask, onExcerpt: { state.excerpt($0) })
                        }
                    }
                    .frame(height: height)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
                    .padding(.horizontal, 14).padding(.bottom, 6)
                }
                composer(d, running: run != nil)
            }
            .background(.bar)
            .onChange(of: state.chatFocus) { _, _ in focused = true }
        }
    }

    /// 顶部的拖动条：上下拖动调整问答栏的高度
    var grip: some View {
        ZStack {
            Divider()
            Capsule().fill(Color.primary.opacity(state.chatOpen ? 0.18 : 0)).frame(width: 36, height: 4)
        }
        .frame(height: 9).contentShape(Rectangle())
        .onHover { inside in if inside, state.chatOpen { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { v in
                guard state.chatOpen else { return }
                if dragFrom == nil { dragFrom = fraction }
                guard total > 0 else { return }
                fraction = min(0.7, max(0.12, (dragFrom ?? fraction) - Double(v.translation.height / total)))
            }
            .onEnded { _ in dragFrom = nil })
    }

    func bar(_ d: PaperDetail, running: Bool) -> some View {
        HStack(spacing: 8) {
            Button { state.chatOpen.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(state.chatOpen ? 90 : 0))
                    Text("问答").font(.callout.weight(.semibold))
                    if !d.chat.isEmpty { Text("\(d.chat.count / 2)").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(Color.primary.opacity(0.08), in: Capsule()) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(state.chatOpen ? "收起问答记录" : "展开问答记录")
            Text("在这里提问，回答也在这里，不会改动上面的分析").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            Spacer()
            if running {
                ProgressView().controlSize(.small)
                Button("停止") { state.currentID.flatMap { state.engine.activeRun($0, "chat") }?.cancel() }
            } else if state.lastExchange != nil {
                Menu("这条回答") {
                    Button("存入笔记") { state.saveAnswerToNotes() }
                    if let m = state.viewingModule, d.results[m.id] != nil { Button("补充到「\(m.title)」的末尾") { state.pinAnswer() } }
                    Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(state.lastExchange?.a ?? "", forType: .string); state.show("已复制") }
                    Divider()
                    Button("清空问答记录…") { state.clearChat() }
                }.fixedSize().help("回答默认只留在问答里。觉得有用，再存入笔记或补充到上面的分析")
            }
        }
        .controlSize(.small).padding(.horizontal, 18).padding(.bottom, 6)
    }

    func composer(_ d: PaperDetail, running: Bool) -> some View {
        let draft = state.chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 6) {
            if !state.quote.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "quote.opening").font(.caption).foregroundStyle(Color.accentColor)
                    Text(state.quote).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                    Spacer()
                    Button { state.quote = "" } label: { Image(systemName: "xmark.circle.fill") }.help("取消引用").buttonStyle(.borderless).foregroundStyle(.secondary)
                }.padding(7).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                // AI 想的追问：点一下放进输入框，可以改了再发
                if let pid = state.currentID {
                    HStack(spacing: 6) {
                        Image(systemName: "lightbulb").font(.caption).foregroundStyle(.orange)
                        if state.suggestions.isEmpty, state.engine.activeRun(pid, "suggest") != nil {
                            ProgressView().controlSize(.mini); Text("正在想几个值得问的问题…").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    if !state.suggestions.isEmpty {
                        FlowLayout(spacing: 5) {
                            ForEach(state.suggestions, id: \.self) { q in
                                Button { state.chatDraft = q; focused = true } label: {
                                    Text(q).font(.caption).multilineTextAlignment(.leading).padding(.horizontal, 8).padding(.vertical, 4)
                                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain).help("放进输入框，可以改了再发")
                            }
                        }
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    // 按这篇论文和读到现在的关注点生成的问题：点一下放进输入框，可以改了再发
                    if !d.questions.isEmpty {
                        Section("根据这篇论文和你的阅读") { ForEach(d.questions, id: \.self) { q in Button(q) { state.chatDraft = q; focused = true } } }
                    }
                    Button(d.questions.isEmpty ? "根据这篇论文生成问题" : "换一批（结合我最近的问答和批注）") { state.refreshPaperQuestions() }
                        .disabled(state.currentID.map { state.engine.activeRun($0, "questions") != nil } ?? true)
                    if !state.config.quickAsks.isEmpty {
                        Section("我的常用问题") { ForEach(state.config.quickAsks, id: \.self) { q in Button(q) { state.chatDraft = q; focused = true } } }
                    }
                } label: { Image(systemName: state.currentID.map { state.engine.activeRun($0, "questions") != nil } == true ? "ellipsis.circle" : "lightbulb") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("常用问题").disabled(running || !d.hasText)
                TextField(placeholder(d), text: $state.chatDraft, axis: .vertical).lineLimit(1...5).textFieldStyle(.plain)
                    .focused($focused).onSubmit { send() }.disabled(!d.hasText)
                if !draft.isEmpty, let m = state.viewingModule {
                    Button(d.results[m.id] == nil ? "按此要求生成本节" : "按此要求改写本节") { if state.reviseModule(draft) { state.chatDraft = "" } }
                        .controlSize(.small).help("这不是提问：把这句话作为要求，重新写上面的「\(m.title)」。改写前会再确认一次")
                }
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 21)) }
                    .buttonStyle(.plain).foregroundStyle(draft.isEmpty || running ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                    .disabled(draft.isEmpty || running).help("发送（回车）")
            }
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(focused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1)))
        }.padding(.horizontal, 14).padding(.bottom, 10)
        .onChange(of: state.quote) { _, q in if !q.isEmpty { state.refreshSuggestions() } else { state.suggestions = [] } }
        .onAppear { if d.questions.isEmpty, d.results["brief"] != nil { state.refreshPaperQuestions() } }
        .onChange(of: state.currentID) { _, _ in if let d2 = state.detail, d2.questions.isEmpty, d2.results["brief"] != nil { state.refreshPaperQuestions() } }
    }

    func placeholder(_ d: PaperDetail) -> String {
        if !d.hasText { return "获取全文之后就可以提问" }
        if !state.quote.isEmpty { return "针对引用的这段文字提问…" }
        return "问这篇论文：解释概念、核对说法、和别的工作比较…（回车发送，⌥ 回车换行）"
    }

    func send() {
        let t = state.chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if state.sendChat(t) { state.chatDraft = "" }
    }
}

struct LiveChat: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var run: LiveRun
    var msgs: [ChatMsg]
    var pending: String
    var dir: URL
    var pid: String

    var body: some View {
        MarkdownView(source: .chat(msgs + [ChatMsg(role: "user", content: pending.isEmpty ? "（正在回答…）" : pending)], live: run.text.isEmpty ? "思考中…" : run.text, note: run.model, dir: dir),
                     pages: state.pages, identity: "\(pid)/chat", onCite: state.jump)
    }
}


/// 打开的论文标签页：点标签切换，× 关闭，⌘W 关闭当前
struct TabStrip: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(state.openTabs, id: \.self) { pid in
                    let on = pid == state.currentID
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text").font(.caption2).foregroundStyle(on ? Color.accentColor : .secondary)
                        Text(state.store.meta(pid)?.title ?? pid).font(.caption).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
                        Button { state.closeTab(pid) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                            .buttonStyle(.borderless).foregroundStyle(.secondary).help("关闭")
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(on ? Color(nsColor: .textBackgroundColor) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? Color.accentColor.opacity(0.4) : .clear))
                    .contentShape(Rectangle())
                    .onTapGesture { if !on { state.selection = [pid]; state.open(pid) } }
                    .help(state.store.meta(pid)?.title ?? "")
                }
            }.padding(.horizontal, 10).padding(.vertical, 5)
        }
        .background(.bar)
    }
}

import Combine
import Foundation
import PDFKit

public struct OpenReviewPayload: Sendable {
    public var notesJSON: Data
    public var pdf: Data?
    public init(notesJSON: Data, pdf: Data?) {
        self.notesJSON = notesJSON
        self.pdf = pdf
    }
}

/// 带读流程：获取全文、按依赖编排模块、多审稿人评审、问答、图表提问、多篇对比、批量处理。
/// 不依赖界面，自测时可以直接驱动。
@MainActor
public final class Engine: ObservableObject {
    public let store: Store
    public let prompts: PromptLibrary
    public var secrets: SecretStore
    public var client: LLMClient
    public var fetcher: Fetcher
    /// WebDAV 归档用的网络会话（自测时替换）
    public var archiveSession: URLSession?
    public var config: AppConfig { didSet { if config.concurrency != oldValue.concurrency { Task { await limiter.set(config.concurrency) } } } }

    @Published public private(set) var runs: [LiveRun] = []
    @Published public private(set) var quota: [String: PlanQuota] = [:]
    /// 额度用尽、暂时改用备用模型的主模型（键是 服务商 id|模型名）
    @Published public internal(set) var fallbacks: [String: Fallback] = [:]
    public struct Fallback: Equatable, Sendable {
        public var primary: String
        public var backup: String
        public var until: Date
        var checked: Date
    }
    private var active: [String: LiveRun] = [:]
    private let limiter: Limiter
    private var pagesCache: [(id: String, pages: PaperPages)] = []
    private var activity: NSObjectProtocol?

    /// 论文的内容变了（全文、分析、聊天记录），界面据此刷新
    public var onPaperChanged: ((String) -> Void)?
    public var onRunFinished: ((LiveRun) -> Void)?
    /// OpenReview 需要过人机验证，由界面层用内置浏览器实现后注入
    public var openReviewFetch: ((_ forumID: String, _ wantPDF: Bool, _ log: @escaping @MainActor (String) -> Void) async throws -> OpenReviewPayload)?
    /// 额度等待时间的倍率，自测时调小
    public var quotaWaitScale: Double = 1
    /// 云端同步的状态（见 CloudSync.swift）
    @Published public internal(set) var syncStatus = ""
    var syncing = false
    var triedTextLayer = Set<String>()
    /// 这次运行里已经让模型整理过的论文（避免导入后反复问）
    var organized = Set<String>()
    /// 关系有更新时加一（关系图据此刷新）
    @Published public internal(set) var linksVersion = 0
    /// 最近一次整理里没有给出新建议的论文：模型的说法
    public internal(set) var organizeNotes: [String: String] = [:]
    /// 最近一次 AI 整理时模型的原始回复（排查用）
    public internal(set) var lastOrganizeReply = ""
    /// 正在让模型分类的论文（变化时界面跟着刷新）
    @Published public internal(set) var organizing = Set<String>()
    var pendingSync = Set<String>()
    var syncTimer: Task<Void, Never>?
    var localTasks: [String: Task<Void, Error>] = [:]
    /// 自测时缩短恢复等待
    public var recoveryScale: Double = 1

    public init(store: Store = .shared, secrets: SecretStore, client: LLMClient = LLMClient(), fetcher: Fetcher = Fetcher()) {
        self.store = store
        self.prompts = PromptLibrary(store: store)
        self.secrets = secrets
        self.client = client
        self.fetcher = fetcher
        self.config = store.loadConfig()
        self.limiter = Limiter(config.concurrency)
    }

    // MARK: 任务管理

    public func activeRun(_ pid: String, _ what: String) -> LiveRun? {
        guard let r = active["\(pid):\(what)"], r.isActive else { return nil }
        return r
    }

    public func activeKeys(_ pid: String) -> [String: LiveRun] {
        var out: [String: LiveRun] = [:]
        for (k, r) in active where r.isActive && k.hasPrefix(pid + ":") { out[String(k.dropFirst(pid.count + 1))] = r }
        return out
    }

    public func isBusy(_ pid: String) -> Bool { active.contains { $0.value.isActive && $0.key.hasPrefix(pid + ":") } }
    public var activeCount: Int { runs.filter(\.isActive).count }

    @discardableResult
    func start(kind: String, pid: String?, module: String? = nil, title: String, key: String?,
               _ body: @escaping @MainActor (LiveRun) async throws -> Void) -> LiveRun {
        if let key, let r = active[key], r.isActive { return r }
        let run = LiveRun(kind: kind, paperID: pid, moduleID: module, title: title)
        runs.insert(run, at: 0)
        if runs.count > 60 {
            // 只保留进行中的任务和最近 40 条已结束的
            var kept = 0
            runs = runs.filter { r in
                if r.isActive { return true }
                kept += 1
                return kept <= 40
            }
        }
        if let key { active[key] = run }
        holdAwake()
        run.task = Task { @MainActor [weak self] in
            run.status = .running
            do {
                // 论文只在云端时，先取回本地
                if let pid, kind != "local", let self { try await self.ensureLocal(pid, run) }
                try await body(run)
                run.finish(Task.isCancelled ? .cancelled : .done)
            } catch {
                if Task.isCancelled || error is CancellationError { run.finish(.cancelled) }
                else { run.finish(.error, error.localizedDescription) }
            }
            guard let self else { return }
            if let key, self.active[key] === run { self.active[key] = nil }
            self.objectWillChange.send()
            if let pid { self.onPaperChanged?(pid) }
            self.onRunFinished?(run)
            run.releaseBuffers()
            self.holdAwake()
        }
        return run
    }

    /// 有任务在跑时阻止系统因空闲而睡眠（长时间批量带读时很重要）
    private func holdAwake() {
        let busy = runs.contains(where: \.isActive)
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "论文带读进行中")
        } else if !busy, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    public func clearFinishedRuns() { runs.removeAll { !$0.isActive } }

    /// 放掉页面文字缓存（只留当前这篇）
    public func dropCaches(keep: String?) { pagesCache.removeAll { $0.id != keep } }

    // MARK: 全文

    /// 带读步骤：改过正文的用当前提示词
    public func modules() -> [ModuleDef] {
        let c = prompts.custom()
        return prompts.modules().map { m in
            var m = m
            if let e = c.edits["m:" + m.id] { m.body = e.text; m.customized = true }
            return m
        }
    }

    /// 辅助提示词：可以修改的用当前提示词，系统流程提示词始终用自带的
    public func promptText(_ name: String) -> String {
        guard PromptCustom.toolFiles.contains(where: { $0.file == name }) else { return prompts.text(name) }
        let c = prompts.custom()
        return (c.edits[name]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? prompts.text(name)) + prompts.rulesBlock() + PromptCustom.block([c.adds[name] ?? ""])
    }
    /// 正在生成身份设定的论文（见 Persona.swift）
    var personaTasks: [String: Task<Void, Never>] = [:]

    /// 导入 PDF 或文本文件作为论文全文
    @discardableResult
    public func ingest(_ pid: String, data: Data, source: String) async throws -> TextInfo {
        let isPDF = data.prefix(4) == Data("%PDF".utf8)
        let parsed: PDFText.Extracted = try await Task.detached(priority: .userInitiated) {
            if isPDF {
                guard let doc = PDFDocument(data: data) else { throw FetchError.failed("这个 PDF 打不开") }
                var ex = PDFText.extract(doc: doc)
                // 几乎没有文字层：当作扫描件，用系统文字识别
                if ex.pages.reduce(0, { $0 + $1.count }) < max(300, doc.pageCount * 80) {
                    let raw = PDFText.ocr(doc: doc)
                    ex.raw = raw
                    ex.pages = raw.map(PDFText.clean)
                    ex.toc = nil
                    ex.ocr = true
                    if ex.title == nil { ex.title = raw.first?.split(separator: "\n").first { $0.count >= 6 }.map(String.init) }
                }
                return ex
            }
            if data.prefix(3) == Data("CAJ".utf8) || data.prefix(2) == Data("HN".utf8) {
                throw FetchError.failed("这是知网的 CAJ 格式，无法解析。请在知网的下载页选择「PDF 下载」")
            }
            let pages = PDFText.pages(fromText: String(decoding: data, as: UTF8.self))
            return PDFText.Extracted(pages: pages, toc: nil, title: nil, raw: pages)
        }.value
        guard parsed.pages.reduce(0, { $0 + $1.count }) >= 500 else {
            throw FetchError.failed("几乎没有提取到文本（可能是扫描版 PDF），请换成可以复制文字的 PDF 或文本文件")
        }
        let info = PDFText.build(pages: parsed.pages, toc: parsed.toc, source: parsed.ocr ? source + "（扫描件，文字由系统识别）" : source, isPDF: isPDF)
        if let t = parsed.title, let m = store.meta(pid), m.title.hasPrefix("http") || m.title.isEmpty || m.title.lowercased().hasSuffix(".pdf") {
            store.updateMeta(pid) { $0.title = t }
        }
        if !isBusyExceptFetch(pid) { store.syncFolderName(pid) }
        let dir = store.paperDir(pid)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if isPDF { try data.write(to: store.pdfURL(pid), options: .atomic) } else { try? FileManager.default.removeItem(at: store.pdfURL(pid)) }
        store.saveTextInfo(pid, info)
        // 纯图片的 PDF：稍后自动加上文字层，这样可以选中、标注和翻译
        if isPDF, parsed.ocr, config.autoTextLayer {
            Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 1_500_000_000); self?.makeSearchable(pid) }
        }
        store.savePageStrings(pid, parsed.raw)
        // arXiv 的 PDF 页边有版本戳，记下带版本号的链接，以后重新下载时拿到的是同一个版本
        var src = source
        if src.contains("arxiv.org"), let v = Rx(#"arXiv:(\d{4}\.\d{4,5}v\d+)"#).groups(parsed.raw.first ?? "")?[1] { src = "https://arxiv.org/pdf/\(v)" }
        store.updateMeta(pid) { m in
            m.pdfState = isPDF ? "local" : nil
            m.pdfBytes = isPDF ? data.count : nil
            m.pdfSource = isPDF ? src : nil
            m.pdfEdited = nil
            m.archiveName = nil
        }
        pagesCache.removeAll { $0.id == pid }
        onPaperChanged?(pid)
        return info
    }

    /// 除了"获取全文"之外还有别的任务在处理这篇论文（这时不能改文件夹名）
    func isBusyExceptFetch(_ pid: String) -> Bool {
        activeKeys(pid).keys.contains { !["fetch", "pipeline", "pdf"].contains($0) }
    }

    func ensureText(_ pid: String, _ run: LiveRun) async throws {
        if store.hasText(pid) { return }
        guard let meta = store.meta(pid) else { throw FetchError.failed("论文不存在") }
        var errors: [String] = []
        if let forum = CSVImport.openReviewID(meta.url), let fetch = openReviewFetch {
            run.addLog("通过内置浏览器从 OpenReview 获取…")
            do {
                let payload = try await fetch(forum, true) { [weak run] s in run?.addLog(s) }
                applyOpenReview(pid, payload, run)
                if let pdf = payload.pdf {
                    let info = try await ingest(pid, data: pdf, source: "https://openreview.net/pdf?id=\(forum)")
                    run.addLog("全文就绪：\(info.nPages) 页")
                    return
                }
                errors.append("OpenReview：没有拿到 PDF")
            } catch {
                if Task.isCancelled { throw CancellationError() }
                errors.append("OpenReview：\(error.localizedDescription)")
                run.addLog("OpenReview 获取失败：\(error.localizedDescription)")
            }
        }
        if meta.url.contains("cnki.net") || meta.url.contains("cnki.com.cn") || meta.url.contains("wanfangdata") {
            throw FetchError.failed("知网和万方需要机构登录，App 不能代替你下载。请在浏览器里下载 PDF（不要选 CAJ），然后拖进窗口，会自动对上这篇论文")
        }
        do {
            let f = fetcher
            let (data, src) = try await f.fetch(meta) { [weak run] s in Task { @MainActor in run?.addLog(s) } }
            run.addLog("解析 PDF…")
            let info = try await ingest(pid, data: data, source: src)
            run.addLog("全文就绪：\(info.nPages) 页，\(info.nChars) 字符")
        } catch {
            if Task.isCancelled { throw CancellationError() }
            errors.append(error.localizedDescription)
            // 原始链接和 arXiv 都拿不到：先试这篇论文其他开放获取的存放位置（机构知识库、作者存档），再让模型联网搜索
            for find in [fetchFromLocations, searchFullText] {
                if Task.isCancelled { throw CancellationError() }
                if let (data, src) = await find(meta, run), let info = try? await ingest(pid, data: data, source: src) {
                    run.addLog("全文就绪：\(info.nPages) 页（来自 \(URL(string: src)?.host ?? src)）")
                    return
                }
            }
            throw FetchError.failed(errors.joined(separator: "；") + "；其他开放获取的位置和联网搜索也没有找到能直接下载的全文。可以在浏览器里下载 PDF，再拖到这篇论文上")
        }
    }

    /// 下载到的 PDF 是不是这篇论文：前两页的文字要能对上标题
    public nonisolated static func isPaper(_ data: Data, title: String) -> Bool {
        guard let doc = PDFDocument(data: data) else { return false }
        return titleMatches(title, (0..<min(2, doc.pageCount)).compactMap { doc.page(at: $0)?.string }.joined(separator: "\n"))
    }

    /// 这篇论文其他开放获取的存放位置（向 OpenAlex 查），以及它自己的介绍页：逐个尝试，介绍页会从里面找 PDF 链接
    func fetchFromLocations(_ meta: PaperMeta, _ run: LiveRun) async -> (Data, String)? {
        run.addLog("查找其他开放获取的存放位置…")
        var cands = await fetcher.openAlexLocations(doi: Fetcher.doi(in: meta.url) ?? Fetcher.doi(in: meta.pdfURL), title: meta.title, apiKey: secrets.key(for: "openalex"))
        if meta.url.hasPrefix("http"), !["arxiv.org", "openreview.net", "cnki"].contains(where: { meta.url.contains($0) }), !cands.contains(where: { $0.url == meta.url }) {
            cands.append(Fetcher.Candidate(url: meta.url, trusted: false))
        }
        for c in cands.filter({ $0.url != meta.pdfURL }).prefix(8) {
            if Task.isCancelled { return nil }
            run.addLog("尝试 \(URL(string: c.url)?.host ?? String(c.url.prefix(60)))")
            do {
                let r = try await fetcher.resolvePDF(c.url)
                if (c.trusted && r.viaMeta) || Engine.isPaper(r.data, title: meta.title) { return (r.data, r.url) }
                run.addLog("下载到的不是这篇论文，跳过")
            } catch { run.addLog("没有拿到：\(error.localizedDescription)") }
        }
        return nil
    }

    /// 联网搜索这篇论文的全文：搜索 → 模型从结果里挑出最可能的链接 → 逐个下载（网页会从里面找 PDF 链接），前两页和标题对得上才算
    func searchFullText(_ meta: PaperMeta, _ run: LiveRun) async -> (Data, String)? {
        guard config.isConfigured, let web = Finder.webSearch(config, secrets: secrets), meta.title.count > 6, !meta.title.hasPrefix("http") else { return nil }
        run.addLog("联网搜索全文…")
        var hits: [FeedItem] = []
        for q in ["\"\(meta.title.prefix(100))\" pdf", "\(meta.title.prefix(100)) paper full text pdf download"] {
            hits += (try? await Finder.web(FindQuery(source: "web", q: q), web, question: "", session: fetcher.session)) ?? []
        }
        guard !hits.isEmpty else { run.addLog("联网搜索没有结果"); return nil }
        let list = hits.prefix(20).map { "- \($0.title)\n  \($0.pdfURL.isEmpty ? $0.url : $0.pdfURL)\n  \($0.abstract.prefix(120))" }.joined(separator: "\n")
        guard let c = try? await call(run, role: "fast", messages: [LLMMessage(role: "system", text: prompts.text("_fulltext.md")),
                                                                    LLMMessage(role: "user", text: "要找的论文：\(meta.title)\n\n搜索结果：\n\(list)")]),
              let a = c.result.text.firstIndex(of: "{"), let b = c.result.text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(c.result.text[a...b].utf8)) as? [String: Any], let urls = d["urls"] as? [String] else { return nil }
        for u in urls.prefix(6) {
            if Task.isCancelled { return nil }
            var link = u
            if let g = Finder.arxivIDRx.groups(u), let ax = g[1] ?? g[2] { link = "https://arxiv.org/pdf/\(ax)" }
            run.addLog("尝试 \(URL(string: link)?.host ?? String(link.prefix(60)))")
            do {
                let r = try await fetcher.resolvePDF(link)
                if Engine.isPaper(r.data, title: meta.title) { return (r.data, r.url) }
                run.addLog("下载到的不是这篇论文，跳过")
            } catch { run.addLog("没有拿到：\(error.localizedDescription)") }
        }
        return nil
    }

    /// 标题里的词大部分都出现在首页开头
    nonisolated static func titleMatches(_ title: String, _ head: String) -> Bool {
        let h = head.prefix(3000).lowercased()
        if title.unicodeScalars.contains(where: { $0.value >= 0x4E00 && $0.value <= 0x9FFF }) {
            let t = title.filter { !$0.isWhitespace && !$0.isPunctuation }
            return h.filter { !$0.isWhitespace }.contains(t.prefix(8).lowercased())
        }
        let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 2 }
        guard !words.isEmpty else { return false }
        return Double(words.filter { h.contains($0) }.count) / Double(words.count) >= 0.7
    }

    @discardableResult
    public func fetchText(_ pid: String) -> LiveRun {
        start(kind: "fetch", pid: pid, title: "获取全文", key: "\(pid):fetch") { [unowned self] run in
            try await self.ensureText(pid, run)
        }
    }

    // MARK: OpenReview

    func applyOpenReview(_ pid: String, _ payload: OpenReviewPayload, _ run: LiveRun) {
        guard let meta = store.meta(pid), let forum = CSVImport.openReviewID(meta.url),
              let r = OpenReviewFormat.format(notesJSON: payload.notesJSON, forumID: forum) else { return }
        let old = store.readString(pid, "reviews.md")
        if old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || old.hasPrefix("# OpenReview 审稿记录") {
            if r.reviewCount > 0 { store.writeString(pid, "reviews.md", r.markdown) }
            run.addLog(r.reviewCount > 0 ? "已获取 \(r.reviewCount) 份审稿意见" : "这篇论文目前没有公开的审稿意见")
        } else {
            run.addLog("已有手动粘贴的审稿内容，没有覆盖")
        }
        store.updateMeta(pid) { m in
            if let s = r.scores { m.score = s }
            if let t = r.title, m.title.hasPrefix("http") || m.title.isEmpty { m.title = t }
        }
    }

    /// 只获取审稿意见和评分（不下载 PDF）
    @discardableResult
    public func fetchReviews(_ pid: String) -> LiveRun {
        start(kind: "openreview", pid: pid, title: "获取 OpenReview 审稿", key: "\(pid):openreview") { [unowned self] run in
            guard let meta = self.store.meta(pid), let forum = CSVImport.openReviewID(meta.url) else {
                throw FetchError.failed("这篇论文的链接不是 OpenReview 地址")
            }
            guard let fetch = self.openReviewFetch else { throw FetchError.failed("当前环境不支持内置浏览器") }
            let payload = try await fetch(forum, false) { [weak run] s in run?.addLog(s) }
            self.applyOpenReview(pid, payload, run)
        }
    }

    // MARK: 上下文拼装

    /// 全文超过字符预算时：优先保留本模块关注的章节，其余章节按比例各保留开头一段
    /// 论文够长（值得省），而且这一步关注的章节确实能认出来、占了相当的篇幅时，才只发这些章节
    public static func canFocus(_ info: TextInfo, focus: [String]) -> Bool {
        guard !focus.contains("all") else { return false }
        let body = info.sections.filter { $0.kind != "references" }
        let total = body.reduce(0) { $0 + $1.text.count }
        let hit = body.filter { focus.contains($0.kind) }.reduce(0) { $0 + $1.text.count }
        return total > 40000 && hit >= 6000 && Double(hit) >= Double(total) * 0.2 && hit < total * 4 / 5
    }

    public static func paperContext(_ info: TextInfo, focus: [String], budget: Int, focusOnly: Bool = false) -> (text: String, truncated: Bool) {
        let wantRefs = focus.contains("references")
        let use = info.sections.filter { $0.kind != "references" || wantRefs }
        let sizes = use.map { $0.kind == "references" ? min($0.text.count, 8000) : $0.text.count }
        let total = sizes.reduce(0, +)
        var allow = sizes
        if total > budget {
            let all = focus.contains("all")
            let prio = use.indices.filter { all || focus.contains(use[$0].kind) || ["abstract", "front", "body"].contains(use[$0].kind) }
            let rest = use.indices.filter { !prio.contains($0) }
            let prioTotal = prio.reduce(0) { $0 + sizes[$1] }
            var left = budget - prioTotal
            if Double(prioTotal) > Double(budget) * 0.85 {
                let ratio = Double(budget) * 0.85 / Double(max(1, prioTotal))
                for i in prio { allow[i] = Int(Double(sizes[i]) * ratio) }
                left = budget - prio.reduce(0) { $0 + allow[$1] }
            }
            let restTotal = rest.reduce(0) { $0 + sizes[$1] }
            for i in rest { allow[i] = restTotal > 0 ? max(600, Int(Double(sizes[i]) * Double(left) / Double(restTotal))) : 0 }
        }
        if focusOnly, total <= budget {
            for i in use.indices where !(focus.contains(use[i].kind) || ["abstract", "front", "body"].contains(use[i].kind)) { allow[i] = min(sizes[i], 600) }
        }
        var parts: [String] = []
        for (i, s) in use.enumerated() {
            let body = allow[i] < s.text.count ? String(s.text.prefix(allow[i])) + "\n……[本节已截断，原文约 \(s.text.count) 字符]" : s.text
            parts.append("<<§ \(s.title)（\(s.kind)，第 \(s.page) 页起）>>\n\(body)")
        }
        return (parts.joined(separator: "\n\n"), total > budget)
    }

    static func metaBlock(_ m: PaperMeta) -> String {
        var lines = ["标题：\(m.title)"]
        if !m.venue.isEmpty { lines.append("来源：\(m.venue)") }
        if !m.score.isEmpty { lines.append("评分：\(m.score)") }
        if !m.url.isEmpty { lines.append("链接：\(m.url)") }
        if !m.tags.isEmpty { lines.append("标签：" + m.tags.joined(separator: "、")) }
        if !m.note.isEmpty { lines.append("研究者备注：\(m.note)") }
        for (k, v) in m.extra.sorted(by: { $0.key < $1.key }) { lines.append("\(k)：\(v)") }
        return lines.joined(separator: "\n")
    }

    struct Context {
        var parts: [String]
        var truncated: Bool
        var images: [Data]
    }

    func context(_ pid: String, _ m: ModuleDef, withDeps: Bool = true) throws -> Context {
        guard let meta = store.meta(pid) else { throw FetchError.failed("论文不存在") }
        guard let info = store.textInfo(pid) else { throw FetchError.failed("还没有全文：请先获取全文或拖入 PDF") }
        // 已经有速读的时候，深读各步不需要再把整篇论文发一遍：论文较长、而且能认出这一步关注的章节时，
        // 只带这些章节的全文，其余章节只留开头。论文短、或者章节认不准时仍然发全文。
        let focused = m.id != "brief" && store.moduleResult(pid, "brief") != nil && Engine.canFocus(info, focus: m.focus)
        let (paper, truncated) = Engine.paperContext(info, focus: m.focus, budget: config.maxChars, focusOnly: focused)
        var parts = ["<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<论文全文>\n\(paper)\n</论文全文>"]
        if focused { parts.append("（为了聚焦，上面只给出了和这一步相关的章节的全文，其余章节只保留了开头。全文的概况见下面的速读。）") }
        if withDeps {
            let all = Dictionary(uniqueKeysWithValues: modules().map { ($0.id, $0) })
            // 前面已经生成的各步都带上：在它们的基础上深入，发现错误时可以指出来
            let earlier = modules().filter { $0.order < m.order && $0.id != m.id && !$0.needsReviews }.map(\.id)
            var depIDs: [String] = []
            for d in (m.id == "brief" ? [] : earlier + m.deps) where !depIDs.contains(d) && d != m.id { depIDs.append(d) }
            let deps = depIDs.compactMap { d -> String? in
                guard let r = store.moduleResult(pid, d) else { return nil }
                return "### 【\(all[d]?.title ?? d)】\n\(r.text.prefix(14000))"
            }
            if !deps.isEmpty { parts.append("<前序带读结果（供参考，需对照原文核实）>\n" + deps.joined(separator: "\n\n") + "\n</前序带读结果>") }
        }
        if m.needsReviews {
            let reviews = store.readString(pid, "reviews.md").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reviews.isEmpty else { throw FetchError.failed("请先在「真实审稿」里获取或粘贴 OpenReview 的审稿意见") }
            parts.append("<真实审稿意见>\n\(reviews.prefix(80000))\n</真实审稿意见>")
        }
        var images: [Data] = []
        if config.attachPageImages, !m.pageImages.isEmpty, info.isPDF, store.hasPDF(pid) { images = pageImages(pid, info, kind: m.pageImages) }
        if !images.isEmpty { parts.append("（另附了 \(images.count) 张相关章节的页面截图。表格和图里的数字以截图为准。）") }
        return Context(parts: parts, truncated: truncated, images: images)
    }

    /// 正文里某类章节（例如实验）所在的页面截图，不含附录
    func pageImages(_ pid: String, _ info: TextInfo, kind: String) -> [Data] {
        guard let doc = PDFDocument(url: store.pdfURL(pid)) else { return [] }
        let body = Array(info.sections.prefix { $0.kind != "references" })
        var pages: [Int] = []
        for (i, s) in body.enumerated() where s.kind == kind {
            let end = i + 1 < body.count ? body[i + 1].page : min(info.nPages, s.page + 3)
            for p in s.page...max(s.page, end) where !pages.contains(p) { pages.append(p) }
        }
        return pages.prefix(max(1, config.maxPageImages)).compactMap { p in
            doc.page(at: p - 1).flatMap { PDFText.pageJPEG($0, maxDim: 1400, quality: 0.72) }
        }
    }

    /// 每次调用的系统提示词由三层组成：
    /// 1. 身份：按这篇论文的题目、摘要和来源生成的（见 Persona.swift），决定站在谁的位置上读、按什么标准评价
    /// 2. 总原则：读任何论文都要遵守的规则
    /// 3. 读者：研究者的方向和这次的阅读目的。模型看不到这些，必须明说，否则只能写成面面俱到的通用稿
    public func system(_ pid: String) -> String {
        let persona = store.readString(pid, "persona.md").trimmingCharacters(in: .whitespacesAndNewlines)
        let focus = config.focus.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = Purpose.get(store.meta(pid)?.purpose ?? config.purpose)
        var reader: [String] = []
        if !focus.isEmpty { reader.append("研究方向：\(focus)") }
        if let rp = config.profile(for: store.meta(pid)?.profile), !rp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            reader.append("研究画像「\(rp.name)」（研究者当前具体在做的工作，比研究方向更具体；判断这篇论文对研究者有什么用、有什么启发时以它为准）：\n\(rp.text.prefix(3000))")
        }
        reader.append("这次读这篇论文的目的：\(p.name)。\(p.guide)")
        return "<身份>\n\(persona.isEmpty ? Engine.fallbackPersona : persona)\n</身份>\n\n" + prompts.text("_system.md") + "\n\n<读者>\n" + reader.joined(separator: "\n")
            + "\n</读者>\n按读者的目的取舍：和目的无关的内容一笔带过。读者熟悉自己的研究方向，这个方向里的常识不用解释；超出这个方向的概念才需要解释。"
    }

    public func taskPrompt(_ m: ModuleDef, body: String? = nil, title: String, purpose: String? = nil) -> String {
        let b = (body ?? m.body).replacingOccurrences(of: "{{focus}}", with: config.focus)
            .replacingOccurrences(of: "{{purpose}}", with: Purpose.get(purpose ?? config.purpose).ask).replacingOccurrences(of: "{{title}}", with: title)
        let pp = Purpose.get(purpose ?? config.purpose)
        let c = prompts.custom()
        let style = pp.isCustom ? pp.style : (c.edits["p:" + pp.id]?.text ?? pp.style)
        return "<任务：\(m.title)>\n\(b)\n</任务>\n\n<写法：阅读目的「\(pp.name)」>\n\(style)\n</写法>" + prompts.rulesBlock()
            + PromptCustom.block([c.adds["all"] ?? "", c.adds["m:" + m.id] ?? "", pp.isCustom ? "" : (c.adds["p:" + pp.id] ?? "")])
    }

    // MARK: 模型调用

    func backupRole(for rc: RoleConfig) -> RoleConfig? {
        guard let b = config.roles["backup"], !b.model.isEmpty, config.provider(b.provider) != nil,
              b.provider != rc.provider || b.model != rc.model else { return nil }
        return config.role("backup")
    }

    struct Call {
        var result: LLMResult
        var provider: Provider
        var role: RoleConfig
    }

    static func modelKey(_ rc: RoleConfig) -> String { rc.provider + "|" + rc.model }

    /// 调用模型。
    /// - 主模型额度用尽（或者限流）时切到备用模型，并记下主模型什么时候恢复；恢复之前直接用备用模型，到点后自动切回主模型
    /// - 主模型出别的错时，这一次改用备用模型
    /// - 没有备用模型、而 MiniMax 订阅额度用尽时，等到额度重置后自动继续
    func call(_ run: LiveRun, role: String, messages: [LLMMessage], onEvent: (@Sendable (LLMEvent) -> Void)? = nil) async throws -> Call {
        let primary = config.role(role)
        let backup = backupRole(for: primary)
        let key = Engine.modelKey(primary)
        if let fb = fallbacks[key], let backup {
            if await stillExhausted(fb, primary) {
                run.addLog("\(primary.model) 额度用尽，暂用备用模型 \(backup.model)（\(Engine.hm(fb.until)) 后自动切回）")
                return try await callOnce(run, backup, messages, onEvent: onEvent, allowWait: true)
            }
            fallbacks[key] = nil
            run.addLog("\(primary.model) 的额度已恢复，切回主模型")
        }
        do {
            return try await callOnce(run, primary, messages, onEvent: onEvent, allowWait: backup == nil)
        } catch let e as LLMError {
            if Task.isCancelled { throw CancellationError() }
            guard let backup else { throw e }
            if e.isRateOrQuota {
                let until = await recoveryTime(primary)
                fallbacks[key] = Fallback(primary: primary.model, backup: backup.model, until: until, checked: Date())
                run.addLog("\(primary.model) 额度用尽或被限流，切到备用模型 \(backup.model)，\(Engine.hm(until)) 后自动切回")
            } else {
                run.addLog("主模型失败（\(e.localizedDescription)），这一次改用备用模型 \(backup.model)")
            }
            if onEvent == nil { run.resetLive() }
            return try await callOnce(run, backup, messages, onEvent: onEvent, allowWait: true)
        }
    }

    /// 让所有"暂用备用模型"的记录到期，下一次调用会先试主模型（设置里可以手动触发）
    public func expireFallbacks() {
        for k in fallbacks.keys { fallbacks[k]?.until = Date().addingTimeInterval(-1) }
    }

    public static func hm(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M 月 d 日 HH:mm"
        return f.string(from: d)
    }

    /// 主模型什么时候能再用：MiniMax 订阅查额度接口拿到重置时间；只是临时限流时 2 分钟后再试；其他服务商 15 分钟后再试
    func recoveryTime(_ rc: RoleConfig) async -> Date {
        guard let prov = config.provider(rc.provider) else { return Date().addingTimeInterval(15 * 60) }
        if prov.isMiniMax, let q = try? await PlanQuota.fetch(provider: prov, apiKey: secrets.key(for: prov.id), session: client.session) {
            quota[prov.id] = q
            return q.exhaustedUntil(model: rc.model).map { $0.addingTimeInterval(20) } ?? Date().addingTimeInterval(120 * recoveryScale)
        }
        return Date().addingTimeInterval(15 * 60 * recoveryScale)
    }

    /// 还在等恢复吗。MiniMax 每 10 分钟查一次额度，提前恢复（例如续费、窗口提前重置）就提前切回
    func stillExhausted(_ fb: Fallback, _ rc: RoleConfig) async -> Bool {
        guard Date() < fb.until else { return false }
        guard let prov = config.provider(rc.provider), prov.isMiniMax, Date().timeIntervalSince(fb.checked) > 600 * recoveryScale else { return true }
        let key = Engine.modelKey(rc)
        fallbacks[key]?.checked = Date()
        guard let q = try? await PlanQuota.fetch(provider: prov, apiKey: secrets.key(for: prov.id), session: client.session) else { return true }
        quota[prov.id] = q
        if let until = q.exhaustedUntil(model: rc.model) { fallbacks[key]?.until = until.addingTimeInterval(20); return true }
        return false
    }

    func callOnce(_ run: LiveRun, _ rc: RoleConfig, _ messages: [LLMMessage], onEvent: (@Sendable (LLMEvent) -> Void)?, allowWait: Bool) async throws -> Call {
        guard let prov = config.provider(rc.provider), !rc.model.isEmpty else {
            throw LLMError.config("还没有配置模型：请在设置里配置读论文的模型")
        }
        run.model = "\(prov.name) / \(rc.model)"
        let key = secrets.key(for: prov.id)
        var req = LLMRequest(provider: prov, apiKey: key, model: rc.model, messages: messages,
                             temperature: rc.temperature, maxTokens: rc.maxTokens, effort: config.effectiveEffort(rc))
        // 订阅套餐遇到限流时，先查额度再决定怎么等，不在客户端里盲目重试
        let planAware = allowWait && config.waitForQuota && prov.isMiniMax
        if planAware { req.maxRetries = 1 }
        // 有备用模型时不在主模型上反复重试，尽快切过去
        if !allowWait { req.maxRetries = 1 }
        // 调用方自己处理输出时，重试之类的提示仍然记到任务日志里，否则卡住了也看不出原因
        let cb: @Sendable (LLMEvent) -> Void = { [weak run] ev in
            guard let onEvent else { run?.feed(ev); return }
            if case .note = ev { run?.feed(ev) }
            onEvent(ev)
        }
        var rateRetries = 0
        while true {
            await limiter.acquire()
            if Task.isCancelled { await limiter.release(); throw CancellationError() }
            run.addLog("生成中…")
            do {
                let res = try await client.stream(req, onEvent: cb)
                await limiter.release()
                run.flush()
                return Call(result: res, provider: prov, role: rc)
            } catch {
                await limiter.release()
                if Task.isCancelled { throw CancellationError() }
                guard planAware, let e = error as? LLMError, e.isRateOrQuota else { throw error }
                let q = try? await PlanQuota.fetch(provider: prov, apiKey: key, session: client.session)
                if let q { quota[prov.id] = q }
                var wait: Double
                if let until = q?.exhaustedUntil(model: rc.model) {
                    wait = max(2, until.timeIntervalSinceNow + 20)
                    guard wait < 8 * 86400 else { throw error }
                    let f = DateFormatter()
                    f.dateFormat = "M 月 d 日 HH:mm"
                    run.addLog("MiniMax 订阅额度已用尽，等到 \(f.string(from: until)) 额度重置后自动继续")
                    run.waitingUntil = until
                } else {
                    // 额度还有，只是临时限流
                    guard rateRetries < 3 else { throw error }
                    rateRetries += 1
                    wait = Double(15 * rateRetries)
                    run.addLog("服务端限流，\(Int(wait)) 秒后重试…")
                }
                try await Task.sleep(nanoseconds: UInt64(wait * quotaWaitScale * 1e9))
                run.waitingUntil = nil
                if onEvent == nil { run.resetLive() }
            }
        }
    }

    /// 带图片的调用：模型不支持图像输入时，去掉图片重试
    func callStrippingImages(_ run: LiveRun, role: String, messages: [LLMMessage]) async throws -> Call {
        guard messages.contains(where: { !$0.images.isEmpty }) else { return try await call(run, role: role, messages: messages) }
        do { return try await call(run, role: role, messages: messages) } catch let e as LLMError {
            guard case let .http(code, _) = e, [400, 404, 415, 422].contains(code) else { throw e }
            run.addLog("当前模型不接受图像输入，改为只用文字")
            run.resetLive()
            return try await call(run, role: role, messages: messages.map { LLMMessage(role: $0.role, text: $0.text) })
        }
    }

    @discardableResult
    public func refreshQuota(_ providerID: String) async -> PlanQuota? {
        guard let p = config.provider(providerID), p.isMiniMax else { return nil }
        let key = secrets.key(for: p.id)
        guard !key.isEmpty, let q = try? await PlanQuota.fetch(provider: p, apiKey: key, session: client.session) else { return nil }
        quota[p.id] = q
        return q
    }

    // MARK: 单个模块

    static let cutNote = "\n\n> 注意：输出达到长度上限被截断了。可以在设置里调大这个模型的 max_tokens，然后重新生成。"

    func execModule(_ run: LiveRun, _ pid: String, _ m: ModuleDef, roleOverride: String?, instruction: String = "") async throws {
        let title = store.meta(pid)?.title ?? ""
        let role = roleOverride ?? config.moduleRoles[m.id] ?? m.role
        await ensurePersona(run, pid)
        try Task.checkCancellation()
        let t0 = Date()
        if m.id == "review", config.reviewStyle == "panel" {
            try await execPanel(run, pid, m, role: role, t0: t0)
            return
        }
        let ctx = try context(pid, m)
        if ctx.truncated { run.addLog("全文超过字符预算，已按本模块关注的章节截取") }
        let system = self.system(pid)
        var base = ctx.parts.joined(separator: "\n\n")
        var extra = ""
        if !instruction.isEmpty {
            // 按要求改写：带上上一版，没被要求改的地方保持原来的判断，不要整篇推倒重来
            if let old = store.moduleResult(pid, m.id) { base += "\n\n<这一部分的上一版分析>\n\(old.text.prefix(12000))\n</这一部分的上一版分析>" }
            extra = "\n\n研究者读了上一版之后提出的要求（必须满足）：\(instruction)\n在上一版的基础上修改：要求涉及的地方按要求重写，其余部分保留原来的判断和出处，不要无故改动。"
        }
        let rule = extra + (m.id == "brief" ? "" : "\n\n写作要求：详略按上面〈写法〉。在前序带读结果的基础上深入，不要复述前面已经说过的结论，不要铺垫和总结套话。")
        // 只在这一步的最后一次调用里检查前面的分析，放在末尾：读的人先看到正文，更正不抢在前面
        let correction = m.id == "brief" ? "" : "\n\n写完之后，如果发现前序带读结果里有会让研究者对这篇论文产生错误理解的地方（和原文不符、推理有误或说过头），在最后加一节「## 对前面分析的更正」，最多 3 条，每条一两句：哪一步的哪个说法、原文实际怎么说【出处】。数字和表格上的小出入不算；没有就不要写这一节。"
        // 速读本身就短，一次写完；深读各步按小节分几次写
        let groups = m.id == "brief" ? [(intro: m.body, body: "")] : Engine.sectionGroups(m.body, per: 1)
        // 深读分三段走（像 Claude Code、Codex 那样先摸清情况、再动手、最后自查）：
        //   1. 通读：先把这一步需要的事实、论断、证据位置和可疑之处记成研究笔记
        //   2. 撰写：带着笔记逐节写
        //   3. 复核：对照原文检查写好的稿子，有遗漏或说错的地方补一节"复核补充"
        let staged = config.deepWorkflow && instruction.isEmpty
        var stageUsage = Usage()
        if staged {
            run.addLog("第 1 步：通读相关章节，记研究笔记…")
            run.replaceLive("_第 1 步：通读相关章节，记研究笔记…_\n\n")
            if let n = try? await call(run, role: role, messages: [
                LLMMessage(role: "system", text: system + "\n\n" + prompts.text("_notes.md").replacingOccurrences(of: "{{task}}", with: m.title)),
                LLMMessage(role: "user", text: base + "\n\n<这一步要写的内容>\n\(m.body.prefix(3000))\n</这一步要写的内容>")], onEvent: { _ in }) {
                let notes = n.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !notes.isEmpty { base += "\n\n<研究笔记（通读时记下的，写作时以原文为准）>\n\(notes.prefix(6000))\n</研究笔记>" }
                stageUsage = n.result.usage
            }
            try Task.checkCancellation()
            run.resetLive()
        }
        var user = base + "\n\n" + taskPrompt(m, title: title, purpose: store.meta(pid)?.purpose) + rule + correction
        var c: Call
        if groups.count <= 1 {
            c = try await callStrippingImages(run, role: role, messages: [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: user, images: ctx.images)])
        } else {
            // 分几次写：每次只写两节，前面写好的部分作为上文带上。这样单次输出很短，不会撞到长度上限。
            var done = "", last: Call?, usageAll = stageUsage
            run.total = groups.count
            if staged { run.addLog("第 2 步：逐节撰写…") }
            for (i, g) in groups.enumerated() {
                try Task.checkCancellation()
                user = base + "\n\n" + taskPrompt(m, body: g.intro + "\n\n本次只写下面这几节，标题保持原样，写完就停，不要写其他节：\n\n" + g.body, title: title, purpose: store.meta(pid)?.purpose) + rule + (i == groups.count - 1 ? correction : "\n\n不要写「对前面分析的更正」。") + (i == 0 ? "" : "\n不要重复前面几节已经写过的内容。")
                var msgs = [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: user, images: i == 0 ? ctx.images : [])]
                if !done.isEmpty { msgs[1].text += "\n\n<已经写好的部分（不要重复）>\n\(done.suffix(6000))\n</已经写好的部分>" }
                let part = try await callStrippingImages(run, role: role, messages: msgs)
                done += (done.isEmpty ? "" : "\n\n") + part.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                usageAll = Usage(input: usageAll.input + part.result.usage.input, output: usageAll.output + part.result.usage.output)
                run.done = i + 1
                run.resetLive()
                run.replaceLive(done + "\n\n")
                last = part
            }
            guard var l = last else { throw LLMError.empty }
            l.result.text = done
            l.result.usage = usageAll
            l.result.cut = false
            c = l
        }
        try Task.checkCancellation()
        var text = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
        // 正文为空但有思考内容：输出额度被思考过程用完了
        if text.isEmpty, c.result.cut { throw LLMError.config("模型的思考过程用完了输出额度，正文没有写出来。请在设置里调低思考强度，或者调大最大输出") }
        guard !text.isEmpty else { throw LLMError.empty }
        // 输出到上限被截断时自动接着写，最多续两次
        var cut = c.result.cut, usage = c.result.usage, rounds = 0
        while cut, rounds < 2 {
            rounds += 1
            run.addLog("输出到达长度上限，自动续写（第 \(rounds) 次）")
            let more = try await call(run, role: role, messages: [
                LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: user),
                LLMMessage(role: "assistant", text: text),
                LLMMessage(role: "user", text: "你的回答因为长度上限中断了。请从中断的地方接着写完，不要重复已经写过的内容，不要加任何开场白。"),
            ]) { _ in }
            try Task.checkCancellation()
            let part = more.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty { break }
            text += (text.hasSuffix("|") || part.hasPrefix("|") ? "\n" : "") + part
            usage = Usage(input: usage.input + more.result.usage.input, output: usage.output + more.result.usage.output)
            cut = more.result.cut
            run.replaceLive(text)
        }
        // 引文自检：没有核对到的引句交给模型对照原文修正一次。只有修正后真的能在原文里找到才采用
        if config.repairCitations, !cut {
            do {
                let fixed = try await repairCitations(run, pid, text)
                text = fixed.text
                usage = Usage(input: usage.input + fixed.usage.input, output: usage.output + fixed.usage.output)
            } catch is CancellationError { throw CancellationError() } catch { run.addLog("引文修正没有完成：\(error.localizedDescription)") }
        }
        // 第 3 步：复核。对照原文检查稿子和原文是否一致，不一致的地方写"复核更正"。速读求快，不做这一步
        if staged, !cut, m.id != "brief" {
            run.addLog("第 3 步：对照原文复核…")
            if let check = try? await call(run, role: role, messages: [
                LLMMessage(role: "system", text: system + "\n\n" + prompts.text("_check.md").replacingOccurrences(of: "{{task}}", with: m.title)),
                LLMMessage(role: "user", text: base + "\n\n<写好的稿子>\n\(text.prefix(14000))\n</写好的稿子>")], onEvent: { _ in }) {
                usage = Usage(input: usage.input + check.result.usage.input, output: usage.output + check.result.usage.output)
                let issues = Engine.parseIssues(check.result.text)
                if !issues.isEmpty {
                    run.addLog("复核发现 \(issues.count) 处可能和原文不一致，核实并更正…")
                    let list = issues.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
                    if let fix = try? await call(run, role: role, messages: [
                        LLMMessage(role: "system", text: system),
                        LLMMessage(role: "user", text: base + "\n\n<写好的稿子>\n\(text.prefix(14000))\n</写好的稿子>\n\n<复核发现的问题>\n\(list)\n</复核发现的问题>\n\n" + prompts.text("_fix.md"))]) {
                        let add = CiteParser.repairBrackets(fix.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        usage = Usage(input: usage.input + fix.result.usage.input, output: usage.output + fix.result.usage.output)
                        if !add.isEmpty, !add.contains("无需更正") { text += "\n\n## 复核更正\n\n" + add.replacingOccurrences(of: "## 复核更正", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
                    }
                } else {
                    run.addLog("复核通过：分析和原文一致")
                }
            }
            try Task.checkCancellation()
        }
        if cut { text += Engine.cutNote }
        var meta = ModuleMeta()
        meta.model = c.role.model
        meta.provider = c.provider.name
        meta.role = role
        meta.time = Date().timeIntervalSince1970
        meta.seconds = (Date().timeIntervalSince(t0) * 10).rounded() / 10
        meta.usage = usage
        meta.truncated = ctx.truncated
        meta.outputCut = cut
        meta.charsIn = user.count
        meta.think = String(c.result.thinking.suffix(20000))
        store.saveModule(pid, m.id, text: text, meta: meta)
        if m.id == "brief" { saveSummary(pid, text) }
    }

    /// 复核的结果是 JSON：{"issues": ["……", …]}；容忍多余文字
    public nonisolated static func parseIssues(_ text: String) -> [String] {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return [] }
        return ((d["issues"] as? [Any]) ?? []).compactMap { x in
            if let s = x as? String { return s }
            if let o = x as? [String: Any] { return [o["problem"], o["fix"]].compactMap { $0 as? String }.joined(separator: "　建议：") }
            return nil
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(5).map { $0 }
    }

    /// 把模块提示词按二级标题分组：标题之前的说明作为每次调用的共同前言
    nonisolated static func sectionGroups(_ body: String, per: Int) -> [(intro: String, body: String)] {
        let parts = ("\n" + body).components(separatedBy: "\n## ")
        guard parts.count > per + 1 else { return [(body, "")] }
        let intro = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let secs = parts.dropFirst().map { "## " + $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return stride(from: 0, to: secs.count, by: per).map { (intro, secs[$0..<min($0 + per, secs.count)].joined(separator: "\n\n")) }
    }

    /// 从速读的第一节摘出总结，显示在论文列表里
    func saveSummary(_ pid: String, _ overview: String) {
        guard let g = Rx(#"##\s*(?:一句话看懂|这篇论文到底做了什么)\s*\n+([^\n#][^\n]*)"#).groups(overview), let line = g[1] else { return }
        let clean = CiteParser.citeRx.replace(line, "").replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
        if !clean.isEmpty { store.writeString(pid, "summary.txt", clean) }
    }

    static let panel: [(file: String, name: String, focus: String)] = [
        ("_panel_r1.md", "审稿人 A", "问题、理论与贡献"), ("_panel_r2.md", "审稿人 B", "方法与设计"), ("_panel_r3.md", "审稿人 C", "证据与结论"),
    ]

    func panelReviewer(_ i: Int, _ run: LiveRun, role: String, system: String, base: String, board: PanelBoard) async throws -> Call {
        let user = base + "\n\n<任务：独立审稿>\n" + prompts.text(Engine.panel[i].file) + "\n</任务>"
        let msgs = [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: user)]
        return try await call(run, role: role, messages: msgs) { [weak run] ev in
            if case let .text(t) = ev { run?.replaceLive(board.append(i, t)) }
        }
    }

    /// 三位侧重点不同的审稿人并行审稿，再由 AC 对照原文汇总裁决
    func execPanel(_ run: LiveRun, _ pid: String, _ m: ModuleDef, role: String, t0: Date) async throws {
        let ctx = try context(pid, m)
        let panel = Engine.panel
        let system = self.system(pid)
        let base = ctx.parts.joined(separator: "\n\n")
        let board = PanelBoard(panel.map { "## \($0.name)（\($0.focus)）" })
        run.addLog("三位审稿人并行审稿中…")

        async let a = panelReviewer(0, run, role: role, system: system, base: base, board: board)
        async let b = panelReviewer(1, run, role: role, system: system, base: base, board: board)
        async let c = panelReviewer(2, run, role: role, system: system, base: base, board: board)
        let calls = try await [a, b, c]
        try Task.checkCancellation()
        let reviews = calls.enumerated().map { i, c in
            "## \(panel[i].name)（\(panel[i].focus)）\n\n" + c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }.joined(separator: "\n\n")
        guard calls.allSatisfy({ !$0.result.text.trimmingCharacters(in: .whitespaces).isEmpty }) else { throw LLMError.empty }

        run.addLog("主审汇总中…")
        let head = "# 三位审稿人的意见\n\n\(reviews)\n\n---\n\n# 主审汇总\n\n"
        run.resetLive()
        run.replaceLive(head)
        let acUser = base + "\n\n<三位审稿人的意见>\n\(reviews)\n</三位审稿人的意见>\n\n<任务：主审汇总>\n" + prompts.text("_panel_ac.md") + "\n</任务>"
        let ac = try await call(run, role: role, messages: [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: acUser)])
        try Task.checkCancellation()
        var text = head + ac.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ac.result.cut || calls.contains(where: \.result.cut) { text += Engine.cutNote }
        var meta = ModuleMeta()
        meta.model = ac.role.model
        meta.provider = ac.provider.name
        meta.role = role
        meta.time = Date().timeIntervalSince1970
        meta.seconds = (Date().timeIntervalSince(t0) * 10).rounded() / 10
        let all = calls + [ac]
        meta.usage = Usage(input: all.reduce(0) { $0 + $1.result.usage.input }, output: all.reduce(0) { $0 + $1.result.usage.output })
        meta.truncated = ctx.truncated
        meta.charsIn = base.count * 4
        meta.style = "panel"
        store.saveModule(pid, m.id, text: text, meta: meta)
    }

    @discardableResult
    /// instruction：研究者对这一节的要求。非空时在上一版的基础上按要求改写
    public func runModule(_ pid: String, _ mid: String, roleOverride: String? = nil, instruction: String = "") -> LiveRun {
        guard let m = modules().first(where: { $0.id == mid }) else {
            return start(kind: "module", pid: pid, module: mid, title: mid, key: nil) { _ in throw FetchError.failed("未知模块 \(mid)") }
        }
        return start(kind: "module", pid: pid, module: mid, title: m.title, key: "\(pid):\(mid)") { [unowned self] run in
            try await self.execModule(run, pid, m, roleOverride: roleOverride, instruction: instruction)
        }
    }

    // MARK: 一键带读与批量

    /// 把选中的模块按依赖关系分成几批，同一批内可以并行
    static func waves(_ selected: [String], _ mods: [ModuleDef]) -> [[String]] {
        let deps = Dictionary(uniqueKeysWithValues: mods.map { ($0.id, $0.deps) })
        var done = Set<String>(), order: [[String]] = []
        var pending = mods.map(\.id).filter(selected.contains)
        while !pending.isEmpty {
            var wave = pending.filter { id in (deps[id] ?? []).allSatisfy { done.contains($0) || !selected.contains($0) } }
            if wave.isEmpty { wave = [pending[0]] }
            order.append(wave)
            done.formUnion(wave)
            pending.removeAll(where: wave.contains)
        }
        return order
    }

    public func testWaves(_ selected: [String]) -> [[String]] { Engine.waves(selected, modules()) }

    /// 某种阅读模式下，这篇论文还需要生成哪些模块
    public func pendingModules(_ pid: String, modeID: String?, force: Bool = false, only: [String]? = nil) -> [String] {
        let mods = modules()
        let hasReviews = !store.readString(pid, "reviews.md").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let wanted = Set(only ?? config.mode(modeID ?? config.defaultMode).modules)
        let done = force ? [] : store.doneModules(pid)
        return mods.filter { wanted.contains($0.id) && (hasReviews || !$0.needsReviews) && !done.contains($0.id) }.map(\.id)
    }

    @discardableResult
    public func runPipeline(_ pid: String, modeID: String? = nil, force: Bool = false, only: [String]? = nil) -> LiveRun {
        start(kind: "pipeline", pid: pid, title: "一键带读", key: "\(pid):pipeline") { [unowned self] run in
            try await self.ensureText(pid, run)
            await self.ensurePersona(run, pid)
            let mods = self.modules()
            let sel = self.pendingModules(pid, modeID: modeID, force: force, only: only)
            run.total = sel.count
            var failed = Set<String>()
            for wave in Engine.waves(sel, mods) {
                try Task.checkCancellation()
                let depsOf = Dictionary(uniqueKeysWithValues: mods.map { ($0.id, $0.deps) })
                let runnable = wave.filter { id in !(depsOf[id] ?? []).contains(where: failed.contains) }
                failed.formUnion(Set(wave).subtracting(runnable))
                let kids = runnable.map { self.runModule(pid, $0) }
                run.children += kids
                for k in kids {
                    await k.task?.value
                    run.done += 1
                    if k.status != .done, let id = k.moduleID {
                        failed.insert(id)
                        if !k.error.isEmpty { run.addLog("「\(k.title)」失败：\(k.error)") }
                    }
                }
            }
            try Task.checkCancellation()
            if !failed.isEmpty {
                let names = mods.filter { failed.contains($0.id) }.map(\.title).joined(separator: "、")
                throw FetchError.failed("部分模块没有完成：\(names)" + (run.log.last.map { "\n\($0)" } ?? ""))
            }
        }
    }

    @discardableResult
    public func runBatch(_ pids: [String], fetchOnly: Bool = false, modeID: String? = nil) -> LiveRun {
        let title = (fetchOnly ? "批量获取全文" : "批量带读") + "（\(pids.count) 篇）"
        return start(kind: "batch", pid: nil, title: title, key: nil) { [unowned self] run in
            run.total = pids.count
            var bad: [String] = []
            for pid in pids {
                try Task.checkCancellation()
                let name = String((self.store.meta(pid)?.title ?? pid).prefix(50))
                if fetchOnly, self.store.hasText(pid) { run.done += 1; continue }
                run.addLog("[\(run.done + 1)/\(pids.count)] \(name)")
                let sub = fetchOnly ? self.fetchText(pid) : self.runPipeline(pid, modeID: modeID)
                run.children.append(sub)
                await sub.task?.value
                run.done += 1
                if sub.status == .error { bad.append("\(name)：\(sub.error.split(separator: "\n").first ?? "")") }
                if sub.status == .cancelled, Task.isCancelled { throw CancellationError() }
            }
            if !bad.isEmpty { throw FetchError.failed("\(bad.count) 篇没有完成：\n" + bad.joined(separator: "\n")) }
        }
    }

    /// 批量带读前的粗略估算：要调用多少次模型、大约多少输入 token
    public func estimate(_ pids: [String], modeID: String?) -> (calls: Int, inputTokens: Int) {
        var calls = 0, chars = 0
        for pid in pids {
            let n = pendingModules(pid, modeID: modeID).count
            let mult = config.reviewStyle == "panel" && pendingModules(pid, modeID: modeID).contains("review") ? 3 : 0
            let size = min(store.textInfo(pid)?.nChars ?? 90_000, config.maxChars)
            calls += n + mult
            chars += (n + mult) * (size + 6000)
        }
        return (calls, chars * 10 / 35)
    }

    // MARK: 问答与图表提问

    @discardableResult
    /// viewing：研究者提问时正在看的带读部分。只告诉模型，不写进对话记录
    public func chat(_ pid: String, message: String, quote: String = "", image: Data? = nil, page: Int? = nil, viewing: String = "") -> LiveRun {
        start(kind: "chat", pid: pid, title: image == nil ? "问答" : "图表讲解", key: "\(pid):chat") { [unowned self] run in
            guard let meta = self.store.meta(pid), let info = self.store.textInfo(pid) else { throw FetchError.failed("还没有全文") }
            await self.ensurePersona(run, pid)
            let (paper, _) = Engine.paperContext(info, focus: ["all"], budget: self.config.maxChars)
            var ctx = ["<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<论文全文>\n\(paper)\n</论文全文>"]
            let notes = self.modules().compactMap { m -> String? in
                self.store.moduleResult(pid, m.id).map { "### 【\(m.title)】\n\($0.text.prefix(6000))" }
            }
            if !notes.isEmpty { ctx.append("<已有带读分析>\n" + notes.joined(separator: "\n\n") + "\n</已有带读分析>") }
            let reviews = self.store.readString(pid, "reviews.md").trimmingCharacters(in: .whitespacesAndNewlines)
            if !reviews.isEmpty { ctx.append("<真实审稿意见>\n\(reviews.prefix(30000))\n</真实审稿意见>") }

            var hist = self.store.chat(pid)
            // 对话很长时只保留最近 12 条原文；更早的只留下问过什么，避免早先的话题悄悄丢失或者把上下文撑满
            let recent = Array(hist.suffix(12)), older = hist.dropLast(recent.count).filter { $0.role == "user" }
            if !older.isEmpty {
                ctx.append("<更早的问答>\n研究者在这之前还问过 \(older.count) 个问题，依次是：\n" + older.map { "- " + $0.content.replacingOccurrences(of: "\n", with: " ").prefix(60) }.joined(separator: "\n")
                    + "\n这些问题的回答没有带上。研究者提到它们时，按论文原文重新回答，不要假装记得当时的回答。\n</更早的问答>")
            }
            var msgs = [LLMMessage(role: "system", text: self.system(pid) + "\n\n" + self.promptText("_chat.md")),
                        LLMMessage(role: "user", text: ctx.joined(separator: "\n\n") + "\n\n以上是本次答疑的背景材料。"),
                        LLMMessage(role: "assistant", text: "好的，我已读完全文和已有分析，请提问。")]
            for h in recent { msgs.append(LLMMessage(role: h.role, text: h.content)) }

            var q = message
            if !quote.isEmpty { q = "引用：\n> " + quote.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n" + message }
            var sent = q
            var imagePath: String?
            if let image, let page {
                let name = "figures/\(Int(Date().timeIntervalSince1970 * 1000)).png"
                self.store.write(image, to: self.store.paperDir(pid).appendingPathComponent(name))
                imagePath = name
                let pageText = self.pages(for: pid)?.raw[safe: page - 1] ?? ""
                sent = self.promptText("_figure.md").replacingOccurrences(of: "{{page}}", with: "\(page)")
                    + "\n\n<第 \(page) 页的文字>\n[[P\(page)]]\n\(pageText.prefix(12000))\n</第 \(page) 页的文字>\n\n研究者的问题：\(message.isEmpty ? "请讲解这块区域。" : message)"
                if q.isEmpty { q = "请讲解第 \(page) 页框选的这块区域。" }
            }
            if !viewing.isEmpty { sent = "（研究者提问时正在看带读里的「\(viewing)」这一部分，指代不明时优先按这部分的内容理解）\n\n" + sent }
            msgs.append(LLMMessage(role: "user", text: sent, images: image.map { [$0] } ?? []))
            let c = try await self.callStrippingImages(run, role: image == nil ? "chat" : "vision", messages: msgs)
            try Task.checkCancellation()
            var answer = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !answer.isEmpty else { throw LLMError.empty }
            if c.result.cut { answer += Engine.cutNote }
            hist.append(ChatMsg(role: "user", content: q, image: imagePath, page: page))
            hist.append(ChatMsg(role: "assistant", content: answer, model: c.role.model))
            self.store.saveChat(pid, hist)
        }
    }

    // MARK: 引文自检与修正

    /// 模块写完后跑一遍引文核验。没有在原文里找到的引句，连同对应页面的原文交给模型修正一次。
    /// 修正结果由程序重新核验：只有确实能在原文里找到的才替换进去，其余保持原样（界面上仍然标红）。
    /// 所以这一步只会把核对不上的变成核对得上的，不会掩盖问题。
    func repairCitations(_ run: LiveRun, _ pid: String, _ text: String) async throws -> (text: String, usage: Usage) {
        guard let pp = pages(for: pid) else { return (text, Usage()) }
        let ex = CiteParser.extract(text)
        let bad = ex.cites.indices.filter { !ex.cites[$0].quote.isEmpty && [.missing, .badPage].contains(pp.check(ex.cites[$0]).status) }.prefix(10)
        guard !bad.isEmpty else { return (text, Usage()) }
        let lines = ex.md.components(separatedBy: "\n")
        let items = bad.map { i -> String in
            let line = lines.first { $0.contains("⟦C\(i)⟧") } ?? ""
            return "[\(i)] 说法：\(MarkdownPlain.strip(line).prefix(300))\n原来标注的出处：第 \(ex.cites[i].page) 页 \"\(ex.cites[i].quote)\""
        }
        let want = Set(bad.flatMap { [ex.cites[$0].page - 1, ex.cites[$0].page, ex.cites[$0].page + 1] }).filter { $0 >= 1 && $0 <= pp.raw.count }.sorted().prefix(8)
        let paper = want.map { "[[P\($0)]]\n\(pp.raw[$0 - 1].prefix(7000))" }.joined(separator: "\n\n")
        run.addLog("引文自检：\(bad.count) 条引句没有在原文里找到，对照原文修正…")
        let c = try await call(run, role: "fast", messages: [
            LLMMessage(role: "system", text: prompts.text("_repair.md")),
            LLMMessage(role: "user", text: "<页面原文>\n\(paper)\n</页面原文>\n\n<需要修正的出处>\n\(items.joined(separator: "\n\n"))\n</需要修正的出处>")]) { _ in }
        var fixes: [Int: (page: Int, quote: String)] = [:]
        if let a = c.result.text.firstIndex(of: "["), let b = c.result.text.lastIndex(of: "]"), a < b,
           let arr = try? JSONSerialization.jsonObject(with: Data(c.result.text[a...b].utf8)) as? [[String: Any]] {
            for d in arr {
                guard let i = (d["i"] as? Int) ?? (d["i"] as? String).flatMap(Int.init), bad.contains(i),
                      let q = (d["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), q.count >= 6 else { continue }
                let page = (d["page"] as? Int) ?? ex.cites[i].page
                let check = pp.check(Citation(page: page, label: "", quote: q))
                if [.exact, .approx].contains(check.status) { fixes[i] = (check.page, q.replacingOccurrences(of: "】", with: "").replacingOccurrences(of: "\n", with: " ")) }
            }
        }
        run.addLog("引文自检：修正了 \(fixes.count) 条" + (fixes.count < bad.count ? "，\(bad.count - fixes.count) 条在原文里找不到依据，保持标红" : ""))
        return (fixes.isEmpty ? text : CiteParser.rewrite(text, fixes: fixes), c.result.usage)
    }

    // MARK: 逐点深挖

    /// 针对带读稿里的一条，只带相关的几页原文去查证，把结果写在这一条下面。shown 是界面上这一条显示出来的文字
    @discardableResult
    public func dig(_ pid: String, _ mid: String, shown: String) -> LiveRun {
        start(kind: "dig", pid: pid, module: mid, title: "逐点深挖", key: "\(pid):dig") { [unowned self] run in
            guard let meta = self.store.meta(pid), let info = self.store.textInfo(pid), let r = self.store.moduleResult(pid, mid) else { throw FetchError.failed("还没有可以深挖的分析") }
            await self.ensurePersona(run, pid)
            let m = self.modules().first { $0.id == mid }
            let point = Dig.find(r.text, shown: shown)?.text ?? shown
            // 只带相关的原文：这一条标注的页和前后各一页；没有标页码时带这一步关注的章节
            let cited = Set(CiteParser.extract(point).cites.map(\.page))
            var paper = ""
            if !cited.isEmpty, let pp = self.pages(for: pid) {
                let want = Set(cited.flatMap { [$0 - 1, $0, $0 + 1] }).filter { $0 >= 1 && $0 <= pp.raw.count }.sorted()
                paper = want.prefix(9).map { "[[P\($0)]]\n\(pp.raw[$0 - 1].prefix(9000))" }.joined(separator: "\n\n")
            }
            if paper.isEmpty { paper = Engine.paperContext(info, focus: m?.focus ?? ["all"], budget: min(self.config.maxChars, 36000)).text }
            let user = ["<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<相关原文（只是全文的一部分）>\n\(paper)\n</相关原文>",
                        "<带读稿：\(m?.title ?? mid)>\n\(r.text.prefix(9000))\n</带读稿>", "研究者点的这一条：\n> \(point)"].joined(separator: "\n\n")
            let c = try await self.callStrippingImages(run, role: "chat", messages: [
                LLMMessage(role: "system", text: self.system(pid) + "\n\n" + self.promptText("_dig.md")), LLMMessage(role: "user", text: user)])
            try Task.checkCancellation()
            let answer = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !answer.isEmpty else { throw LLMError.empty }
            // 生成期间这一节可能被改过，重新读一遍再定位
            guard let cur = self.store.moduleResult(pid, mid) else { return }
            self.store.saveModule(pid, mid, text: Dig.insert(cur.text, Dig.find(cur.text, shown: shown), point: shown, answer: answer), meta: cur.meta)
            self.onPaperChanged?(pid)
        }
    }

    // MARK: 多篇对比

    @discardableResult
    public func compare(_ pids: [String], question: String) -> LiveRun {
        start(kind: "compare", pid: nil, title: "多篇对比（\(pids.count) 篇）", key: nil) { [unowned self] run in
            for pid in pids where self.store.moduleResult(pid, "brief") == nil {
                run.addLog("先为《\((self.store.meta(pid)?.title ?? pid).prefix(40))》生成速读…")
                let sub = self.runPipeline(pid, only: ["brief"])
                run.children.append(sub)
                await sub.task?.value
                guard sub.status == .done else { throw FetchError.failed("生成速读失败：\(sub.error)") }
            }
            var blocks: [String] = []
            for (i, pid) in pids.enumerated() {
                var b = ["## [论文\(i + 1)] \(self.store.meta(pid)?.title ?? pid)", String(self.store.moduleResult(pid, "brief")?.text.prefix(12000) ?? "")]
                if let r = self.store.moduleResult(pid, "deep") { b.append("### 思想与方法（节选）\n\(r.text.prefix(4000))") }
                blocks.append(b.joined(separator: "\n\n"))
            }
            let body = self.promptText("_compare.md").replacingOccurrences(of: "{{focus}}", with: self.config.focus)
                .replacingOccurrences(of: "{{question}}", with: question.trimmingCharacters(in: .whitespaces).isEmpty ? "" : "研究者的额外问题：\(question)")
            let msgs = [LLMMessage(role: "system", text: "<身份>\n\(Engine.fallbackPersona)\n</身份>\n\n" + self.prompts.text("_system.md")),
                        LLMMessage(role: "user", text: blocks.joined(separator: "\n\n") + "\n\n<任务>\n\(body)\n</任务>")]
            let c = try await self.call(run, role: "strong", messages: msgs)
            try Task.checkCancellation()
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmmss"
            self.store.saveCompare(Store.CompareRecord(id: df.string(from: Date()), pids: pids, titles: pids.map { self.store.meta($0)?.title ?? $0 },
                                                       question: question, model: c.role.model, time: Date().timeIntervalSince1970,
                                                       text: c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }

    // MARK: 引文核验用的页面文本

    /// 只缓存最近两篇，避免占内存
    public func pages(for pid: String) -> PaperPages? {
        if let hit = pagesCache.first(where: { $0.id == pid }) { return hit.pages }
        var pp: PaperPages?
        if let raw = store.pageStrings(pid) {
            pp = PaperPages(pages: raw)
        } else if store.hasPDF(pid), let fromPDF = PaperPages(pdf: store.pdfURL(pid)) {
            // 旧数据没有 pages.json：从 PDF 提取一次并存下来
            store.savePageStrings(pid, fromPDF.raw)
            pp = fromPDF
        }
        guard let pp else { return nil }
        pagesCache.insert((pid, pp), at: 0)
        if pagesCache.count > 2 { pagesCache.removeLast() }
        return pp
    }

    // MARK: 导出

    public func exportMarkdown(_ pid: String) -> String {
        guard let meta = store.meta(pid) else { return "" }
        var out = ["# \(meta.title)\n"]
        if !meta.url.isEmpty { out.append("链接：\(meta.url)\n") }
        out.append("```\n\(Engine.metaBlock(meta))\n```\n")
        for m in modules() {
            if let r = store.moduleResult(pid, m.id) { out.append("\n---\n\n# \(m.title)\n\n> 模型：\(r.meta.model)\n\n\(r.text)\n") }
        }
        let notes = store.readString(pid, "notes.md").trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { out.append("\n---\n\n# 我的笔记\n\n\(notes)\n") }
        let chat = store.chat(pid)
        if !chat.isEmpty {
            out.append("\n---\n\n# 问答记录\n")
            for h in chat { out.append("\n**\(h.role == "user" ? "我" : "导师")：**\n\n\(h.content)\n") }
        }
        return out.joined(separator: "\n")
    }

    /// 导出到数据目录的 exports/<时间> 下，返回目录
    public func exportAll(_ pids: [String]) -> (dir: URL, count: Int) {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dir = store.exportsDir.appendingPathComponent(f.string(from: Date()))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var n = 0
        for pid in pids where !store.doneModules(pid).isEmpty {
            let name = Rx(#"[\\/:*?"<>|]"#).replace(store.meta(pid)?.title ?? pid, "_").prefix(80)
            try? exportMarkdown(pid).write(to: dir.appendingPathComponent("\(name).md"), atomically: true, encoding: .utf8)
            n += 1
        }
        return (dir, n)
    }
}

/// 多审稿人并行输出时，把三路文本拼成一份实时显示
final class PanelBoard: @unchecked Sendable {
    private let lock = NSLock()
    private let heads: [String]
    private var texts: [String]

    init(_ heads: [String]) {
        self.heads = heads
        texts = Array(repeating: "", count: heads.count)
    }

    func append(_ i: Int, _ t: String) -> String {
        lock.lock(); defer { lock.unlock() }
        texts[i] += t
        return zip(heads, texts).map { "\($0)\n\n\($1.isEmpty ? "（等待中…）" : $1)" }.joined(separator: "\n\n")
    }
}

public extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}


enum MarkdownPlain {
    /// 去掉引文占位符和常见的 Markdown 记号，得到给模型看的纯文字
    static func strip(_ s: String) -> String {
        Rx(#"⟦C\d+⟧|[*`#>|]"#).replace(s, "").trimmingCharacters(in: .whitespaces)
    }
}

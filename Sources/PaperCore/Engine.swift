import Combine
import CryptoKit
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
    public var config: AppConfig {
        didSet {
            if config.concurrency != oldValue.concurrency { Task { await limiter.set(config.concurrency) } }
            if config.archive != oldValue.archive {
                if let oldTarget = Self.archiveIdentifier(oldValue.archive) {
                    for (id, paper) in store.library().papers where paper.pdfState == "archived" && paper.archiveName != nil && paper.archiveTarget == nil {
                        store.updateMeta(id) { $0.archiveTarget = oldTarget }
                    }
                }
                let state = syncState()
                if !state.files.isEmpty || !state.cloud.isEmpty || store.fm.fileExists(atPath: syncURL.path) { saveSync(state) }
            }
        }
    }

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
    /// PDF 文件被替换（加了文字层）时加一，界面据此重新载入 PDF
    @Published public internal(set) var pdfVersion = 0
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
        if store.fm.fileExists(atPath: syncURL.path) { saveSync(syncState()) }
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
        return c.edits[name]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? prompts.text(name)
    }
    /// 正在生成身份设定的论文（见 Persona.swift）
    var personaTasks: [String: Task<Void, Never>] = [:]

    /// 导入 PDF 或文本文件作为论文全文
    @discardableResult
    public func ingest(_ pid: String, data: Data, source: String, inserting newPaper: PaperMeta? = nil) async throws -> TextInfo {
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
        try Task.checkCancellation()
        let previous = store.textInfo(pid)
        var info = PDFText.build(pages: parsed.pages, toc: parsed.toc, source: parsed.ocr ? source + "（扫描件，文字由系统识别）" : source, isPDF: isPDF)
        info.revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let previous, previous.revision == info.revision ||
            (previous.revision == nil && previous.isPDF == info.isPDF && store.pageStrings(pid) == parsed.raw &&
             (!isPDF || (try? Data(contentsOf: store.pdfURL(pid), options: .mappedIfSafe)) == data)) {
            info.time = previous.time
        }
        let replacing = previous.map { $0.time != info.time } == true
        var inserted = false
        if store.meta(pid) == nil, let newPaper, newPaper.id == pid {
            inserted = store.upsert([newPaper]).added > 0
        }
        guard store.meta(pid) != nil else { throw FetchError.failed("论文条目不存在") }
        do {
            let dir = store.paperDir(pid)
            try store.fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if isPDF { try data.write(to: store.pdfURL(pid), options: .atomic) }
            else if store.hasPDF(pid) { try store.fm.removeItem(at: store.pdfURL(pid)) }
        } catch {
            if inserted { store.deletePaper(pid) }
            throw error
        }
        if replacing, readingPlan(pid) != nil {
            try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("reading-plan.json"))
            try? store.fm.removeItem(at: store.paperDir(pid).appendingPathComponent("persona.md"))
        }
        if replacing { pdfVersion += 1 }
        if let t = parsed.title, let m = store.meta(pid), m.title.hasPrefix("http") || m.title.isEmpty || m.title.lowercased().hasSuffix(".pdf") {
            store.updateMeta(pid) { $0.title = t }
        }
        if !isBusyExceptFetch(pid) { store.syncFolderName(pid) }
        store.saveTextInfo(pid, info)
        // 图片 PDF：稍后自动加上文字层，这样可以选中、标注和翻译
        if isPDF { Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 1_200_000_000); self?.autoTextLayer(pid) } }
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
            m.archiveTarget = nil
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
        if Finder.entryOnly(meta.url) {
            throw FetchError.failed("这是一条只有题录的中文文献：知网、万方、维普这类站点需要登录才能下载全文。请在来源页面下载 PDF（不要选 CAJ），再拖到这篇论文上")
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
        guard let c = try? await call(run, role: "util", messages: [LLMMessage(role: "system", text: prompts.text("_fulltext.md")),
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
        store.updateMeta(pid) { m in
            if let s = r.scores { m.score = s }
            if let t = r.title, m.title.hasPrefix("http") || m.title.isEmpty { m.title = t }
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
        let budget = max(0, budget)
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
        return (parts.joined(separator: "\n\n"), use.indices.contains { allow[$0] < use[$0].text.count })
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
    }

    func context(_ pid: String, _ m: ModuleDef, withDeps: Bool = true) throws -> Context {
        guard let meta = store.meta(pid) else { throw FetchError.failed("论文不存在") }
        guard let info = store.textInfo(pid) else { throw FetchError.failed("还没有全文：请先获取全文或拖入 PDF") }
        // 已经有速读的时候，深读各步不需要再把整篇论文发一遍：论文较长、而且能认出这一步关注的章节时，
        // 只带这些章节的全文，其余章节只留开头。论文短、或者章节认不准时仍然发全文。
        let focused = m.id != "brief" && store.moduleResult(pid, "brief") != nil && Engine.canFocus(info, focus: m.focus)
        let (paper, truncated) = Engine.paperContext(info, focus: m.focus, budget: config.maxChars, focusOnly: focused)
        var parts = [readingContext(pid), "<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<论文全文>\n\(paper)\n</论文全文>"]
        if focused { parts.append("（为了聚焦，上面只给出了和这一步相关的章节的全文，其余章节只保留了开头。全文的概况见下面的速读。）") }
        if withDeps {
            let all = Dictionary(uniqueKeysWithValues: modules().map { ($0.id, $0) })
            // 前面已经生成的各步都带上：在它们的基础上深入，发现错误时可以指出来
            let earlier = modules().filter { $0.order < m.order && $0.id != m.id && !$0.needsReviews }.map(\.id)
            var depIDs: [String] = []
            for d in (m.id == "brief" ? [] : earlier + m.deps) where !depIDs.contains(d) && d != m.id { depIDs.append(d) }
            let deps = depIDs.compactMap { d -> String? in
                guard let r = store.moduleResult(pid, d), !r.meta.isFromOlderVersion(than: info.time) else { return nil }
                return "### 【\(all[d]?.title ?? d)】\n\(r.text.prefix(14000))"
            }
            if !deps.isEmpty { parts.append("<前序带读结果（供参考，需对照原文核实）>\n" + deps.joined(separator: "\n\n") + "\n</前序带读结果>") }
        }
        return Context(parts: parts, truncated: truncated)
    }

    /// 正文里某类章节（例如实验）所在的页面截图，不含附录
    func pageImages(_ pid: String, _ info: TextInfo, kind: String) -> [Data] {
        guard let doc = PDFDocument(url: store.pdfURL(pid)) else { return [] }
        let body = Array(info.sections.prefix { $0.kind != "references" })
        var pages: [Int] = kind == "evidence" ? (readingPlan(pid)?.anchors.filter(\.visual).map(\.page) ?? []) : []
        let selectedKind = kind == "evidence" ? "experiments" : kind
        for (i, s) in body.enumerated() where s.kind == selectedKind {
            let end = i + 1 < body.count ? body[i + 1].page : min(info.nPages, s.page + 3)
            for p in s.page...max(s.page, end) where !pages.contains(p) { pages.append(p) }
        }
        return pages.prefix(max(1, config.maxPageImages)).compactMap { p in
            doc.page(at: p - 1).flatMap { PDFText.pageJPEG($0, maxDim: 1400, quality: 0.72) }
        }
    }

    /// 固定的流程与工具约定。论文、画像和记忆作为本次任务的资料传入。
    public func system(_ pid: String) -> String { prompts.text("_system.md") }

    public func readingContext(_ pid: String) -> String {
        let meta = store.meta(pid)
        let scope = readingScope(pid)
        let memory = config.memory(for: scope)
        let explicit = [config.memory(for: "").instructions] + (scope.isEmpty ? [] : [memory.instructions])
        let profile = config.profile(for: meta?.profile)
        let profileText = profile.map { $0.name + "\n" + String($0.text.prefix(2400)) } ?? ""
        let instructions = explicit.filter { !$0.isEmpty }.joined(separator: "\n\n")
        let persona = persona(pid)
        let data: [String: String] = [
            "论文的阅读视角": persona.isEmpty ? Engine.fallbackPersona : String(persona.prefix(3000)),
            "研究方向": String(config.focus.prefix(1200)),
            "当前画像": profileText,
            "本次阅读目的": Purpose.get(meta?.purpose ?? config.purpose).guide,
            "用户明确要求": String(instructions.prefix(3500)),
            "AI 学到的偏好": String(memory.preferences.text.prefix(1500))
        ]
        let json = (try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "<阅读资料>\n\(json)\n</阅读资料>" + prompts.rulesBlock()
    }

    public func taskPrompt(_ m: ModuleDef, body: String? = nil, title: String, purpose: String? = nil) -> String {
        let text = (body ?? m.body).replacingOccurrences(of: "{{focus}}", with: config.focus)
            .replacingOccurrences(of: "{{purpose}}", with: Purpose.get(purpose ?? config.purpose).ask)
            .replacingOccurrences(of: "{{title}}", with: title)
        return "<任务：\(m.title)>\n\(text)\n</任务>"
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
            return try await call(run, role: role, messages: messages.map {
                LLMMessage(role: $0.role, text: $0.text + ($0.images.isEmpty ? "" : "\n\n本次未提供图像。只依据文字回答，并说明无法核对的图中信息。"))
            })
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

    struct ReadingEvidence: Decodable {
        struct Claim: Decodable {
            let claim: String
            let page: Int
            let quote: String
            let label: String
        }
        let claims: [Claim]
        let gaps: [String]
    }

    /// 通读产出限定范围的证据索引。进入撰写前在原文中重新定位引句。
    func evidenceMaterial(_ pid: String, _ evidence: ReadingEvidence) -> String {
        guard let pages = pages(for: pid), pages.pageCount > 0 else { return "" }
        var items: [String] = []
        var pageNumbers: [Int] = []
        for item in evidence.claims.prefix(8) where (1...pages.pageCount).contains(item.page) {
            let cite = pages.check(Citation(page: item.page, label: item.label, quote: item.quote))
            if !item.quote.isEmpty, cite.status != .exact { continue }
            let label = item.label.isEmpty ? "" : "·\(String(item.label.prefix(50)))"
            let quote = item.quote.isEmpty ? "" : " \"\(String(item.quote.prefix(400)))\""
            items.append("- \(item.claim.prefix(300)) 【P\(cite.page)\(label)\(quote)】")
            if !pageNumbers.contains(cite.page) { pageNumbers.append(cite.page) }
        }
        // 没有有效的证据就让撰写步骤沿用全文上下文。
        guard !items.isEmpty else { return "" }
        let source = pageNumbers.map { page in "[[P\(page)]]\n\(pages.raw[page - 1].prefix(3200))" }.joined(separator: "\n\n")
        let gaps = evidence.gaps.prefix(3).map { "- \($0.prefix(200))" }.joined(separator: "\n")
        return """
        <研究笔记（原文优先）>
        \(items.joined(separator: "\n"))
        待查：\(gaps)
        </研究笔记>

        <已定位页面节选>
        \(source)
        </已定位页面节选>
        这些页是选取的证据。节选没有交代的内容需要继续核查。
        """
    }

    struct ReviewReport {
        let issues: [String]
        let gaps: [String]
    }

    nonisolated static func parseReview(_ text: String) -> ReviewReport? {
        guard let data = jsonObjectData(text),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["issues"] as? [Any] else { return nil }
        var issues: [String] = []
        for item in items.prefix(5) {
            if let text = item as? String, !text.isEmpty { issues.append(text) }
            else if let pair = item as? [String: String], let problem = pair["problem"], let fix = pair["fix"], !problem.isEmpty, !fix.isEmpty {
                issues.append("\(problem)　建议：\(fix)")
            } else { return nil }
        }
        if object["gaps"] != nil, !(object["gaps"] is [String]) { return nil }
        return ReviewReport(issues: issues, gaps: Array((object["gaps"] as? [String] ?? []).prefix(5)))
    }

    public nonisolated static func parseIssues(_ text: String) -> [String]? { parseReview(text)?.issues }

    func execModule(_ run: LiveRun, _ pid: String, _ m: ModuleDef, roleOverride: String?, instruction: String = "") async throws {
        let meta = store.meta(pid)
        let title = meta?.title ?? ""
        let role = roleOverride ?? config.moduleRoles[m.id] ?? m.role
        await ensurePersona(run, pid)
        try Task.checkCancellation()
        let t0 = Date()
        let ctx = try context(pid, m)
        if ctx.truncated { run.addLog("论文材料有截取，结论按实际提供的证据核查") }
        let source = store.textInfo(pid)
        let sourceTime = source?.time
        let system = self.system(pid)
        var base = ctx.parts.joined(separator: "\n\n")
        var extra = ""
        if !instruction.isEmpty {
            remember("rewrite", instruction, paper: pid)
            if let old = store.moduleResult(pid, m.id) { base += "\n\n<上一版带读>\n\(old.text.prefix(12000))\n</上一版带读>" }
            extra = "\n\n<研究者本次改写要求>\n\(instruction)\n</研究者本次改写要求>\n在原稿上改动与本次要求有关的内容，保留其余可核实的判断和原文依据。"
        }
        let staged = m.id == "deep" && config.deepWorkflow && instruction.isEmpty
        let groups = m.id == "brief" ? [(intro: m.body, body: "")] : Engine.sectionGroups(m.body, per: 3)
        var draftBase = base
        var usage = Usage()
        if staged {
            run.addLog("通读并定位关键证据…")
            run.replaceLive("_通读并定位关键证据…_\n\n")
            if let notes = try? await call(run, role: "fast", messages: [
                LLMMessage(role: "system", text: system + "\n\n" + prompts.text("_notes.md")),
                LLMMessage(role: "user", text: base + "\n\n" + taskPrompt(m, title: title, purpose: meta?.purpose))
            ], onEvent: { _ in }) {
                usage = notes.result.usage
                if !notes.result.cut, let data = Engine.jsonObjectData(notes.result.text),
                   let evidence = try? JSONDecoder().decode(ReadingEvidence.self, from: data) {
                    let material = evidenceMaterial(pid, evidence)
                    if !material.isEmpty {
                        let summary = store.moduleResult(pid, "brief")?.text.prefix(2200) ?? ""
                        draftBase = readingContext(pid) + "\n\n" + (meta.map(Engine.metaBlock) ?? "") + "\n\n" + material
                        if !summary.isEmpty { draftBase += "\n\n<前序带读结果（需要核实）>\n\(summary)\n</前序带读结果>" }
                    }
                }
            }
            try Task.checkCancellation()
            run.resetLive()
        }

        let model = config.role(role)
        let vision = config.caps(provider: model.provider, model: model.model)?.vision == true
        var images: [Data] = []
        if config.attachPageImages, vision, !m.pageImages.isEmpty, let source, source.isPDF, store.hasPDF(pid) {
            images = pageImages(pid, source, kind: m.pageImages)
        }
        var text = ""
        var outputCut = false
        var lastCall: Call?
        var charsIn = 0
        run.total = groups.count
        for (i, group) in groups.enumerated() {
            try Task.checkCancellation()
            let body = group.body.isEmpty ? group.intro : group.intro + "\n\n本次只写下面这几节，写完即停。\n\n" + group.body
            var user = draftBase + "\n\n" + taskPrompt(m, body: body, title: title, purpose: meta?.purpose) + extra
            if !text.isEmpty { user += "\n\n<已写部分>\n\(text.suffix(3500))\n</已写部分>" }
            if !images.isEmpty, i == 0 { user += "\n\n附带了相关原文页面。以实际可见的图、表和公式为准。" }
            charsIn += user.count
            let messages = [LLMMessage(role: "system", text: system),
                            LLMMessage(role: "user", text: user, images: i == 0 ? images : [])]
            let draft = try await callStrippingImages(run, role: role, messages: messages)
            lastCall = draft
            var part = draft.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var cut = draft.result.cut
            usage = Usage(input: usage.input + draft.result.usage.input, output: usage.output + draft.result.usage.output)
            guard !part.isEmpty else { throw cut ? LLMError.config("输出额度在正文前用完。请降低思考强度或改用可输出更多正文的模型") : LLMError.empty }
            for _ in 0..<2 where cut {
                run.addLog("本节输出到达上限，续写本节…")
                let next = try await callStrippingImages(run, role: role, messages: messages + [
                    LLMMessage(role: "assistant", text: part),
                    LLMMessage(role: "user", text: "从本节的中断处接着写。只完成当前小节，不重复已写内容。")
                ])
                try Task.checkCancellation()
                usage = Usage(input: usage.input + next.result.usage.input, output: usage.output + next.result.usage.output)
                let more = next.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !more.isEmpty else { break }
                part += (part.hasSuffix("|") || more.hasPrefix("|") ? "\n" : "") + more
                cut = next.result.cut
            }
            text += (text.isEmpty ? "" : "\n\n") + CiteParser.repairBrackets(part)
            outputCut = outputCut || cut
            run.done = i + 1
            run.resetLive()
            run.replaceLive(text)
        }
        guard let lastCall else { throw LLMError.empty }
        try Task.checkCancellation()
        if config.repairCitations, !outputCut {
            do {
                let fixed = try await repairCitations(run, pid, text)
                text = fixed.text
                usage = Usage(input: usage.input + fixed.usage.input, output: usage.output + fixed.usage.output)
            } catch is CancellationError { throw CancellationError() }
            catch { run.addLog("引文修正没有完成：\(error.localizedDescription)") }
        }

        var reviewState: String?
        if staged, !outputCut {
            run.addLog("对照原文复核证据…")
            let draft = "\n\n<写好的稿子>\n\(text.prefix(14000))\n</写好的稿子>"
            if let check = try? await call(run, role: role, messages: [
                LLMMessage(role: "system", text: system + "\n\n" + prompts.text("_check.md").replacingOccurrences(of: "{{task}}", with: m.title)),
                LLMMessage(role: "user", text: base + draft)
            ], onEvent: { _ in }) {
                usage = Usage(input: usage.input + check.result.usage.input, output: usage.output + check.result.usage.output)
                if !check.result.cut, let report = Engine.parseReview(check.result.text) {
                    reviewState = ctx.truncated || text.count > 14000 || !report.gaps.isEmpty ? "部分证据待查" : "已复核"
                    if !report.gaps.isEmpty {
                        text += "\n\n## 待查证据\n\n" + report.gaps.map { "- \($0.prefix(300))" }.joined(separator: "\n")
                    }
                    if !report.issues.isEmpty {
                        reviewState = "有问题待核实"
                        let list = report.issues.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
                        if let fix = try? await call(run, role: role, messages: [
                            LLMMessage(role: "system", text: system + "\n\n" + prompts.text("_fix.md")),
                            LLMMessage(role: "user", text: base + draft + "\n\n<复核发现的问题>\n\(list)\n</复核发现的问题>")
                        ], onEvent: { _ in }) {
                            usage = Usage(input: usage.input + fix.result.usage.input, output: usage.output + fix.result.usage.output)
                            let add = CiteParser.repairBrackets(fix.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
                            if !fix.result.cut, !add.isEmpty, add != "无需更正" {
                                text += "\n\n## 复核更正\n\n" + add.replacingOccurrences(of: "## 复核更正", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                                reviewState = "附有复核更正"
                            }
                        }
                    }
                }
            }
            if reviewState == nil {
                reviewState = "复核未完成"
                run.addLog("没有收到可用的复核结果")
            }
        }
        try Task.checkCancellation()
        guard store.textInfo(pid)?.time == sourceTime else { throw FetchError.failed("写作期间论文原文已更新，请重新生成") }
        if outputCut, let old = store.moduleResult(pid, m.id), old.meta.outputCut != true {
            throw FetchError.failed("小节仍有截断，已保留之前的完整带读稿")
        }
        if outputCut { text += Engine.cutNote }
        var result = ModuleMeta()
        result.model = lastCall.role.model
        result.provider = lastCall.provider.name
        result.role = role
        result.time = Date().timeIntervalSince1970
        result.sourceTime = sourceTime
        result.reviewState = reviewState
        result.seconds = (Date().timeIntervalSince(t0) * 10).rounded() / 10
        result.usage = usage
        result.truncated = ctx.truncated
        result.outputCut = outputCut
        result.charsIn = charsIn
        result.think = String(lastCall.result.thinking.suffix(20000))
        store.saveModule(pid, m.id, text: text, meta: result)
        if m.id == "brief" { saveSummary(pid, text) }
        if outputCut { throw FetchError.failed("带读稿仍有截断。草稿已保存，可以重新生成") }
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
        let wanted = Set(only ?? config.mode(modeID ?? config.defaultMode).modules)
        let done = force ? [] : store.doneModules(pid).filter { store.moduleResult(pid, $0)?.meta.outputCut != true }
        return mods.filter { wanted.contains($0.id) && !done.contains($0.id) }.map(\.id)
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
        let definitions = modules()
        var calls = 0, chars = 0
        for pid in pids {
            let pending = Set(pendingModules(pid, modeID: modeID))
            guard !pending.isEmpty else { continue }
            let size = min(store.textInfo(pid)?.nChars ?? 90_000, config.maxChars)
            if persona(pid).isEmpty { calls += 1; chars += 6200 }
            for module in definitions where pending.contains(module.id) {
                let drafting = module.id == "brief" ? 1 : Engine.sectionGroups(module.body, per: 3).count
                let extra = module.id == "deep" && config.deepWorkflow ? 2 : 0
                calls += drafting + extra
                chars += (drafting + extra) * (size + 6000)
            }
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
            var ctx = [self.readingContext(pid), "<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<论文全文>\n\(paper)\n</论文全文>"]
            let notes = self.modules().compactMap { m -> String? in
                guard let result = self.store.moduleResult(pid, m.id), !result.meta.isFromOlderVersion(than: info.time) else { return nil }
                return "### 【\(m.title)】\n\(result.text.prefix(6000))"
            }
            if !notes.isEmpty { ctx.append("<已有带读分析>\n" + notes.joined(separator: "\n\n") + "\n</已有带读分析>") }

            var hist = self.store.chat(pid)
            // 对话很长时只保留最近 12 条原文；更早的只留下问过什么，避免早先的话题悄悄丢失或者把上下文撑满
            let recent = Array(hist.suffix(12)), older = hist.dropLast(recent.count).filter { $0.role == "user" }
            if !older.isEmpty {
                ctx.append("<更早的问答>\n研究者在这之前还问过 \(older.count) 个问题，依次是：\n" + older.map { "- " + $0.content.replacingOccurrences(of: "\n", with: " ").prefix(60) }.joined(separator: "\n")
                    + "\n这些问题的回答没有带上。研究者提到它们时，按论文原文重新回答，不要假装记得当时的回答。\n</更早的问答>")
            }
            var msgs = [LLMMessage(role: "system", text: self.system(pid) + "\n\n" + self.promptText("_chat.md")),
                        LLMMessage(role: "user", text: ctx.joined(separator: "\n\n") + "\n\n以上是本次答疑的背景材料。"),
                        LLMMessage(role: "assistant", text: "我会依据提供的材料回答。")]
            for h in recent { msgs.append(LLMMessage(role: h.role, text: h.answerBody)) }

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
            let split = ChatMsg.splitAnswer(answer)
            var reply = ChatMsg(role: "assistant", content: split.body, model: c.role.model)
            if !split.suggestions.isEmpty { reply.suggestions = split.suggestions }
            hist.append(reply)
            self.store.saveChat(pid, hist)
            if !message.isEmpty { self.remember("question", message, paper: pid) }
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
        let c = try await call(run, role: "util", messages: [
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
                if check.status == .exact { fixes[i] = (check.page, q.replacingOccurrences(of: "】", with: "").replacingOccurrences(of: "\n", with: " ")) }
            }
        }
        run.addLog("引文自检：修正了 \(fixes.count) 条" + (fixes.count < bad.count ? "，\(bad.count - fixes.count) 条在原文里找不到依据，保持标红" : ""))
        return (fixes.isEmpty ? text : CiteParser.rewrite(text, fixes: fixes), c.result.usage)
    }

    // MARK: 逐点深挖

    /// 针对带读稿里的一条，只带相关的几页原文去查证，把结果写在这一条下面。shown 是界面上这一条显示出来的文字
    @discardableResult
    public func dig(_ pid: String, _ mid: String, shown: String) -> LiveRun {
        remember("dig", shown, paper: pid)
        return start(kind: "dig", pid: pid, module: mid, title: "逐点深挖", key: "\(pid):dig") { [unowned self] run in
            guard let meta = self.store.meta(pid), let info = self.store.textInfo(pid), let r = self.store.moduleResult(pid, mid) else { throw FetchError.failed("还没有可以深挖的分析") }
            guard !r.meta.isFromOlderVersion(than: info.time) else { throw FetchError.failed("这段分析来自旧版原文，请先重新生成") }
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
            let user = [self.readingContext(pid), "<论文信息>\n\(Engine.metaBlock(meta))\n</论文信息>", "<相关原文（只是全文的一部分）>\n\(paper)\n</相关原文>",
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

public extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}


enum MarkdownPlain {
    /// 去掉引文占位符和常见的 Markdown 记号，得到给模型看的纯文字
    static func strip(_ s: String) -> String {
        Rx(#"⟦C\d+⟧|[*`#>|]"#).replace(s, "").trimmingCharacters(in: .whitespaces)
    }
}

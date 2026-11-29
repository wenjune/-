import Foundation

/// 一条检索式和它的执行结果
public struct FindQuery: Codable, Hashable, Sendable, Identifiable {
    public var id: String = UUID().uuidString
    /// openalex 或 arxiv
    public var source: String
    public var q: String
    public var yearFrom: Int?
    /// relevance（默认）、cited、recent
    public var sort: String?
    /// arXiv 分类
    public var cat: String?
    public var hits: Int?
    public var error: String?

    public init(source: String, q: String, yearFrom: Int? = nil, sort: String? = nil, cat: String? = nil) {
        self.source = source
        self.q = q
        self.yearFrom = yearFrom
        self.sort = sort
        self.cat = cat
    }
}

/// 找论文的计划：模型对要求的理解、入选标准、检索式。研究者能看到并修改每一项
public struct FindPlan: Codable, Hashable, Sendable {
    public var understanding = ""
    public var criteria: [String] = []
    public var queries: [FindQuery] = []
    /// 知网专业检索式（知网没有开放接口，由研究者自己去检索）
    public var cnki = ""
    public init() {}
}

/// 按要求找论文。论文只来自检索接口，模型只负责拟检索式和按摘要筛选，不会凭记忆列论文。
public enum Finder {
    nonisolated(unsafe) public static var openAlexBase = "https://api.openalex.org"
    nonisolated(unsafe) public static var retryScale = 1.0
    static let arxivIDRx = Rx(#"arxiv\.org/(?:abs|pdf)/(\d{4}\.\d{4,5})|10\.48550/arxiv\.(\d{4}\.\d{4,5})"#, [.caseInsensitive])

    /// 模型输出的计划是一个 JSON 对象；容忍前后多余的文字和代码块标记
    public static func parsePlan(_ text: String) -> FindPlan? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return nil }
        var p = FindPlan()
        p.understanding = d["understanding"] as? String ?? ""
        p.criteria = (d["criteria"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        p.cnki = (d["cnki"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        for q in d["queries"] as? [[String: Any]] ?? [] {
            let src = (q["source"] as? String ?? "openalex").lowercased(), text = (q["q"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard ["openalex", "arxiv"].contains(src), !text.isEmpty else { continue }
            let year = (q["year_from"] as? Int) ?? (q["year_from"] as? String).flatMap(Int.init)
            p.queries.append(FindQuery(source: src, q: text, yearFrom: year.flatMap { (1900...2100).contains($0) ? $0 : nil },
                                       sort: q["sort"] as? String, cat: (q["cat"] as? String).flatMap { $0.isEmpty ? nil : $0 }))
        }
        p.queries = Array(p.queries.prefix(6))
        return p.queries.isEmpty ? nil : p
    }

    /// 没有配置模型、或者模型没给出可用的计划时：直接拿原话当检索词
    public static func fallbackPlan(_ requirement: String, field: String) -> FindPlan {
        var p = FindPlan()
        let q = requirement.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        p.understanding = "直接用你输入的文字检索（没有经过模型拟定检索式）"
        p.queries = [FindQuery(source: "openalex", q: String(q.prefix(200)))]
        let ascii = q.unicodeScalars.allSatisfy { $0.isASCII }
        if field == "cs", ascii { p.queries.append(FindQuery(source: "arxiv", q: "all:" + q.split(separator: " ").prefix(6).joined(separator: " AND all:"))) }
        return p
    }

    public static func run(_ q: FindQuery, apiKey: String, session: URLSession) async throws -> [FeedItem] {
        q.source == "arxiv" ? try await arxiv(q, session: session) : try await openAlex(q, apiKey: apiKey, session: session)
    }

    static func arxiv(_ q: FindQuery, session: URLSession) async throws -> [FeedItem] {
        var query = q.q
        if let c = q.cat, !query.contains("cat:") { query = "(\(query)) AND cat:\(c)" }
        var items = try await Discover.arxivQuery(query, max: 25, session: session, sortBy: q.sort == "recent" ? "submittedDate" : "relevance")
        if let y = q.yearFrom { items = items.filter { $0.date >= "\(y)" } }
        return items.map {
            var it = $0
            it.source = "arXiv"
            // 作者备注里写明了会议或期刊的保留，其余（页数、图表数之类）统一显示成 arXiv 加年份
            if !Discover.venues.contains(where: { it.venue.localizedCaseInsensitiveContains($0) }) { it.venue = "arXiv " + it.date.prefix(4) }
            return it
        }
    }

    static func openAlex(_ q: FindQuery, apiKey: String, session: URLSession) async throws -> [FeedItem] {
        guard var c = URLComponents(string: openAlexBase + "/works") else { throw FetchError.failed("OpenAlex 地址无效") }
        c.queryItems = [URLQueryItem(name: "search", value: q.q), URLQueryItem(name: "per-page", value: "25"),
                        URLQueryItem(name: "select", value: "id,title,publication_year,publication_date,cited_by_count,doi,type,best_oa_location,primary_location,abstract_inverted_index,authorships")]
        if let y = q.yearFrom { c.queryItems?.append(URLQueryItem(name: "filter", value: "publication_year:>\(y - 1)")) }
        if q.sort == "cited" { c.queryItems?.append(URLQueryItem(name: "sort", value: "cited_by_count:desc")) }
        if q.sort == "recent" { c.queryItems?.append(URLQueryItem(name: "sort", value: "publication_date:desc")) }
        if !apiKey.isEmpty { c.queryItems?.append(URLQueryItem(name: "api_key", value: apiKey)) }
        guard let url = c.url else { throw FetchError.failed("检索式无法编码") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        var (data, resp) = try await session.data(for: req)
        var code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if code == 429 {
            // 429 既可能是一时的限流，也可能是当天的额度用完：先等一下重试一次
            try await Task.sleep(nanoseconds: UInt64(2e9 * retryScale))
            (data, resp) = try await session.data(for: req)
            code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        }
        if code == 429 { throw FetchError.failed(apiKey.isEmpty ? "OpenAlex 限流或额度用完了（没有 Key 时和同一网络的人共用每天的免费额度）。稍后再试，或者点右上角填一个免费的 OpenAlex Key" : "OpenAlex 限流或今天的额度用完了，稍后再试") }
        guard code == 200 else { throw FetchError.failed("OpenAlex 返回 HTTP \(code)") }
        return try parseOpenAlex(data)
    }

    /// 解析 OpenAlex 的检索结果。返回的不是 JSON（例如被拦截返回了网页）时报错，而不是当成"没有结果"
    public static func parseOpenAlex(_ data: Data) throws -> [FeedItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let results = obj["results"] as? [[String: Any]] else {
            throw FetchError.failed("OpenAlex 返回的不是预期的数据")
        }
        return results.compactMap { w in
            guard let title = (w["title"] as? String).map(Discover.clean), !title.isEmpty, let wid = (w["id"] as? String)?.split(separator: "/").last else { return nil }
            let primary = w["primary_location"] as? [String: Any] ?? [:], best = w["best_oa_location"] as? [String: Any] ?? [:]
            let doi = w["doi"] as? String ?? ""
            let landing = [primary["landing_page_url"], best["landing_page_url"]].compactMap { $0 as? String }
            let year = w["publication_year"] as? Int
            var it = FeedItem(id: "oa_\(wid)", title: title, authors: "", abstract: abstract(w["abstract_inverted_index"] as? [String: [Int]]), url: doi.isEmpty ? (landing.first ?? "https://openalex.org/\(wid)") : doi,
                              pdfURL: best["pdf_url"] as? String ?? "", venue: "", date: w["publication_date"] as? String ?? year.map(String.init) ?? "")
            // 预印本在 arXiv 上的，用 arXiv 的编号和 PDF（和从 arXiv 检索到的同一篇能对上）
            if let g = ([doi] + landing).lazy.compactMap({ arxivIDRx.groups($0) }).first, let ax = g[1] ?? g[2] {
                it.id = "ax_\(ax)"
                it.pdfURL = "https://arxiv.org/pdf/\(ax)"
                if doi.isEmpty || doi.lowercased().contains("arxiv") { it.url = "https://arxiv.org/abs/\(ax)" }
            }
            let names = (w["authorships"] as? [[String: Any]] ?? []).compactMap { ($0["author"] as? [String: Any])?["display_name"] as? String }
            it.authors = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? " 等" : "")
            let source = (primary["source"] as? [String: Any])?["display_name"] as? String ?? (it.id.hasPrefix("ax_") ? "arXiv" : "")
            it.venue = [source, year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            it.cited = w["cited_by_count"] as? Int
            it.source = "OpenAlex"
            return it
        }
    }

    /// OpenAlex 的摘要是倒排索引（词 → 出现的位置），还原成文字
    static func abstract(_ inv: [String: [Int]]?) -> String {
        guard let inv, !inv.isEmpty else { return "" }
        var words: [(Int, String)] = []
        for (w, ps) in inv { for p in ps { words.append((p, w)) } }
        return words.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: " ")
    }

    static func titleKey(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// 合并多条检索式的结果：同一篇（编号、DOI 或标题相同）只留一条，保留信息更全的那条。顺序是各检索式的结果轮流取，避免第一条检索式占满前排
    public static func merge(_ lists: [[FeedItem]]) -> [FeedItem] {
        var out: [FeedItem] = [], index: [String: Int] = [:]
        for i in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where i < list.count {
                let it = list[i]
                let keys = [it.id, it.url.lowercased(), "t:" + titleKey(it.title)].filter { $0.count > 3 }
                if let at = keys.lazy.compactMap({ index[$0] }).first {
                    var cur = out[at]
                    if cur.abstract.isEmpty { cur.abstract = it.abstract }
                    if cur.pdfURL.isEmpty { cur.pdfURL = it.pdfURL }
                    if cur.cited == nil { cur.cited = it.cited }
                    if !cur.id.hasPrefix("ax_"), it.id.hasPrefix("ax_") { cur.id = it.id }
                    out[at] = cur
                    for k in keys { index[k] = at }
                } else {
                    for k in keys { index[k] = out.count }
                    out.append(it)
                }
            }
        }
        return out
    }
}

extension Engine {
    /// 按要求找论文：理解要求并拟定检索式 → 执行检索 → 合并去重 → 按入选标准逐篇打分。
    /// 每一步的结果都通过回调交给界面：研究者能看到模型怎么理解的、用了哪些检索式、各命中多少篇，并可以改了检索式重来（传入 plan）。
    @discardableResult
    public func find(_ requirement: String, field: String, plan given: FindPlan? = nil,
                     onPlan: @escaping @MainActor (FindPlan) -> Void, onItems: @escaping @MainActor ([FeedItem]) -> Void) -> LiveRun {
        start(kind: "find", pid: nil, title: "找论文", key: "find") { [unowned self] run in
            run.total = 3
            var plan = given ?? Finder.fallbackPlan(requirement, field: field)
            if given == nil, self.config.isConfigured {
                run.addLog("理解要求，拟定检索式…")
                let f = DateFormatter()
                f.dateFormat = "yyyy-MM-dd"
                let focus = self.config.focus(for: field).trimmingCharacters(in: .whitespacesAndNewlines)
                let system = self.prompts.text("_find_plan.md", field).replacingOccurrences(of: "{{field}}", with: Field.name(field))
                    .replacingOccurrences(of: "{{today}}", with: f.string(from: Date())).replacingOccurrences(of: "{{focus}}", with: focus.isEmpty ? "未填写" : focus)
                if let c = try? await self.call(run, role: "fast", messages: [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: requirement)], onEvent: { _ in }),
                   let p = Finder.parsePlan(c.result.text) { plan = p } else { run.addLog("模型没有给出可用的检索计划，改用原话直接检索") }
                try Task.checkCancellation()
            }
            for i in plan.queries.indices { plan.queries[i].hits = nil; plan.queries[i].error = nil }
            onPlan(plan)
            run.done = 1

            run.addLog("检索 \(plan.queries.count) 条检索式…")
            let key = self.secrets.key(for: "openalex")
            var lists: [[FeedItem]] = []
            for i in plan.queries.indices {
                try Task.checkCancellation()
                do {
                    let got = try await Finder.run(plan.queries[i], apiKey: key, session: self.fetcher.session)
                    plan.queries[i].hits = got.count
                    lists.append(got)
                } catch is CancellationError { throw CancellationError() } catch { plan.queries[i].error = error.localizedDescription }
                onPlan(plan)
            }
            var items = Finder.merge(lists)
            guard !items.isEmpty else {
                throw FetchError.failed(plan.queries.compactMap(\.error).first ?? "这些检索式都没有命中。可以把检索词改短、换同义词后再试")
            }
            onItems(items)
            run.done = 2
            run.addLog("检索到 \(lists.reduce(0) { $0 + $1.count }) 条，去重后 \(items.count) 篇")
            guard self.config.isConfigured else { run.done = 3; return }

            // 按入选标准逐篇打分：只看前 60 篇，控制调用次数
            let n = min(items.count, 60)
            run.addLog("按入选标准筛选 \(n) 篇…")
            let target = "研究者这次要找的论文：\(requirement)" + (plan.criteria.isEmpty ? "" : "\n入选标准：\n" + plan.criteria.map { "- " + $0 }.joined(separator: "\n"))
            let head = try await self.screenBatches(run, Array(items.prefix(n)), field: field, target: target) { scored in
                onItems(scored + items.dropFirst(n))
            }
            items = head.sorted { ($0.score ?? -1, $0.cited ?? 0) > ($1.score ?? -1, $1.cited ?? 0) } + items.dropFirst(n)
            onItems(items)
            run.done = 3
            run.addLog("完成：\(head.filter { ($0.score ?? 0) >= 4 }.count) 篇密切相关，\(head.filter { $0.score == 3 }.count) 篇相邻")
        }
    }
}

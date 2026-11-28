import Foundation

public enum FetchError: LocalizedError {
    case failed(String)
    public var errorDescription: String? { if case let .failed(m) = self { return m }; return nil }
}

public struct Fetcher: Sendable {
    public let session: URLSession
    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    public init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 300
        c.urlCache = nil
        c.httpAdditionalHeaders = ["User-Agent": Fetcher.ua, "Accept": "application/pdf,*/*"]
        self.session = URLSession(configuration: c)
    }

    public func downloadPDF(_ url: String) async throws -> Data {
        guard let u = URL(string: url) else { throw FetchError.failed("链接无效") }
        let (data, resp): (Data, URLResponse)
        do { (data, resp) = try await session.data(from: u) } catch { throw FetchError.failed(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else {
            throw FetchError.failed("HTTP \(code)" + (url.contains("openreview") && [403, 429].contains(code) ? "（OpenReview 人机验证拦截）" : ""))
        }
        guard data.prefix(4) == Data("%PDF".utf8) else { throw FetchError.failed("返回的不是 PDF（可能需要登录或人机验证）") }
        return data
    }

    static func norm(_ s: String) -> String {
        Rx(#"[^a-z0-9]+"#).replace(s.lowercased(), " ").trimmingCharacters(in: .whitespaces)
    }

    /// 编辑距离换算的相似度（0–1）
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a.utf8), y = Array(b.utf8)
        if x.isEmpty || y.isEmpty { return x.count == y.count ? 1 : 0 }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return 1 - Double(prev[y.count]) / Double(max(x.count, y.count))
    }

    static func entries(_ xml: String) -> [(id: String, title: String)] {
        let entryRx = Rx(#"<entry>([\s\S]*?)</entry>"#)
        return entryRx.all(xml).compactMap { m in
            guard let r = Range(m.range(at: 1), in: xml) else { return nil }
            let e = String(xml[r])
            guard let id = Rx(#"<id>[^<]*/abs/([^<]+)</id>"#).groups(e)?[1],
                  let title = Rx(#"<title>([\s\S]*?)</title>"#).groups(e)?[1] else { return nil }
            return (id, Rx(#"\s+"#).replace(title, " ").trimmingCharacters(in: .whitespaces))
        }
    }

    /// 按标题在 arXiv 找预印本，标题相似度足够高才算命中
    public func arxivSearch(title: String) async -> (id: String, title: String, sim: Double)? {
        let words = Fetcher.norm(title).split(separator: " ").prefix(14)
        guard words.count >= 2 else { return nil }
        var comps = URLComponents(string: "https://export.arxiv.org/api/query")!
        comps.queryItems = [URLQueryItem(name: "search_query", value: "ti:\"\(words.joined(separator: " "))\""),
                            URLQueryItem(name: "max_results", value: "5")]
        guard let u = comps.url, let (data, _) = try? await session.data(from: u),
              let xml = String(data: data, encoding: .utf8) else { return nil }
        let want = Fetcher.norm(title)
        let best = Fetcher.entries(xml).map { ($0.id, $0.title, Fetcher.similarity(Fetcher.norm($0.title), want)) }.max { $0.2 < $1.2 }
        guard let best, best.2 >= 0.88 else { return nil }
        return best
    }

    /// 用 arXiv 编号查标题（粘贴链接导入时用）
    public func arxivTitle(id: String) async -> String? {
        guard let u = URL(string: "https://export.arxiv.org/api/query?id_list=\(id)"),
              let (data, _) = try? await session.data(from: u), let xml = String(data: data, encoding: .utf8) else { return nil }
        return Fetcher.entries(xml).first?.title
    }

    /// 依次尝试：原链接 → 按标题检索 arXiv
    public func fetch(_ meta: PaperMeta, log: @Sendable (String) -> Void) async throws -> (data: Data, source: String) {
        var tried: [String] = []
        if !meta.pdfURL.isEmpty {
            log("下载 \(meta.pdfURL)")
            do { return (try await downloadPDF(meta.pdfURL), meta.pdfURL) } catch {
                tried.append("原始链接：\(error.localizedDescription)")
                log("失败：\(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        if !meta.title.hasPrefix("http") {
            log("按标题在 arXiv 检索预印本…")
            if let hit = await arxivSearch(title: meta.title) {
                let url = "https://arxiv.org/pdf/\(hit.id)"
                log(String(format: "找到 arXiv:%@（标题相似度 %.2f）", hit.id, hit.sim))
                try await Task.sleep(nanoseconds: 1_000_000_000)
                do { return (try await downloadPDF(url), url) } catch { tried.append("arXiv：\(error.localizedDescription)") }
            } else {
                tried.append("arXiv：没有找到标题匹配的预印本")
            }
        }
        throw FetchError.failed(tried.isEmpty ? "没有可用链接" : tried.joined(separator: "；"))
    }
}

// MARK: - OpenReview 数据整理

/// 把 OpenReview API 返回的 notes（审稿、回复、讨论、meta-review、决定）整理成 Markdown。
/// 不同会议和年份的表单字段不一样，所以按字段原样输出，不写死字段名。
public enum OpenReviewFormat {
    public struct Result {
        public var markdown: String
        public var title: String?
        public var scores: String?
        public var reviewCount: Int
    }

    static func value(_ any: Any?) -> String {
        guard let any else { return "" }
        if let d = any as? [String: Any] { return value(d["value"]) }
        if let s = any as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let a = any as? [Any] { return a.map { value($0) }.joined(separator: "; ") }
        if let n = any as? NSNumber { return n.stringValue }
        return "\(any)"
    }

    static func who(_ note: [String: Any]) -> String {
        let sig = ((note["signatures"] as? [String])?.first ?? "").split(separator: "/").last.map(String.init) ?? ""
        if sig.hasPrefix("Reviewer_") { return "审稿人 " + sig.dropFirst("Reviewer_".count) }
        if sig == "Authors" { return "作者" }
        if sig.hasPrefix("Area_Chair") { return "领域主席（AC）" }
        if sig.hasPrefix("Senior_Area_Chair") { return "高级领域主席（SAC）" }
        if sig == "Program_Chairs" { return "程序主席（PC）" }
        return sig.isEmpty ? "匿名" : sig.replacingOccurrences(of: "_", with: " ")
    }

    static func kind(_ note: [String: Any]) -> String {
        let inv = ((note["invitations"] as? [String]) ?? []).joined(separator: " ")
        if inv.contains("Official_Review") { return "review" }
        if inv.contains("Meta_Review") { return "meta" }
        if inv.contains("Decision") { return "decision" }
        if inv.contains("Withdrawal") || inv.contains("Desk_Reject") { return "status" }
        return "comment"
    }

    static func date(_ note: [String: Any], _ key: String) -> String {
        guard let ms = (note[key] as? NSNumber)?.doubleValue else { return "" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    static func body(_ note: [String: Any], skip: Set<String> = []) -> String {
        guard let content = note["content"] as? [String: Any] else { return "" }
        // 常见字段按阅读顺序排在前面，其余按字母序
        let pref = ["title", "summary", "paper_summary", "soundness", "presentation", "contribution", "informativeness", "strengths",
                    "critical_strengths", "weaknesses", "critical_weaknesses", "questions", "questions_for_authors", "limitations",
                    "rating", "confidence", "recommendation", "metareview", "decision", "comment", "rebuttal"]
        let keys = content.keys.filter { !skip.contains($0) && !$0.hasPrefix("_") }.sorted { a, b in
            let ia = pref.firstIndex(of: a) ?? 999, ib = pref.firstIndex(of: b) ?? 999
            return ia != ib ? ia < ib : a < b
        }
        var out: [String] = []
        for k in keys {
            let v = value(content[k])
            if v.isEmpty || k == "flag_for_ethics_review" && v.lowercased().hasPrefix("no") { continue }
            out.append(v.count < 60 && !v.contains("\n") ? "**\(k)**：\(v)" : "**\(k)**\n\n\(v)")
        }
        return out.joined(separator: "\n\n")
    }

    public static func format(notesJSON: Data, forumID: String) -> Result? {
        guard let root = try? JSONSerialization.jsonObject(with: notesJSON) as? [String: Any],
              let notes = root["notes"] as? [[String: Any]], !notes.isEmpty else { return nil }
        let cdate: ([String: Any]) -> Double = { ($0["cdate"] as? NSNumber)?.doubleValue ?? 0 }
        let submission = notes.first { ($0["id"] as? String) == forumID }
        let title = submission.map { value(($0["content"] as? [String: Any])?["title"]) }
        let venue = submission.map { value(($0["content"] as? [String: Any])?["venue"]) } ?? ""
        let others = notes.filter { ($0["id"] as? String) != forumID }.sorted { cdate($0) < cdate($1) }
        var children: [String: [[String: Any]]] = [:]
        for n in others { children[(n["replyto"] as? String) ?? forumID, default: []].append(n) }

        let reviews = others.filter { kind($0) == "review" }
        func score(_ n: [String: Any], _ k: String) -> String {
            let v = value((n["content"] as? [String: Any])?[k])
            return Rx(#"^\s*(\d+(?:\.\d+)?)"#).groups(v)?[1] ?? v
        }
        let ratings = reviews.map { score($0, "rating") }.filter { !$0.isEmpty }
        let confs = reviews.map { score($0, "confidence") }.filter { !$0.isEmpty }

        var md: [String] = []
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        md.append("# OpenReview 审稿记录\n\n获取时间：\(fmt.string(from: Date()))" + (venue.isEmpty ? "" : "　状态：\(venue)"))
        if !ratings.isEmpty {
            md.append("**评分汇总**：\(ratings.joined(separator: " / "))" + (confs.isEmpty ? "" : "（置信度 \(confs.joined(separator: " / "))）"))
        }

        func thread(_ parent: String, depth: Int) {
            for n in children[parent] ?? [] where kind(n) == "comment" || depth > 0 {
                guard let id = n["id"] as? String else { continue }
                md.append("\(String(repeating: "#", count: min(6, 3 + depth))) 回复 · \(who(n))（\(date(n, "cdate"))）\n\n\(body(n))")
                thread(id, depth: depth + 1)
            }
        }

        for n in reviews {
            guard let id = n["id"] as? String else { continue }
            var head = "## \(who(n))"
            let r = score(n, "rating"), c = score(n, "confidence")
            if !r.isEmpty { head += " · 评分 \(r)" }
            if !c.isEmpty { head += " · 置信度 \(c)" }
            var info = "提交于 \(date(n, "cdate"))"
            if let t = (n["tmdate"] as? NSNumber)?.doubleValue, t - cdate(n) > 3_600_000 {
                info += "，最后修改于 \(date(n, "tmdate"))（提交后改过，可能包含改分）"
            }
            md.append("\(head)\n\n\(info)\n\n\(body(n))")
            thread(id, depth: 0)
        }
        for n in others where kind(n) == "meta" {
            md.append("## Meta-Review · \(who(n))（\(date(n, "cdate"))）\n\n\(body(n))")
            if let id = n["id"] as? String { thread(id, depth: 0) }
        }
        for n in others where kind(n) == "decision" || kind(n) == "status" {
            md.append("## \(kind(n) == "decision" ? "录用决定" : "稿件状态变更")（\(date(n, "cdate"))）\n\n\(body(n))")
        }
        let general = (children[forumID] ?? []).filter { kind($0) == "comment" }
        if !general.isEmpty {
            md.append("## 其他讨论")
            for n in general {
                guard let id = n["id"] as? String else { continue }
                md.append("### \(who(n))（\(date(n, "cdate"))）\n\n\(body(n))")
                thread(id, depth: 1)
            }
        }
        return Result(markdown: md.joined(separator: "\n\n"), title: (title ?? "").isEmpty ? nil : title,
                      scores: ratings.isEmpty ? nil : ratings.joined(separator: "/"), reviewCount: reviews.count)
    }
}

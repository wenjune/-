import CryptoKit
import Foundation

public enum CSVImport {
    static let aliases: [(field: String, names: [String])] = [
        ("title", ["title", "标题", "论文", "论文标题", "题目", "name", "paper"]),
        ("url", ["url", "link", "链接", "地址", "openreview", "arxiv", "论文链接", "网址", "forum"]),
        ("pdf_url", ["pdf", "pdf_url", "pdf链接", "pdf地址"]),
        ("tags", ["tags", "tag", "标签", "分组", "精选分组", "方向", "类别", "category", "group", "manual tags"]),
        ("note", ["note", "备注", "说明", "内容", "tldr", "简介", "摘要", "abstract", "abstract note", "notes"]),
        ("venue", ["venue", "会议", "来源", "期刊", "conference", "publication title", "journal"]),
        ("file", ["file", "文件", "本地文件", "file attachments", "attachments"]),
        ("field", ["field", "学科", "学科版本", "discipline"]),
        ("score", ["score", "分数", "当前分数", "评分", "rating"]),
    ]

    static func normHeader(_ h: String) -> String {
        h.lowercased().filter { !" \t_-（）()".contains($0) }
    }

    /// 支持引号、引号内换行和三种分隔符（逗号、制表符、分号）
    public static func rows(_ text: String) -> [[String]] {
        var t = text
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }
        let firstLine = t.prefix { $0 != "\n" && $0 != "\r\n" }
        let counts = [",", "\t", ";"].map { d in (d, firstLine.filter { String($0) == d }.count) }
        let delim: Character = counts.max { $0.1 < $1.1 }.flatMap { $0.1 > 0 ? Character($0.0) : nil } ?? ","

        var out: [[String]] = [], row: [String] = [], field = ""
        var inQuotes = false
        var i = t.startIndex
        while i < t.endIndex {
            let c = t[i]
            if inQuotes {
                if c == "\"" {
                    let n = t.index(after: i)
                    if n < t.endIndex, t[n] == "\"" { field.append("\""); i = n } else { inQuotes = false }
                } else { field.append(c) }
            } else if c == "\"" {
                inQuotes = true
            } else if c == delim {
                row.append(field); field = ""
            } else if c == "\n" || c == "\r\n" || c == "\r" {
                row.append(field); field = ""
                if row.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { out.append(row) }
                row = []
            } else { field.append(c) }
            i = t.index(after: i)
        }
        row.append(field)
        if row.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { out.append(row) }
        return out
    }

    public static func paperID(title: String, url: String) -> String {
        if let g = Rx(#"openreview\.net/(?:forum|pdf|attachment)\?id=([\w\-]+)"#).groups(url), let id = g[1] { return "or_" + id }
        if let g = Rx(#"arxiv\.org/(?:abs|pdf|html)/(\d{4}\.\d{4,5})"#).groups(url), let id = g[1] { return "ax_" + id }
        let key = Rx(#"\W+"#).replace((title.isEmpty ? url : title).lowercased(), " ").trimmingCharacters(in: .whitespaces)
        let hash = Insecure.SHA1.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "p_" + hash.prefix(10)
    }

    public static func derivePDFURL(_ url: String) -> String {
        if let g = Rx(#"openreview\.net/(?:forum|pdf)\?id=([\w\-]+)"#).groups(url), let id = g[1] {
            return "https://openreview.net/pdf?id=\(id)"
        }
        if let g = Rx(#"arxiv\.org/(?:abs|pdf|html)/(\d{4}\.\d{4,5}(?:v\d+)?)"#).groups(url), let id = g[1] {
            return "https://arxiv.org/pdf/\(id)"
        }
        if url.lowercased().split(separator: "?").first?.hasSuffix(".pdf") == true { return url }
        return ""
    }

    public static func openReviewID(_ url: String) -> String? {
        Rx(#"openreview\.net/(?:forum|pdf|attachment)\?id=([\w\-]+)"#).groups(url)?[1]
    }

    public static func parse(_ text: String) -> [PaperMeta] {
        let rows = self.rows(text)
        guard let first = rows.first else { return [] }
        let normed = first.map(normHeader)
        var col: [String: Int] = [:]
        for (field, names) in aliases {
            let wanted = Set(names.map(normHeader))
            if let i = normed.indices.first(where: { !col.values.contains($0) && wanted.contains(normed[$0]) }) {
                col[field] = i
            }
        }
        var header: [String]? = first
        var data = Array(rows.dropFirst())
        if col["title"] == nil, col["url"] == nil {
            // 没有表头：第一列当标题，第二列当链接
            col = first.count > 1 ? ["title": 0, "url": 1] : ["title": 0]
            header = nil
            data = rows
        }
        var out: [PaperMeta] = []
        for r in data {
            func get(_ f: String) -> String {
                guard let i = col[f], i < r.count else { return "" }
                return r[i].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var title = get("title"), url = get("url")
            if title.isEmpty, url.isEmpty { continue }
            if url.isEmpty, title.hasPrefix("http") { url = title }
            if title.isEmpty { title = url }
            var m = PaperMeta(id: paperID(title: title, url: url), title: title)
            m.url = url
            m.pdfURL = get("pdf_url").isEmpty ? derivePDFURL(url) : get("pdf_url")
            m.tags = get("tags").split(whereSeparator: { ";；,，/|".contains($0) })
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            m.note = get("note")
            m.venue = get("venue")
            // Zotero 的附件列可能有多个路径，用分号隔开，取第一个 PDF
            if let f = get("file").split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { $0.lowercased().hasSuffix(".pdf") }) { m.localFile = f }
            let fld = get("field").lowercased()
            if fld.contains("传播") || fld.contains("comm") || fld.contains("新闻") { m.field = "comm" } else if fld.contains("计算机") || fld == "cs" { m.field = "cs" }
            m.score = get("score")
            if let header {
                for (i, h) in header.enumerated() where !col.values.contains(i) && i < r.count {
                    let v = r[i].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !v.isEmpty { m.extra[h.trimmingCharacters(in: .whitespaces)] = v }
                }
            }
            out.append(m)
        }
        return out
    }

    /// 每行一个链接（arXiv、OpenReview、PDF 直链），可在链接后用空格或制表符跟标题
    public static func parseLinks(_ text: String) -> [PaperMeta] {
        var out: [PaperMeta] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard let g = Rx(#"(https?://\S+)"#).groups(s), let url = g[1] else { continue }
            let rest = s.replacingOccurrences(of: url, with: "").trimmingCharacters(in: CharacterSet(charactersIn: " \t,，"))
            var m = PaperMeta(id: paperID(title: rest, url: url), title: rest.isEmpty ? url : rest)
            m.url = url
            m.pdfURL = derivePDFURL(url)
            out.append(m)
        }
        return out
    }
}

// MARK: - 知网等文献库的导出格式

/// 解析从知网（CNKI）、万方、Zotero 等导出的题录文本。支持 EndNote（%T）、RefWorks（T1）、NoteExpress（{Title}:）
/// 三种标签格式，以及 GB/T 7714 参考文献格式（[1]作者.标题[J].刊名,年,卷(期):页码.）。
public enum CitationImport {
    static let gbRx = Rx(#"^\s*(?:\[\d+\]|\d+[\.、])?\s*(.+?)\.\s*(.+?)\[(J|D|C|M|N|R|EB/OL|J/OL)\]\s*[\./]?\s*(.*)$"#)

    public static func looksLikeCitations(_ text: String) -> Bool {
        Rx(#"(?m)^\s*(%T |T1 |\{Title\}:|TI  - )"#).test(text) || text.split(whereSeparator: \.isNewline).contains { gbRx.test(String($0)) }
    }

    public static func parse(_ text: String, field: String?) -> [PaperMeta] {
        var out: [PaperMeta] = []
        var cur: [String: [String]] = [:]
        func flush() {
            defer { cur = [:] }
            guard let title = cur["title"]?.first, !title.isEmpty else { return }
            let url = cur["url"]?.first ?? ""
            var m = PaperMeta(id: CSVImport.paperID(title: title, url: url), title: title)
            m.url = url
            m.pdfURL = CSVImport.derivePDFURL(url)
            m.venue = [cur["journal"]?.first, cur["year"]?.first].compactMap { $0 }.joined(separator: " ")
            m.tags = Array((cur["keyword"] ?? []).flatMap { $0.split(whereSeparator: { ";；,，".contains($0) }) }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(6))
            m.note = cur["abstract"]?.first ?? ""
            if let a = cur["author"], !a.isEmpty { m.extra["作者"] = a.joined(separator: "; ") }
            m.field = field
            out.append(m)
        }
        // 各格式的标签 → 统一字段
        let tags: [(Rx, String)] = [
            (Rx(#"^(?:%T|T1|TI  -|\{Title\}:)\s*(.+)$"#), "title"),
            (Rx(#"^(?:%A|A1|AU  -|\{Author\}:)\s*(.+)$"#), "author"),
            (Rx(#"^(?:%J|JF|JO  -|T2  -|\{Journal\}:)\s*(.+)$"#), "journal"),
            (Rx(#"^(?:%D|YR|PY  -|\{Year\}:)\s*(.+)$"#), "year"),
            (Rx(#"^(?:%K|K1|KW  -|\{Keywords\}:)\s*(.+)$"#), "keyword"),
            (Rx(#"^(?:%X|AB|AB  -|\{Abstract\}:)\s*(.+)$"#), "abstract"),
            (Rx(#"^(?:%U|LK|UR  -|\{URL\}:)\s*(.+)$"#), "url"),
        ]
        let startRx = Rx(#"^(%0|RT|TY  -|\{Reference Type\}:)\s"#)
        var tagged = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if startRx.test(line + " ") { flush(); tagged = true; continue }
            var hit = false
            for (rx, key) in tags {
                if let v = rx.groups(line)?[1] {
                    if key == "title", cur["title"] != nil { flush() }
                    cur[key, default: []].append(v.trimmingCharacters(in: .whitespaces))
                    hit = true; tagged = true
                    break
                }
            }
            if hit || tagged { continue }
            // GB/T 7714：一行一条
            if let g = gbRx.groups(line), let authors = g[1], let title = g[2] {
                cur = ["title": [title.trimmingCharacters(in: .whitespaces)], "author": [authors]]
                if let rest = g[4] {
                    if let j = rest.split(separator: ",").first { cur["journal"] = [String(j).trimmingCharacters(in: .whitespaces)] }
                    if let y = Rx(#"((?:19|20)\d{2})"#).groups(rest)?[1] { cur["year"] = [y] }
                }
                flush()
            }
        }
        flush()
        return out
    }
}

extension Store {
    /// 按标题找一篇还没有全文的论文（拖入 PDF 时，把它挂到已经导入的题录上，而不是新建一篇）。
    /// 知网下载的文件名是"标题_作者.pdf"，所以文件名和 PDF 里识别到的标题都拿来比。
    public func findWithoutText(matching candidates: [String]) -> String? {
        func norm(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { $0.properties.isAlphabetic || $0.properties.numericType != nil }) }
        let cands = candidates.map(norm).filter { $0.count >= 4 }
        guard !cands.isEmpty else { return nil }
        let lib = library()
        for pid in lib.order {
            guard let m = lib.papers[pid], !hasText(pid) else { continue }
            let t = norm(m.title)
            guard t.count >= 4 else { continue }
            if cands.contains(where: { $0 == t || ($0.count > 8 && t.count > 8 && ($0.hasPrefix(t) || t.hasPrefix($0))) }) { return pid }
        }
        return nil
    }
}

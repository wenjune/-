import CryptoKit
import Foundation

public enum CSVImport {
    static let aliases: [(field: String, names: [String])] = [
        ("title", ["title", "标题", "论文", "论文标题", "题目", "name", "paper"]),
        ("url", ["url", "link", "链接", "地址", "openreview", "arxiv", "论文链接", "网址", "forum"]),
        ("pdf_url", ["pdf", "pdf_url", "pdf链接", "pdf地址"]),
        ("tags", ["tags", "tag", "标签", "分组", "精选分组", "方向", "类别", "category", "group"]),
        ("note", ["note", "notes", "备注", "说明", "内容", "tldr", "简介", "摘要", "abstract"]),
        ("venue", ["venue", "会议", "来源", "期刊", "conference"]),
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

import Foundation
import PDFKit

/// 模型输出里的一条引文：【P5 "原文引句"】或【P5·表2 "..."】或【P5】
public struct Citation: Hashable {
    public var page: Int
    public var label: String
    public var quote: String

    public init(page: Int, label: String, quote: String) {
        self.page = page
        self.label = label
        self.quote = quote
    }
}

/// 核验结果
public struct CiteCheck: Hashable {
    public enum Status: String { case exact, approx, missing, pageOnly, badPage }
    public var status: Status
    /// 实际找到的页码（可能和模型标注的不同）
    public var page: Int
    /// 在该页原始文本中的 UTF-16 范围，用于在 PDF 里高亮
    public var range: NSRange?

    public init(status: Status, page: Int, range: NSRange?) {
        self.status = status
        self.page = page
        self.range = range
    }
}

public enum CiteParser {
    static let citeRx = Rx(#"【\s*[PpＰ]\.?\s*(\d{1,4})([^】\n]{0,600})】"#)
    static let quoteRx = Rx(#"["“「『](.+)["”」』]"#)
    static let trimSet = CharacterSet(charactersIn: " ·|｜,，:：;；-—–\t")

    /// 把引文替换成占位符 ⟦C0⟧、⟦C1⟧…，避免引句里的特殊字符干扰 Markdown 解析；渲染后再由网页端换成可点击的标签
    public static func extract(_ md: String) -> (md: String, cites: [Citation]) {
        let matches = citeRx.all(md)
        guard !matches.isEmpty else { return (md, []) }
        var out = "", cites: [Citation] = []
        var last = md.startIndex
        for m in matches {
            guard let whole = Range(m.range, in: md), let pr = Range(m.range(at: 1), in: md),
                  let rr = Range(m.range(at: 2), in: md), let page = Int(md[pr]) else { continue }
            let rest = String(md[rr])
            var quote = "", label = rest
            if let g = quoteRx.groups(rest), let q = g[1], let full = g[0] {
                quote = q.trimmingCharacters(in: .whitespaces)
                label = rest.replacingOccurrences(of: full, with: "")
            }
            label = label.trimmingCharacters(in: trimSet)
            out += md[last..<whole.lowerBound]
            out += "⟦C\(cites.count)⟧"
            cites.append(Citation(page: page, label: label, quote: quote))
            last = whole.upperBound
        }
        out += md[last...]
        return (out, cites)
    }
}

extension CiteParser {
    static let badCloseRx = Rx(#"(【\s*[PpＰ]\.?\s*\d{1,4}[^】\n]{0,600}?["”」』])\s*[\]）)]"#)

    /// 模型偶尔把出处的右括号写成 ] 或 ），这里改回 】，否则这条出处无法识别和核验
    public static func repairBrackets(_ md: String) -> String {
        badCloseRx.replace(md, "$1】")
    }

    /// 改写第 i 条出处的页码和引句（i 和 extract 返回的顺序一致），其余内容不动
    public static func rewrite(_ md: String, fixes: [Int: (page: Int, quote: String)]) -> String {
        var out = md
        for (i, m) in citeRx.all(md).enumerated().reversed() {
            guard let fix = fixes[i], let whole = Range(m.range, in: out), let rr = Range(m.range(at: 2), in: md) else { continue }
            let rest = String(md[rr])
            var label = rest
            if let g = quoteRx.groups(rest), let full = g[0] { label = rest.replacingOccurrences(of: full, with: "") }
            label = label.trimmingCharacters(in: trimSet)
            out.replaceSubrange(whole, with: "【P\(fix.page)" + (label.isEmpty ? "" : "·\(label)") + " \"\(fix.quote)\"】")
        }
        return out
    }
}

/// 归一化文字时保留数字中有意义的符号，并记录字符在原文里的位置。
/// 这样比对时不受空格、换行、连字符断词、引号和连字（ﬁ）的影响。
struct NormText {
    var scalars: [UInt32] = []
    var starts: [Int] = []
    var ends: [Int] = []

    init(_ s: String) {
        scalars.reserveCapacity(s.utf16.count)
        var offset = 0
        let characters = Array(s)
        for (i, ch) in characters.enumerated() {
            let len = ch.utf16.count
            let numericBefore = i > 0 && characters[i - 1].wholeNumberValue != nil
            let numericAfter = i + 1 < characters.count && characters[i + 1].wholeNumberValue != nil
            if ["-", "−", "－", "–"].contains(ch), numericBefore || numericAfter {
                append(45, offset, len)
            } else if [".", "．", ",", "，"].contains(ch), numericBefore && numericAfter {
                append(ch == "." || ch == "．" ? 46 : 44, offset, len)
            } else if ["+", "＋", "%", "％", "<", ">", "=", "±", "≤", "≥", "≠", "×", "÷"].contains(ch) {
                for scalar in String(ch).precomposedStringWithCompatibilityMapping.unicodeScalars { append(scalar.value, offset, len) }
            } else if let a = ch.asciiValue {
                let lower = (a >= 65 && a <= 90) ? a + 32 : a
                if (lower >= 97 && lower <= 122) || (lower >= 48 && lower <= 57) { append(UInt32(lower), offset, len) }
            } else {
                for u in String(ch).precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
                where u.properties.isAlphabetic || u.properties.numericType != nil {
                    append(u.value, offset, len)
                }
            }
            offset += len
        }
    }

    private mutating func append(_ v: UInt32, _ offset: Int, _ len: Int) {
        scalars.append(v); starts.append(offset); ends.append(offset + len)
    }

    func find(_ needle: [UInt32], from: Int = 0) -> Int? {
        let n = needle.count, h = scalars.count
        guard n > 0, h >= n, from <= h - n else { return nil }
        let first = needle[0]
        var i = from
        while i <= h - n {
            if scalars[i] == first {
                var j = 1
                while j < n, scalars[i + j] == needle[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }

    func range(_ start: Int, _ count: Int) -> NSRange {
        NSRange(location: starts[start], length: ends[start + count - 1] - starts[start])
    }
}

/// 一篇论文各页的原始文本，用来核验引文并换算高亮范围
public final class PaperPages {
    public let raw: [String]
    let norm: [NormText]
    private var cache: [Citation: CiteCheck] = [:]
    private let lock = NSLock()

    public init(pages: [String]) {
        raw = pages
        norm = pages.map(NormText.init)
    }

    public convenience init?(pdf url: URL) {
        guard let doc = PDFDocument(url: url) else { return nil }
        self.init(pages: (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" })
    }

    public var pageCount: Int { raw.count }

    public func check(_ c: Citation) -> CiteCheck {
        lock.lock()
        if let hit = cache[c] { lock.unlock(); return hit }
        lock.unlock()
        let r = verify(c)
        lock.lock(); cache[c] = r; lock.unlock()
        return r
    }

    static let ellipsisRx = Rx(#"\[\s*(?:\.{3}|…)\s*\]|\.{3,}|…+"#)

    func verify(_ c: Citation) -> CiteCheck {
        let valid = c.page >= 1 && c.page <= raw.count
        let q = c.quote
        guard !q.isEmpty else { return CiteCheck(status: valid ? .pageOnly : .badPage, page: c.page, range: nil) }

        // 引句里有省略号时，各段要按顺序出现在同一页
        let segs = Self.ellipsisRx.replace(q, "\u{1}").split(separator: "\u{1}")
            .map { NormText(String($0)).scalars }.filter { $0.count >= 6 }
        guard let firstSeg = segs.first, segs.reduce(0, { $0 + $1.count }) >= 10 else {
            return CiteCheck(status: valid ? .pageOnly : .badPage, page: c.page, range: nil)
        }

        // 先查标注的页，再查相邻页，最后查全文
        var order: [Int] = []
        if valid { order += [c.page, c.page + 1, c.page - 1].filter { $0 >= 1 && $0 <= raw.count } }
        order += (1...max(raw.count, 1)).filter { !order.contains($0) && $0 <= raw.count }
        for p in order {
            let page = norm[p - 1]
            guard let s0 = page.find(firstSeg) else { continue }
            var end = s0 + firstSeg.count, ok = true
            for seg in segs.dropFirst() {
                guard let s = page.find(seg, from: end) else { ok = false; break }
                end = s + seg.count
            }
            if ok { return CiteCheck(status: .exact, page: p, range: page.range(s0, end - s0)) }
        }

        // 近似匹配：按词比对，允许模型漏掉或改动少量词。只在标注页及相邻页找。
        let qWords = Self.words(q).map(\.0)
        if qWords.count >= (q.unicodeScalars.contains { $0.value >= 0x2E80 } ? 10 : 5), valid {
            for p in [c.page, c.page + 1, c.page - 1] where p >= 1 && p <= raw.count {
                if let r = fuzzy(qWords, in: raw[p - 1]) { return CiteCheck(status: .approx, page: p, range: r) }
            }
        }
        return CiteCheck(status: valid ? .missing : .badPage, page: c.page, range: nil)
    }

    static func words(_ s: String) -> [(String, Int, Int)] {
        var out: [(String, Int, Int)] = []
        var cur = "", start = 0, offset = 0
        for ch in s {
            let len = ch.utf16.count
            if let u = ch.unicodeScalars.first, u.value >= 0x2E80, ch.isLetter {
                // 中日韩文字没有空格分词，一个字算一个词
                if !cur.isEmpty { out.append((cur, start, offset)); cur = "" }
                out.append((String(ch), offset, offset + len))
            } else if ch.isLetter || ch.isNumber {
                if cur.isEmpty { start = offset }
                cur += ch.lowercased()
            } else if !cur.isEmpty {
                out.append((cur, start, offset)); cur = ""
            }
            offset += len
        }
        if !cur.isEmpty { out.append((cur, start, offset)) }
        return out
    }

    func fuzzy(_ q: [String], in page: String) -> NSRange? {
        let pw = Self.words(page)
        let n = q.count, win = n + max(3, n / 4)
        guard pw.count >= n / 2 else { return nil }
        let anchors = Set(q.prefix(3))
        var best: (Double, Int, Int) = (0, 0, 0)
        for start in pw.indices where anchors.contains(pw[start].0) {
            let end = min(pw.count, start + win)
            // 最长公共子序列，同时记录最后一个匹配到的词，用来确定高亮范围
            var prev = [Int](repeating: 0, count: n + 1), lastHit = start
            for j in start..<end {
                var cur = [Int](repeating: 0, count: n + 1)
                for i in 1...n {
                    if q[i - 1] == pw[j].0 { cur[i] = prev[i - 1] + 1 } else { cur[i] = max(prev[i], cur[i - 1]) }
                }
                if cur[n] > prev[n] { lastHit = j }
                prev = cur
            }
            let ratio = Double(prev[n]) / Double(n)
            if ratio > best.0 { best = (ratio, start, lastHit) }
        }
        guard best.0 >= 0.8 else { return nil }
        return NSRange(location: pw[best.1].1, length: pw[best.2].2 - pw[best.1].1)
    }

    public struct Stats: Hashable {
        public var total = 0, exact = 0, approx = 0, missing = 0, pageOnly = 0
    }

    public func stats(_ cites: [Citation]) -> Stats {
        var s = Stats()
        for c in cites {
            s.total += 1
            switch check(c).status {
            case .exact: s.exact += 1
            case .approx: s.approx += 1
            case .missing, .badPage: s.missing += 1
            case .pageOnly: s.pageOnly += 1
            }
        }
        return s
    }
}

import Foundation

/// 逐点深挖：研究者在带读稿里点了某一条，只针对这一条回原文查证，把结果写在这一条的下面。
/// 这里负责两件事：把界面上显示的文字对回 Markdown 源文件里的那一条，以及把结果插进去。
public enum Dig {
    public static let marker = "**⤷ 深挖**"
    static let itemRx = Rx(#"^(\s*)((?:[-*+]|\d+[.)])\s+)(.*)$"#)
    static let noiseRx = Rx(#"⟦C\d+⟧|[*_`~\[\]()#>\s\u2009]"#)

    public struct Target: Equatable {
        /// 这一条所在的行
        public var line: Int
        /// 结果要插入的行号（这一条自己的文字之后、它的子列表之前）
        public var insertAt: Int
        /// 结果每一行前面的缩进，让它成为这一条的子块
        public var pad: String
        /// 这一条的 Markdown 原文（带引文标注）
        public var text: String
    }

    /// 去掉 Markdown 记号、引文标注和空白，只留文字，用来比对
    public static func norm(_ s: String) -> String {
        noiseRx.replace(CiteParser.extract(s).md, "")
    }

    /// 找到显示为 shown 的那一条。找不到或者有多条对得上时返回 nil
    public static func find(_ md: String, shown: String) -> Target? {
        let key = String(norm(shown).prefix(24))
        guard key.count >= 6 else { return nil }
        let lines = md.components(separatedBy: "\n")
        var fenced = false, hits: [Target] = []
        for (i, l) in lines.enumerated() {
            if l.trimmingCharacters(in: .whitespaces).hasPrefix("```") { fenced.toggle(); continue }
            guard !fenced, let g = itemRx.groups(l), let indent = g[1], let mark = g[2], let body = g[3] else { continue }
            // 这一条自己的文字可能折成了几行：后面缩进更深、又不是子列表或引用的行都算
            var end = i + 1, text = body
            while end < lines.count {
                let n = lines[end], t = n.trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty, n.prefix(while: { $0 == " " || $0 == "\t" }).count > indent.count, itemRx.groups(n) == nil, !t.hasPrefix(">") else { break }
                text += " " + t
                end += 1
            }
            if norm(text).hasPrefix(key) { hits.append(Target(line: i, insertAt: end, pad: indent + String(repeating: " ", count: mark.count), text: text)) }
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// 把结果写到这一条下面。已经深挖过的会被新结果替换。对不上位置时追加到文末
    public static func insert(_ md: String, _ target: Target?, point: String, answer: String) -> String {
        let body = answer.components(separatedBy: "\n").map { $0.replacingOccurrences(of: #"^\s*#+\s*"#, with: "", options: .regularExpression) }
        guard let t = target else {
            let quoted = body.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
            let head = "## 逐点深挖"
            return md.trimmingCharacters(in: .whitespacesAndNewlines) + (md.contains("\n" + head) ? "" : "\n\n---\n\n" + head)
                + "\n\n**针对**：\(point.prefix(80))\n\n\(quoted)\n"
        }
        var lines = md.components(separatedBy: "\n")
        var at = t.insertAt
        // 去掉这一条下面已有的深挖结果
        var j = at
        while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
        if j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).hasPrefix("> " + marker) {
            var k = j
            while k < lines.count, lines[k].trimmingCharacters(in: .whitespaces).hasPrefix(">") { k += 1 }
            lines.removeSubrange(at..<k)
        }
        var block = ["", t.pad + "> " + marker, t.pad + ">"] + body.map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? t.pad + ">" : t.pad + "> " + $0 }
        if at < lines.count, !lines[at].trimmingCharacters(in: .whitespaces).isEmpty { block.append("") }
        at = min(at, lines.count)
        lines.insert(contentsOf: block, at: at)
        return lines.joined(separator: "\n")
    }
}

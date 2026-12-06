import Foundation

/// 一篇论文和其他工作、理论的关系：AI 从正文和参考文献里整理出来，存在论文文件夹的 links.json。
/// 资料库里所有论文的 links 合起来就是关系图：论文—理论/方法、论文—论文（引用关系），以及"多篇都引用、但你还没有"的推荐。
public struct PaperLinks: Codable, Equatable, Sendable {
    public struct Concept: Codable, Hashable, Sendable {
        public var name: String
        /// 理论 / 方法 / 概念 / 数据
        public var kind: String
        public var note: String
        public init(name: String, kind: String, note: String) { self.name = name; self.kind = kind; self.note = note }
    }
    public struct Related: Codable, Hashable, Sendable {
        public var title: String
        public var authors: String
        public var year: String
        /// 继承 / 改进 / 对比 / 反驳 / 应用 / 背景
        public var relation: String
        public var why: String
        public init(title: String, authors: String = "", year: String = "", relation: String = "", why: String = "") { self.title = title; self.authors = authors; self.year = year; self.relation = relation; self.why = why }
    }
    public var concepts: [Concept] = []
    public var related: [Related] = []
    /// 研究者让 AI 解释过的内容：概念的解释、在本文中的应用、相关论文的介绍（键见 Engine.explainKey）
    public var explains: [String: String]?
    public var updated: Double = 0
    public init() {}
}

public struct GraphNode: Identifiable, Hashable, Sendable {
    public var id: String
    public var label: String
    /// paper（资料库里的论文）/ concept（理论、方法、概念）/ ref（被引用、但不在资料库里的论文）
    public var kind: String
    public var sub: String
    /// 连着几篇论文
    public var weight: Int
    public init(id: String, label: String, kind: String, sub: String, weight: Int) { self.id = id; self.label = label; self.kind = kind; self.sub = sub; self.weight = weight }
}

public struct GraphEdge: Hashable, Sendable {
    public var from: String
    public var to: String
    public var label: String
    public init(from: String, to: String, label: String) { self.from = from; self.to = to; self.label = label }
}

public struct RelationGraph: Sendable {
    public var nodes: [GraphNode] = []
    public var edges: [GraphEdge] = []
    public init() {}
}

/// "多篇论文都引用、但资料库里没有"的推荐
public struct ReadNext: Identifiable, Hashable, Sendable {
    public var id: String { key }
    public var key: String
    public var item: PaperLinks.Related
    /// 资料库里哪些论文引用了它
    public var citedBy: [String]
}

extension Store {
    public func links(_ id: String) -> PaperLinks? { readJSON(PaperLinks.self, from: paperDir(id).appendingPathComponent("links.json")) }
    func saveLinks(_ id: String, _ l: PaperLinks) { writeJSON(l, to: paperDir(id).appendingPathComponent("links.json")) }
    public func mindmap(_ id: String) -> String { readString(id, "mindmap.md") }
    public func saveMindmap(_ id: String, _ t: String) { writeString(id, "mindmap.md", t) }
}

public enum Relations {
    /// 用来比较名字是不是同一个：小写，去掉空白和标点
    public static func key(_ s: String) -> String {
        String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
    }

    /// 参考文献里的标题对上资料库里的哪一篇
    public static func match(_ title: String, in papers: [(id: String, title: String)]) -> String? {
        let k = key(title)
        guard k.count >= 6 else { return nil }
        var best: (String, Double)?
        for p in papers {
            let pk = key(p.title)
            guard !pk.isEmpty else { continue }
            let sim = pk == k ? 1 : ((pk.hasPrefix(k) || k.hasPrefix(pk)) && min(pk.count, k.count) >= 16 ? 0.95 : Fetcher.similarity(pk, k))
            if sim >= 0.88, sim > (best?.1 ?? 0) { best = (p.id, sim) }
        }
        return best?.0
    }

    /// 解析模型整理的关系（容忍多余文字）
    public static func parse(_ text: String) -> PaperLinks? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return nil }
        func s(_ o: [String: Any], _ k: String) -> String { ((o[k] as? String) ?? (o[k] as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        var l = PaperLinks()
        l.concepts = (d["concepts"] as? [[String: Any]] ?? []).compactMap { o in
            let n = s(o, "name"); return n.isEmpty ? nil : PaperLinks.Concept(name: n, kind: s(o, "kind"), note: s(o, "note"))
        }
        l.related = (d["related"] as? [[String: Any]] ?? []).compactMap { o in
            let t = s(o, "title"); return t.count < 4 ? nil : PaperLinks.Related(title: t, authors: s(o, "authors"), year: s(o, "year"), relation: s(o, "relation"), why: s(o, "why"))
        }
        return l.concepts.isEmpty && l.related.isEmpty ? nil : l
    }

    /// 把各篇论文的关系合成一张图。focus 给定时只画这篇论文周围的；否则画整个资料库：
    /// 理论/方法只保留连着两篇以上的（focus 模式全部保留），不在资料库里的被引论文只保留被两篇以上引用的
    public static func graph(papers: [(id: String, title: String)], links: [String: PaperLinks], focus: String? = nil) -> RelationGraph {
        var g = RelationGraph()
        var concept: [String: (name: String, kind: String, papers: Set<String>)] = [:]
        var refs: [String: (item: PaperLinks.Related, papers: Set<String>)] = [:]
        var cite: [GraphEdge] = []
        for (pid, l) in links {
            for c in l.concepts {
                let k = "c:" + key(c.name)
                concept[k, default: (c.name, c.kind, [])].papers.insert(pid)
            }
            for r in l.related {
                if let to = match(r.title, in: papers), to != pid { cite.append(GraphEdge(from: pid, to: to, label: r.relation)) }
                else { refs["r:" + key(r.title), default: (r, [])].papers.insert(pid) }
            }
        }
        var keep = Set<String>()
        if let f = focus {
            keep.insert(f)
            cite.filter { $0.from == f || $0.to == f }.forEach { keep.insert($0.from); keep.insert($0.to) }
            for (k, c) in concept where c.papers.contains(f) { keep.insert(k); c.papers.forEach { keep.insert($0) } }
            for (k, r) in refs where r.papers.contains(f) { keep.insert(k) }
        } else {
            links.keys.forEach { keep.insert($0) }
            for (k, c) in concept where c.papers.count >= 2 { keep.insert(k) }
            for (k, r) in refs where r.papers.count >= 2 { keep.insert(k) }
        }
        let titles = Dictionary(papers.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        for id in keep.sorted() {
            if let c = concept[id] { g.nodes.append(GraphNode(id: id, label: c.name, kind: "concept", sub: c.kind, weight: c.papers.count)) }
            else if let r = refs[id] { g.nodes.append(GraphNode(id: id, label: r.item.title, kind: "ref", sub: [r.item.authors, r.item.year].filter { !$0.isEmpty }.joined(separator: " "), weight: r.papers.count)) }
            else if let t = titles[id] { g.nodes.append(GraphNode(id: id, label: t, kind: "paper", sub: "", weight: 1)) }
        }
        let ids = Set(g.nodes.map(\.id))
        var seen = Set<GraphEdge>()
        func add(_ e: GraphEdge) { if ids.contains(e.from), ids.contains(e.to), seen.insert(e).inserted { g.edges.append(e) } }
        cite.forEach(add)
        for (k, c) in concept where ids.contains(k) { c.papers.sorted().forEach { add(GraphEdge(from: $0, to: k, label: "")) } }
        for (k, r) in refs where ids.contains(k) { r.papers.sorted().forEach { p in add(GraphEdge(from: p, to: k, label: links[p]?.related.first { key($0.title) == String(k.dropFirst(2)) }?.relation ?? "")) } }
        return g
    }

    /// 推荐接着读：被资料库里的论文引用、但资料库里没有的，按被几篇引用排序
    public static func readNext(papers: [(id: String, title: String)], links: [String: PaperLinks]) -> [ReadNext] {
        var refs: [String: ReadNext] = [:]
        for (pid, l) in links {
            for r in l.related where match(r.title, in: papers) == nil {
                let k = key(r.title)
                if refs[k] == nil { refs[k] = ReadNext(key: k, item: r, citedBy: []) }
                // 各篇给的信息不一样全：缺的作者、年份从别的论文那里补上
                if refs[k]?.item.authors.isEmpty == true { refs[k]?.item.authors = r.authors }
                if refs[k]?.item.year.isEmpty == true { refs[k]?.item.year = r.year }
                if refs[k]?.item.why.isEmpty == true { refs[k]?.item.why = r.why }
                if refs[k]?.citedBy.contains(pid) == false { refs[k]?.citedBy.append(pid) }
            }
        }
        return refs.values.sorted { ($0.citedBy.count, $1.item.title) > ($1.citedBy.count, $0.item.title) }
    }

    /// 力导向布局：连着的节点互相拉近，所有节点互相推开。结果在 [-1, 1] 的方框里，同样的输入得到同样的结果
    public static func layout(_ g: RelationGraph, iterations: Int = 300) -> [String: CGPoint] {
        let n = g.nodes.count
        guard n > 0 else { return [:] }
        if n == 1 { return [g.nodes[0].id: .zero] }
        let index = Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, $0) })
        var pos = (0..<n).map { i -> CGPoint in
            // 起点放在一圈螺旋上（不用随机数，保证每次一样）
            let a = Double(i) * 2.399963, r = 0.9 * (Double(i + 1) / Double(n)).squareRoot()
            return CGPoint(x: r * cos(a), y: r * sin(a))
        }
        let k = 1.6 / Double(n).squareRoot()
        let es = g.edges.compactMap { e -> (Int, Int)? in guard let a = index[e.from], let b = index[e.to], a != b else { return nil }; return (a, b) }
        var temp = 0.25
        for _ in 0..<iterations {
            var disp = [CGPoint](repeating: .zero, count: n)
            for i in 0..<n {
                for j in (i + 1)..<max(i + 1, n) {
                    var dx = pos[i].x - pos[j].x, dy = pos[i].y - pos[j].y
                    var d = (dx * dx + dy * dy).squareRoot()
                    if d < 1e-4 { dx = 0.01 * Double(i - j); dy = 0.01; d = (dx * dx + dy * dy).squareRoot() }
                    let f = k * k / d
                    disp[i].x += dx / d * f; disp[i].y += dy / d * f
                    disp[j].x -= dx / d * f; disp[j].y -= dy / d * f
                }
            }
            for (a, b) in es {
                let dx = pos[a].x - pos[b].x, dy = pos[a].y - pos[b].y
                let d = max((dx * dx + dy * dy).squareRoot(), 1e-4), f = d * d / k
                disp[a].x -= dx / d * f; disp[a].y -= dy / d * f
                disp[b].x += dx / d * f; disp[b].y += dy / d * f
            }
            for i in 0..<n {
                // 轻轻拉向中心，孤立的节点不会飘走
                disp[i].x -= pos[i].x * k * 0.6; disp[i].y -= pos[i].y * k * 0.6
                let d = max((disp[i].x * disp[i].x + disp[i].y * disp[i].y).squareRoot(), 1e-6)
                pos[i].x += disp[i].x / d * min(d, temp); pos[i].y += disp[i].y / d * min(d, temp)
            }
            temp = max(temp * 0.985, 0.003)
        }
        // 缩放到 [-1, 1]
        let xs = pos.map(\.x), ys = pos.map(\.y)
        let cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
        let half = max((xs.max()! - xs.min()!) / 2, (ys.max()! - ys.min()!) / 2, 1e-6)
        return Dictionary(uniqueKeysWithValues: g.nodes.enumerated().map { ($1.id, CGPoint(x: (pos[$0].x - cx) / half, y: (pos[$0].y - cy) / half)) })
    }
}

// MARK: - 大纲（思维导图）

public final class OutlineNode: Identifiable {
    public let id = UUID()
    public var text: String
    public var children: [OutlineNode] = []
    public init(_ text: String) { self.text = text }
}

public enum Outline {
    /// 把 Markdown 列表（"- " 加缩进）读成一棵树。有多个顶层节点时用 title 作根
    public static func parse(_ text: String, title: String = "") -> OutlineNode? {
        var stack: [(indent: Int, node: OutlineNode)] = []
        var tops: [OutlineNode] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "  ")
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("```") else { continue }
            let indent = line.prefix { $0 == " " }.count
            var body = t
            for p in ["- ", "* ", "+ "] where body.hasPrefix(p) { body.removeFirst(2); break }
            while body.hasPrefix("#") { body.removeFirst() }
            body = body.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            let node = OutlineNode(body)
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            if let parent = stack.last { parent.node.children.append(node) } else { tops.append(node) }
            stack.append((indent, node))
        }
        guard !tops.isEmpty else { return nil }
        if tops.count == 1 { return tops[0] }
        let root = OutlineNode(title.isEmpty ? "大纲" : title)
        root.children = tops
        return root
    }

    public static func markdown(_ n: OutlineNode, depth: Int = 0) -> String {
        String(repeating: "  ", count: depth) + "- " + n.text + n.children.map { "\n" + markdown($0, depth: depth + 1) }.joined()
    }

    public struct Box: Sendable { public var id: UUID; public var text: String; public var depth: Int; public var rect: CGRect; public var parent: UUID? }

    /// 思维导图的排版：根在左边，子节点向右一层层展开，每棵子树占一段竖直空间
    public static func layout(_ root: OutlineNode, charWidth: CGFloat = 13, rowHeight: CGFloat = 30, gapX: CGFloat = 46, gapY: CGFloat = 10) -> [Box] {
        var out: [Box] = []
        func width(_ t: String) -> CGFloat { min(max(CGFloat(t.unicodeScalars.reduce(0.0) { $0 + ($1.value > 0x2E80 ? 1 : 0.55) }) * charWidth + 22, 50), 300) }
        func span(_ n: OutlineNode) -> CGFloat { n.children.isEmpty ? rowHeight : n.children.map(span).reduce(0, +) + gapY * CGFloat(n.children.count - 1) }
        func place(_ n: OutlineNode, x: CGFloat, top: CGFloat, depth: Int, parent: UUID?) {
            let h = span(n), w = width(n.text)
            out.append(Box(id: n.id, text: n.text, depth: depth, rect: CGRect(x: x, y: top + h / 2 - rowHeight / 2, width: w, height: rowHeight), parent: parent))
            var y = top
            for c in n.children { place(c, x: x + w + gapX, top: y, depth: depth + 1, parent: n.id); y += span(c) + gapY }
        }
        place(root, x: 0, top: 0, depth: 0, parent: nil)
        return out
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    /// 导出成 draw.io（diagrams.net）能直接打开、继续编辑的文件
    public static func drawio(_ root: OutlineNode) -> String {
        let boxes = layout(root)
        let ids = Dictionary(uniqueKeysWithValues: boxes.enumerated().map { ($1.id, "n\($0)") })
        let fills = ["#dae8fc", "#d5e8d4", "#fff2cc", "#f8cecc", "#e1d5e7"]
        var cells = "<mxCell id=\"0\"/><mxCell id=\"1\" parent=\"0\"/>"
        for b in boxes {
            let style = "rounded=1;whiteSpace=wrap;html=1;fillColor=\(fills[min(b.depth, fills.count - 1)]);strokeColor=#666666;" + (b.depth == 0 ? "fontStyle=1;fontSize=14;" : "")
            cells += "<mxCell id=\"\(ids[b.id]!)\" value=\"\(esc(b.text))\" style=\"\(style)\" vertex=\"1\" parent=\"1\"><mxGeometry x=\"\(Int(b.rect.minX))\" y=\"\(Int(b.rect.minY))\" width=\"\(Int(b.rect.width))\" height=\"\(Int(b.rect.height))\" as=\"geometry\"/></mxCell>"
            if let p = b.parent, let pid = ids[p] {
                cells += "<mxCell id=\"e\(ids[b.id]!)\" style=\"edgeStyle=entityRelationEdgeStyle;curved=1;endArrow=none;strokeColor=#888888;\" edge=\"1\" parent=\"1\" source=\"\(pid)\" target=\"\(ids[b.id]!)\"><mxGeometry relative=\"1\" as=\"geometry\"/></mxCell>"
            }
        }
        return "<mxfile host=\"PaperReader\"><diagram name=\"思维导图\"><mxGraphModel dx=\"1200\" dy=\"800\" grid=\"0\" page=\"0\"><root>\(cells)</root></mxGraphModel></diagram></mxfile>"
    }
}

// MARK: - 词云

public enum WordCloud {
    static let stop: Set<String> = ["the", "and", "for", "that", "this", "with", "are", "was", "were", "from", "which", "have", "has", "not", "but", "can", "our", "their", "its", "into", "than", "also", "such", "these", "those", "using", "used", "use", "based", "more", "most", "between", "both", "each", "other", "they", "them", "been", "being", "will", "would", "may", "one", "two", "all", "any", "over", "under", "while", "where", "when", "then", "there", "here", "about", "only", "some", "very", "paper", "figure", "table", "et", "al",
                                   "这个", "一个", "我们", "他们", "可以", "以及", "通过", "进行", "没有", "不是", "就是", "因为", "所以", "但是", "如果", "这些", "那些", "这样", "对于", "其中", "由于", "同时", "并且", "或者", "还是", "只有", "需要", "作者", "论文", "本文", "文中", "一种", "这种", "什么", "怎么", "已经", "而且", "然后", "之后", "之前", "以前", "现在", "方法", "研究", "结果", "问题", "说明", "原文", "判断"]

    /// 不会出现在词的开头或结尾的虚字
    static let edge = Set("的了是在和与及对把被让为而则也都就还又或并其这那一不没有个们中上下来去到从以用于等很更最只能会要可所之着过给向但如若即使将已")

    /// 按出现次数取前若干个词。英文按单词；中文没有空格，用"反复出现的 2–4 字片段"当作词：
    /// 开头或结尾是虚字的不要，被更长的片段包住、次数又差不多的不要（留长的）。不依赖系统分词，中英文混排也稳定
    public static func terms(_ text: String, limit: Int = 60) -> [(word: String, count: Int)] {
        var en: [String: Int] = [:], zh: [String: Int] = [:]
        var word = "", run: [Character] = []
        func flushWord() {
            let w = word.lowercased()
            if w.count >= 3, !stop.contains(w) { en[w, default: 0] += 1 }
            word = ""
        }
        func flushRun() {
            if run.count >= 2 {
                for n in 2...4 where run.count >= n {
                    for i in 0...(run.count - n) {
                        let g = run[i..<(i + n)]
                        if edge.contains(g.first!) || edge.contains(g.last!) { continue }
                        zh[String(g), default: 0] += 1
                    }
                }
            }
            run = []
        }
        for ch in text {
            let v = ch.unicodeScalars.first!.value
            if v >= 0x4E00 && v <= 0x9FFF { flushWord(); run.append(ch) }
            else if ch.isLetter && ch.isASCII { flushRun(); word.append(ch) }
            else { flushWord(); flushRun() }
        }
        flushWord(); flushRun()
        var kept: [String: Int] = [:]
        for (g, c) in zh.filter({ $0.value >= 2 && !stop.contains($0.key) }).sorted(by: { ($0.key.count, $0.value) > ($1.key.count, $1.value) }) {
            if kept.contains(where: { $0.key.contains(g) && Double($0.value) >= Double(c) * 0.7 }) { continue }
            kept[g] = c
        }
        return (kept.map { ($0.key, $0.value) } + en.filter { $0.value >= 2 }.map { ($0.key, $0.value) })
            .sorted { ($0.1, $1.0) > ($1.1, $0.0) }.prefix(limit).map { (word: $0.0, count: $0.1) }
    }
}

// MARK: - 让模型整理关系、生成思维导图

extension Engine {
    /// 给模型看的内容：开头部分加结尾部分（参考文献在最后），太长时去掉中间
    func linkSource(_ pid: String) -> String {
        let pages = self.pages(for: pid)?.raw ?? []
        let all = pages.enumerated().map { "[[P \($0 + 1)]]\n\($1)" }.joined(separator: "\n\n")
        let budget = min(config.maxChars, 70_000)
        return all.count <= budget ? all : String(all.prefix(budget / 2)) + "\n\n…（中间部分省略）…\n\n" + String(all.suffix(budget / 2))
    }

    /// 整理这篇论文和其他工作、理论的关系
    @discardableResult
    public func extractLinks(_ pid: String) -> LiveRun {
        start(kind: "links", pid: pid, title: "整理关联", key: "\(pid):links") { [unowned self] run in
            try await self.ensureText(pid, run)
            let brief = self.store.moduleResult(pid, "brief")?.text ?? ""
            let user = "论文题目：\(self.store.meta(pid)?.title ?? "")\n\n" + (brief.isEmpty ? "" : "<速读>\n\(brief.prefix(3000))\n</速读>\n\n") + "<论文原文>\n\(self.linkSource(pid))\n</论文原文>"
            let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.prompts.text("_links.md")), LLMMessage(role: "user", text: user)])
            guard var l = Relations.parse(c.result.text) else { throw FetchError.failed("模型没有给出可用的结果，可以再试一次") }
            l.updated = Date().timeIntervalSince1970
            l.explains = self.store.links(pid)?.explains   // 重新整理时，解释过的内容留着
            self.store.saveLinks(pid, l)
            self.linksVersion += 1
            self.onPaperChanged?(pid)
        }
    }

    /// 给还没有整理过关系的论文逐篇整理（只处理已经有全文的）
    @discardableResult
    public func extractAllLinks() -> LiveRun {
        start(kind: "linksAll", pid: nil, title: "整理全部论文的关联", key: "linksAll") { [unowned self] run in
            let todo = self.store.library().order.filter { self.store.hasText($0) && self.store.links($0) == nil }
            run.total = todo.count
            for (i, pid) in todo.enumerated() {
                try Task.checkCancellation()
                await self.extractLinks(pid).wait()
                run.done = i + 1
            }
        }
    }

    /// 资料库里所有论文的关系
    public func allLinks() -> (papers: [(id: String, title: String)], links: [String: PaperLinks]) {
        let lib = store.library()
        let papers = lib.order.compactMap { id in lib.papers[id].map { (id, $0.title) } }
        var links: [String: PaperLinks] = [:]
        for (id, _) in papers { if let l = store.links(id) { links[id] = l } }
        return (papers, links)
    }

    /// 根据带读分析、笔记和批注生成思维导图（Markdown 大纲），存成 mindmap.md
    @discardableResult
    public func makeMindmap(_ pid: String) -> LiveRun {
        start(kind: "mindmap", pid: pid, title: "生成思维导图", key: "\(pid):mindmap") { [unowned self] run in
            var parts: [String] = []
            for m in self.modules() { if let r = self.store.moduleResult(pid, m.id) { parts.append("<\(m.title)>\n\(r.text.prefix(6000))\n</\(m.title)>") } }
            if parts.isEmpty {
                try await self.ensureText(pid, run)
                parts.append("<论文开头>\n\((self.pages(for: pid)?.raw.prefix(3).joined(separator: "\n") ?? "").prefix(8000))\n</论文开头>")
            }
            let notes = self.store.readString(pid, "notes.md")
            if !notes.isEmpty { parts.append("<研究者的笔记>\n\(notes.prefix(4000))\n</研究者的笔记>") }
            let ann = self.store.annotations(pid).filter { !$0.note.isEmpty || !$0.text.isEmpty }.prefix(40).map { "- \($0.text.prefix(120))" + ($0.note.isEmpty ? "" : "（批注：\($0.note.prefix(120))）") }
            if !ann.isEmpty { parts.append("<研究者的批注>\n\(ann.joined(separator: "\n"))\n</研究者的批注>") }
            let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_mindmap.md")),
                                                                        LLMMessage(role: "user", text: "论文题目：\(self.store.meta(pid)?.title ?? "")\n\n" + parts.joined(separator: "\n\n"))])
            let text = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let root = Outline.parse(text, title: self.store.meta(pid)?.title ?? ""), !root.children.isEmpty else { throw FetchError.failed("模型没有给出可用的大纲，可以再试一次") }
            self.store.saveMindmap(pid, Outline.markdown(root))
            self.onPaperChanged?(pid)
        }
    }
}

extension Engine {
    /// 把推荐的相关论文加进资料库（只有题目、作者、年份；之后自动找全文）。已经有同名的就返回那一篇
    public func addRelated(_ r: PaperLinks.Related) -> String {
        let lib = store.library()
        if let hit = Relations.match(r.title, in: lib.order.compactMap { id in lib.papers[id].map { (id, $0.title) } }) { return hit }
        var m = PaperMeta(id: CSVImport.paperID(title: r.title, url: ""), title: r.title)
        m.note = r.why
        if !r.authors.isEmpty { m.extra["作者"] = r.authors }
        if !r.year.isEmpty { m.extra["年份"] = r.year }
        store.upsert([m])
        linksVersion += 1
        return m.id
    }
}

// MARK: - 解释概念、说明在本文中的应用、介绍相关论文（结果自动记进笔记）

extension Engine {
    public nonisolated static func explainKey(_ kind: String, _ name: String) -> String { kind + ":" + Relations.key(name) }

    /// kind：concept（解释这个概念）/ usage（它在这篇论文里怎么用）/ paper（介绍这篇相关论文）。
    /// 结果存进这篇论文的 links.json，并自动追加到笔记
    @discardableResult
    public func explain(_ pid: String, kind: String, name: String, related: PaperLinks.Related? = nil) -> LiveRun {
        let key = Engine.explainKey(kind, name)
        return start(kind: "explain", pid: pid, module: key, title: kind == "paper" ? "介绍论文" : "解释概念", key: "\(pid):explain:\(key)") { [unowned self] run in
            let title = self.store.meta(pid)?.title ?? ""
            var task = "", length = "150–250 字", ctx = "", role = "chat", heading = ""
            switch kind {
            case "usage":
                task = "任务：说明「\(name)」在这篇论文里是怎么用的：用在哪一步、起什么作用、和通常的用法有什么不同。"
                heading = "「\(name)」在这篇论文里的应用"
                // 只带提到它的那几页
                let pages = self.pages(for: pid)?.raw ?? []
                let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 2 }
                let hit = pages.enumerated().filter { p in let l = p.element.lowercased(); return l.contains(name.lowercased()) || (!words.isEmpty && words.allSatisfy(l.contains)) }.prefix(4)
                let use = hit.isEmpty ? Array(pages.enumerated().prefix(2)) : Array(hit)
                ctx = "<论文原文（相关的几页）>\n" + use.map { "[[P \($0.offset + 1)]]\n\($0.element.prefix(6000))" }.joined(separator: "\n\n") + "\n</论文原文>"
            case "paper":
                task = "任务：用一段话介绍论文《\(name)》：它要解决什么问题、怎么做、主要结论；最后一句说明它和当前这篇论文《\(title)》的关系。只根据下面给出的摘要和引用说明写；没有摘要时，开头注明「只根据引用处的描述」。"
                length = "不超过 180 字"
                role = "util"
                heading = "相关论文：\(name)"
                var abstract = ""
                if let hits = try? await Finder.run(FindQuery(source: "openalex", q: String(name.prefix(180))), apiKey: self.secrets.key(for: "openalex"), session: self.fetcher.session),
                   let best = hits.first(where: { Relations.match(name, in: [("x", $0.title)]) != nil }) { abstract = best.abstract }
                ctx = (abstract.isEmpty ? "（没有查到摘要）" : "<摘要>\n\(abstract.prefix(3000))\n</摘要>")
                    + "\n\n当前论文引用它的说明：\(related.map { "\($0.relation)。\($0.why)" } ?? "（无）")"
            default:
                task = "任务：解释「\(name)」：它是什么、要解决什么问题、核心想法是什么；读懂当前这篇论文《\(title)》需要知道它的哪一点。"
                heading = "概念：\(name)"
                let note = self.store.links(pid)?.concepts.first { Relations.key($0.name) == Relations.key(name) }?.note ?? ""
                ctx = "它在当前这篇论文里的作用：\(note.isEmpty ? "（未说明）" : note)\n\n<当前论文的速读>\n\(self.store.moduleResult(pid, "brief")?.text.prefix(2500) ?? "")\n</当前论文的速读>"
            }
            let system = (kind == "paper" ? "" : self.system(pid) + "\n\n") + self.prompts.text("_explain.md").replacingOccurrences(of: "{{task}}", with: task).replacingOccurrences(of: "{{length}}", with: length)
            let material = kind == "paper" ? ctx : self.readingContext(pid) + "\n\n" + ctx
            let c = try await self.call(run, role: role, messages: [LLMMessage(role: "system", text: system), LLMMessage(role: "user", text: material)])
            let text = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty else { throw LLMError.empty }
            var l = self.store.links(pid) ?? PaperLinks()
            l.explains = (l.explains ?? [:]).merging([key: text]) { _, new in new }
            self.store.saveLinks(pid, l)
            // 自动记进笔记
            var notes = self.store.readString(pid, "notes.md")
            if !notes.isEmpty, !notes.hasSuffix("\n") { notes += "\n" }
            notes += "\n### \(heading)\n\(text)\n"
            self.store.writeString(pid, "notes.md", notes)
            self.remember("explain", name, paper: pid)
            self.linksVersion += 1
            self.onPaperChanged?(pid)
        }
    }

    /// 让 AI 把笔记整理成结构清晰的一份。整理前的版本留在 notes.bak.md，可以撤销
    @discardableResult
    public func tidyNotes(_ pid: String) -> LiveRun {
        start(kind: "tidy", pid: pid, title: "整理笔记", key: "\(pid):tidy") { [unowned self] run in
            let raw = self.store.readString(pid, "notes.md")
            let notes = ChatMsg.notesForOrganizing(raw, history: self.store.chat(pid)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard notes.count >= 30 else { throw FetchError.failed("笔记还太少，不需要整理") }
            let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_tidy.md")),
                                                                        LLMMessage(role: "user", text: "论文题目：\(self.store.meta(pid)?.title ?? "")\n\n<笔记>\n\(notes.prefix(40000))\n</笔记>")])
            try Task.checkCancellation()
            guard self.store.readString(pid, "notes.md") == raw else {
                throw FetchError.failed("整理期间笔记已修改，请重新整理")
            }
            let out = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // 整理后明显变短，说明丢了内容：不采用
            guard out.count >= notes.count / 2 else { throw FetchError.failed("整理的结果比原来的笔记短了很多，可能丢了内容，没有采用。可以再试一次") }
            self.store.writeString(pid, "notes.bak.md", raw)
            self.store.writeString(pid, "notes.md", out + "\n")
            self.onPaperChanged?(pid)
        }
    }

    /// 撤销上一次 AI 整理
    public func undoTidy(_ pid: String) {
        let bak = store.readString(pid, "notes.bak.md")
        guard !bak.isEmpty else { return }
        store.writeString(pid, "notes.md", bak)
        try? FileManager.default.removeItem(at: store.paperDir(pid).appendingPathComponent("notes.bak.md"))
        onPaperChanged?(pid)
    }
}

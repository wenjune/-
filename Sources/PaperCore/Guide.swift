import Foundation

/// 带读指引：AI 根据研究者的方向、画像和使用痕迹（提问、改写要求、细看的要点、批注和笔记）总结出的"带这位研究者读论文时该讲什么、怎么讲"。
/// 每次带读和问答都带上它，用得越多越贴合。研究者可以直接改，也可以关掉自动更新。
public struct UsageEvent: Codable, Sendable {
    /// rewrite（要求改写时说的话）/ dig（点开细看的要点）/ explain（要求解释的概念）
    public var kind: String
    public var text: String
    public var time: Double
}

extension Store {
    var usageURL: URL { root.appendingPathComponent("usage.json") }

    public func usage() -> [UsageEvent] { readJSON([UsageEvent].self, from: usageURL) ?? [] }

    /// 记一条使用痕迹（最多留最近 120 条）
    public func logUsage(_ kind: String, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var all = usage()
        all.append(UsageEvent(kind: kind, text: String(t.prefix(200)), time: Date().timeIntervalSince1970))
        writeJSON(Array(all.suffix(120)), to: usageURL)
    }
}

extension Engine {
    /// 把研究者的设定和最近的使用痕迹整理成给模型看的材料
    public func guideMaterial() -> String {
        let lib = store.library()
        var parts: [String] = []
        let focus = config.focus.trimmingCharacters(in: .whitespacesAndNewlines)
        if !focus.isEmpty { parts.append("研究方向：\(focus)") }
        for p in config.profiles where !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append("研究画像「\(p.name)」：\n\(p.text.prefix(1200))") }
        let folders = store.collections().map { store.collectionPath($0.id) }
        if !folders.isEmpty { parts.append("资料库的文件夹：" + folders.joined(separator: "、")) }
        let recent = lib.order.compactMap { lib.papers[$0] }.sorted { ($0.lastOpened ?? 0) > ($1.lastOpened ?? 0) }.prefix(15)
        if !recent.isEmpty {
            parts.append("最近读的论文：\n" + recent.map { "- \($0.title.prefix(80))" + (($0.importance ?? 0) >= 4 ? "（标为重要）" : "") }.joined(separator: "\n"))
        }
        var asks: [String] = [], notes: [String] = []
        for m in recent {
            asks += store.chat(m.id).filter { $0.role == "user" }.suffix(4).map { "- \($0.content.prefix(120))" }
            notes += store.annotations(m.id).filter { !$0.note.isEmpty }.suffix(3).map { "- 批注：\($0.note.prefix(100))" }
            let n = store.readString(m.id, "notes.md").trimmingCharacters(in: .whitespacesAndNewlines)
            if !n.isEmpty, notes.count < 24 { notes.append("- 笔记（\(m.title.prefix(30))）：\(n.prefix(200).replacingOccurrences(of: "\n", with: " "))") }
        }
        if !asks.isEmpty { parts.append("最近的提问：\n" + asks.suffix(40).joined(separator: "\n")) }
        let u = store.usage()
        func list(_ kind: String, _ title: String) {
            let items = u.filter { $0.kind == kind }.suffix(20).map { "- \($0.text)" }
            if !items.isEmpty { parts.append("\(title)：\n" + items.joined(separator: "\n")) }
        }
        list("rewrite", "要求改写带读内容时说的话")
        list("dig", "点开细看的要点")
        list("explain", "要求解释的概念")
        if !notes.isEmpty { parts.append("批注和笔记：\n" + notes.prefix(24).joined(separator: "\n")) }
        let r = prompts.rules()
        if !r.yes.isEmpty || !r.no.isEmpty { parts.append("研究者定的〈边界〉（不要重复）：\n" + (r.yes.map { "- 要：" + $0 } + r.no.map { "- 不要：" + $0 }).joined(separator: "\n")) }
        let cur = config.readingGuide.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cur.isEmpty { parts.append("现在的带读指引：\n\(cur)") }
        return parts.joined(separator: "\n\n")
    }

    /// 有没有足够的材料来写指引
    public var canWriteGuide: Bool {
        !config.focus.trimmingCharacters(in: .whitespaces).isEmpty || config.profiles.contains { !$0.text.isEmpty } || !store.usage().isEmpty
            || store.library().order.contains { !store.chat($0).isEmpty }
    }

    /// 让 AI 写（或更新）带读指引。结果交给调用方存进配置
    @discardableResult
    public func updateGuide(onDone: @escaping @MainActor (String) -> Void) -> LiveRun {
        start(kind: "guide", pid: nil, title: "更新带读指引", key: "guide") { [unowned self] run in
            guard self.canWriteGuide else { throw FetchError.failed("还没有可以参考的内容：先在「个性化」里写研究方向或研究画像，或者先读几篇论文、问几个问题") }
            let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_guide.md")), LLMMessage(role: "user", text: self.guideMaterial())])
            let t = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 20 else { throw LLMError.empty }
            onDone(t)
        }
    }
}

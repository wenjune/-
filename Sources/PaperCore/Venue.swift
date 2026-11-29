import Foundation

/// 论文的来源：发表在哪个期刊、会议或刊物，以及常用的等级和收录情况（CCF、CSRankings、JCR、中科院分区、CSSCI、北大核心、EI 等）。
/// 由读论文的模型根据题录和首页文字识别；等级随年份变化，模型拿不准的会标"待核实"。
public struct VenueInfo: Codable, Hashable, Sendable {
    /// 简称，例如 CVPR、TPAMI、新闻与传播研究
    public var short: String = ""
    /// 全称
    public var name: String = ""
    /// 会议 / 期刊 / 预印本 / 学位论文 / 书籍章节 / 其他
    public var kind: String = ""
    public var year: String = ""
    /// 等级和收录，例如 ["CCF-A", "CSRankings", "JCR Q1", "中科院1区", "SCI"] 或 ["CSSCI", "北大核心", "AMI 权威"]
    public var badges: [String] = []
    /// 补充说明（例如"等级以 2023 版目录为准，待核实"）
    public var note: String = ""
    public init() {}
}

extension Engine {
    /// 识别还没有来源信息的论文，每次最多 8 篇一起问
    @discardableResult
    public func identifyVenues(_ ids: [String]? = nil, force: Bool = false) -> LiveRun {
        start(kind: "venue", pid: nil, title: "识别论文来源", key: "venue") { [unowned self] run in
            let lib = self.store.library()
            let todo = (ids ?? lib.order).filter { force || lib.papers[$0]?.venueInfo == nil }
            guard !todo.isEmpty else { return }
            run.total = (todo.count + 7) / 8
            for (n, batch) in stride(from: 0, to: todo.count, by: 8).map({ Array(todo[$0..<min($0 + 8, todo.count)]) }).enumerated() {
                try Task.checkCancellation()
                let items = batch.compactMap { pid -> String? in
                    guard let m = self.store.meta(pid) else { return nil }
                    let head = self.pages(for: pid)?.raw.first.map { String($0.prefix(700)) } ?? ""
                    return "<论文 id=\"\(pid)\">\n题目：\(m.title)\n题录里的来源：\(m.venue.isEmpty ? "（无）" : m.venue)\n年份：\(m.extra["year"] ?? "")\n链接：\(m.url.isEmpty ? (m.pdfSource ?? "") : m.url)\n首页开头：\(head)\n</论文>"
                }
                let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_venue.md")),
                                                                            LLMMessage(role: "user", text: items.joined(separator: "\n\n"))])
                for (pid, v) in Engine.parseVenues(c.result.text) where batch.contains(pid) {
                    self.store.updateMeta(pid) { $0.venueInfo = v }
                    self.onPaperChanged?(pid)
                }
                run.done = n + 1
            }
        }
    }

    public nonisolated static func parseVenues(_ text: String) -> [(String, VenueInfo)] {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any],
              let arr = d["papers"] as? [[String: Any]] else { return [] }
        return arr.compactMap { o in
            guard let id = o["id"] as? String else { return nil }
            var v = VenueInfo()
            v.short = (o["short"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            v.name = o["name"] as? String ?? ""
            v.kind = o["kind"] as? String ?? ""
            v.year = (o["year"] as? String) ?? (o["year"] as? Int).map(String.init) ?? ""
            v.badges = (o["badges"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            v.note = o["note"] as? String ?? ""
            return (id, v)
        }
    }
}

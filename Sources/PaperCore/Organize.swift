import Foundation
import PDFKit

/// AI 整理：模型按内容给论文建议文件夹（已有的或新建的），也可以建议给已有文件夹改名。
/// 建议只是记在论文信息里，等研究者接受；接受时才真正移动或新建文件夹。移动只改分类，论文的笔记、分析、批注都不受影响。
public struct FolderSuggestion: Codable, Hashable, Sendable {
    public var folder: String
    public var isNew: Bool
    public var reason: String
    public init(folder: String, isNew: Bool, reason: String) { self.folder = folder; self.isNew = isNew; self.reason = reason }
}

public struct FolderRename: Codable, Hashable, Identifiable, Sendable {
    /// 文件夹的 id
    public var id: String
    public var from: String
    public var to: String
    public var reason: String
}

extension Store {
    public func renames() -> [FolderRename] { library().renames ?? [] }

    public func setRenames(_ r: [FolderRename]) {
        lock.lock(); defer { lock.unlock() }
        var lib = library()
        lib.renames = r.isEmpty ? nil : r
        saveLibrary(lib)
    }

    /// 接受建议：移到建议的文件夹（没有就新建），原来的文件夹里不再有它
    public func acceptSuggestion(_ pid: String) {
        guard let s = meta(pid)?.suggest else { return }
        let c = collections().first { $0.name == s.folder } ?? addCollection(s.folder)
        updateMeta(pid) { $0.collections = [c.id]; $0.suggest = nil; $0.ignoredSuggest = nil }
    }

    /// 忽略建议：同一个文件夹不再建议
    public func ignoreSuggestion(_ pid: String) {
        updateMeta(pid) { $0.ignoredSuggest = $0.suggest?.folder; $0.suggest = nil }
    }

    /// 接受改名：文件夹改名，还没处理的建议里的旧名字一起换成新名字
    public func acceptRename(_ id: String) {
        guard let r = renames().first(where: { $0.id == id }) else { return }
        renameCollection(id, r.to)
        for pid in library().order where meta(pid)?.suggest?.folder == r.from { updateMeta(pid) { $0.suggest?.folder = r.to } }
        setRenames(renames().filter { $0.id != id })
    }
}

extension Engine {
    public nonisolated static func parseOrganize(_ text: String) -> (papers: [(id: String, folder: String, isNew: Bool, reason: String)], renames: [(from: String, to: String, reason: String)]) {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any] else { return ([], []) }
        let ps = (d["papers"] as? [[String: Any]] ?? []).compactMap { o -> (String, String, Bool, String)? in
            guard let id = o["id"] as? String else { return nil }
            return (id, (o["folder"] as? String ?? "").trimmingCharacters(in: .whitespaces), o["new"] as? Bool ?? false, o["reason"] as? String ?? "")
        }
        let rs = (d["renames"] as? [[String: Any]] ?? []).compactMap { o -> (String, String, String)? in
            guard let f = o["folder"] as? String, let t = o["to"] as? String, !t.trimmingCharacters(in: .whitespaces).isEmpty, f != t else { return nil }
            return (f, t.trimmingCharacters(in: .whitespaces), o["reason"] as? String ?? "")
        }
        return (ps, rs)
    }

    /// 给论文建议文件夹。ids 为空时整理整个资料库；onlyNew 只看还没分类、也没有建议过的（导入后自动跑）
    @discardableResult
    public func organize(_ ids: [String]? = nil, onlyNew: Bool = false) -> LiveRun {
        start(kind: "organize", pid: nil, title: "AI 整理", key: "organize") { [unowned self] run in
            let lib = self.store.library()
            var targets = (ids ?? lib.order).compactMap { lib.papers[$0] }
            if onlyNew { targets = targets.filter { ($0.collections ?? []).isEmpty && $0.suggest == nil && $0.ignoredSuggest == nil && !self.organized.contains($0.id) } }
            guard !targets.isEmpty else { return }
            targets.forEach { self.organized.insert($0.id) }
            let cols = self.store.collections()
            func names(_ m: PaperMeta) -> String { (m.collections ?? []).compactMap { id in cols.first { $0.id == id }?.name }.joined(separator: "、") }
            let folders = cols.map { c in
                let inside = lib.order.compactMap { lib.papers[$0] }.filter { ($0.collections ?? []).contains(c.id) }
                return "- \(c.name)（\(inside.count) 篇）：" + inside.prefix(4).map { String($0.title.prefix(50)) }.joined(separator: "；")
            }.joined(separator: "\n")
            var proposed: [String] = []
            var renames = onlyNew ? self.store.renames() : []
            run.total = (targets.count + 19) / 20
            for (n, batch) in stride(from: 0, to: targets.count, by: 20).map({ Array(targets[$0..<min($0 + 20, targets.count)]) }).enumerated() {
                try Task.checkCancellation()
                let items = batch.map { m -> String in
                    var body = self.store.readString(m.id, "summary.txt")
                    if body.isEmpty { body = m.note }
                    if body.isEmpty { body = self.pages(for: m.id)?.raw.first.map { String($0.prefix(500)) } ?? "" }
                    return "<论文 id=\"\(m.id)\">\n题目：\(m.title)\n现在的文件夹：\(names(m).isEmpty ? "（未分类）" : names(m))\n内容：\(body.prefix(400))\n</论文>"
                }.joined(separator: "\n\n")
                let user = "已有的文件夹：\n\(folders.isEmpty ? "（还没有文件夹）" : folders)" + (proposed.isEmpty ? "" : "\n\n这一轮已经提出的新文件夹（合适就继续用，不要再造相近的）：\(proposed.joined(separator: "、"))")
                    + (self.config.focus.isEmpty ? "" : "\n\n研究者的方向：\(self.config.focus)") + "\n\n待整理的论文：\n\n" + items
                let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.prompts.text("_organize.md")), LLMMessage(role: "user", text: user)])
                let out = Engine.parseOrganize(c.result.text)
                for p in out.papers where batch.contains(where: { $0.id == p.id }) {
                    guard let m = self.store.meta(p.id), !p.folder.isEmpty, names(m) != p.folder, m.ignoredSuggest != p.folder else {
                        if self.store.meta(p.id)?.suggest != nil, !onlyNew { self.store.updateMeta(p.id) { $0.suggest = nil } }
                        continue
                    }
                    let exists = cols.contains { $0.name == p.folder }
                    if !exists, !proposed.contains(p.folder) { proposed.append(p.folder) }
                    self.store.updateMeta(p.id) { $0.suggest = FolderSuggestion(folder: p.folder, isNew: !exists, reason: p.reason) }
                    self.onPaperChanged?(p.id)
                }
                for r in out.renames {
                    guard let col = cols.first(where: { $0.name == r.from }), !cols.contains(where: { $0.name == r.to }), !renames.contains(where: { $0.id == col.id }) else { continue }
                    renames.append(FolderRename(id: col.id, from: r.from, to: r.to, reason: r.reason))
                }
                run.done = n + 1
            }
            self.store.setRenames(renames)
            self.onPaperChanged?(targets[0].id)
        }
    }

    public nonisolated static func parseRelation(_ text: String) -> String {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let d = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any], let r = d["relation"] as? String,
              ["original", "translation", "other"].contains(r) else { return "unsure" }
        return r
    }

    /// 把 PDF 拖到一个条目上时，判断它和这个条目的关系：original（这篇论文的原文或另一个版本）、translation（译文或双语对照）、other（别的论文）、unsure（判断不了）
    public func classifyAttachment(_ pid: String, url: URL) async -> String {
        guard config.isConfigured, let m = store.meta(pid), let d = PDFDocument(url: url) else { return "unsure" }
        let head = String((0..<min(2, d.pageCount)).compactMap { d.page(at: $0)?.string }.joined(separator: "\n").prefix(1500))
        guard head.trimmingCharacters(in: .whitespacesAndNewlines).count > 80 else { return "unsure" }
        let box = UncheckedBox(NSMutableString(string: "unsure"))
        let run = start(kind: "attach", pid: pid, title: "识别拖入的 PDF", key: "\(pid):attach:\(url.lastPathComponent)") { [unowned self] run in
            let orig = self.pages(for: pid)?.raw.first.map { String($0.prefix(800)) } ?? ""
            let sum = self.store.readString(pid, "summary.txt")
            let user = "条目的标题：\(m.title)\n条目的摘要或总结：\(sum.isEmpty ? m.note.prefix(400) : sum.prefix(400))\n"
                + (orig.isEmpty ? "这个条目还没有原文 PDF。" : "条目已有的原文首页：\n\(orig)") + "\n\n拖进来的 PDF（\(url.lastPathComponent)）的开头：\n\(head)"
            let c = try await self.call(run, role: "fast", messages: [LLMMessage(role: "system", text: self.prompts.text("_attach.md")), LLMMessage(role: "user", text: user)])
            box.v.setString(Engine.parseRelation(c.result.text))
        }
        await run.wait()
        return box.v as String
    }

    /// 把外部翻译的 PDF 作为这篇论文的译文（和 App 自己翻译的共用一个位置）
    public func setTranslatedPDF(_ pid: String, from url: URL) throws {
        let dest = store.translatedPDFURL(pid)
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: url, to: dest)
        onPaperChanged?(pid)
    }

    public func removeTranslatedPDF(_ pid: String) {
        try? FileManager.default.removeItem(at: store.translatedPDFURL(pid))
        onPaperChanged?(pid)
    }
}

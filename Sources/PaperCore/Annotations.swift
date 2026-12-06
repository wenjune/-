import Foundation

/// PDF 批注：高亮、下划线、删除线，可以写批注内容，也可以让 AI 总结。存在论文文件夹的 annotations.json 里，随云端同步。
extension Engine {
    public func addNote(_ pid: String, _ n: PDFNote) {
        var all = store.annotations(pid)
        var n = n
        if n.layer != "tr" { n.sourceTime = store.textInfo(pid)?.time }
        all.append(n)
        store.saveAnnotations(pid, all)
        onPaperChanged?(pid)
    }

    public func updateNote(_ pid: String, _ id: String, _ change: (inout PDFNote) -> Void) {
        var all = store.annotations(pid)
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        change(&all[i])
        store.saveAnnotations(pid, all)
        onPaperChanged?(pid)
    }

    public func deleteNote(_ pid: String, _ id: String) {
        store.saveAnnotations(pid, store.annotations(pid).filter { $0.id != id })
        onPaperChanged?(pid)
    }

    /// 让 AI 总结一条批注：这段话说了什么、在论文里起什么作用；有自己写的批注时一并回应
    @discardableResult
    public func summarizeNote(_ pid: String, _ id: String) -> LiveRun {
        start(kind: "note", pid: pid, title: "总结批注", key: "\(pid):note:\(id)") { [unowned self] run in
            guard let n = self.store.annotations(pid).first(where: { $0.id == id }) else { return }
            let page = self.pages(for: pid)?.raw[safe: n.page - 1] ?? ""
            let user = "<第 \(n.page) 页原文>\n[[P\(n.page)]]\n\(page.prefix(9000))\n</第 \(n.page) 页原文>\n\n研究者标注的这段：\n> \(n.text)"
                + (n.note.isEmpty ? "" : "\n\n研究者写的批注：\(n.note)") + "\n\n" + self.promptText("_annot.md")
            let c = try await self.call(run, role: "chat", messages: [LLMMessage(role: "system", text: self.system(pid)), LLMMessage(role: "user", text: self.readingContext(pid) + "\n\n" + user)])
            let text = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty else { throw LLMError.empty }
            self.updateNote(pid, id) { $0.summary = text }
        }
    }

    /// 把这篇论文的所有批注整理成一段读书笔记，追加到笔记里
    @discardableResult
    public func summarizeAllNotes(_ pid: String) -> LiveRun {
        start(kind: "note", pid: pid, title: "整理批注", key: "\(pid):notes-all") { [unowned self] run in
            let all = self.store.annotations(pid)
            guard !all.isEmpty else { throw FetchError.failed("这篇论文还没有批注") }
            let list = all.enumerated().map { i, n in
                "[\(i + 1)] 第 \(n.page) 页（\(["highlight": "高亮", "underline": "下划线", "strike": "删除线"][n.kind] ?? n.kind)）：\(n.text.prefix(500))" + (n.note.isEmpty ? "" : "\n    我的批注：\(n.note)")
            }.joined(separator: "\n")
            let c = try await self.call(run, role: "strong", messages: [LLMMessage(role: "system", text: self.system(pid)),
                LLMMessage(role: "user", text: "研究者在这篇论文上做的批注：\n\(list)\n\n" + self.promptText("_annot_all.md"))])
            let text = CiteParser.repairBrackets(c.result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !text.isEmpty else { throw LLMError.empty }
            var notes = self.store.readString(pid, "notes.md")
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            notes += (notes.isEmpty ? "" : "\n\n") + "## 批注整理（\(f.string(from: Date()))）\n\n" + text + "\n"
            self.store.writeString(pid, "notes.md", notes)
        }
    }
}

extension Engine {
    /// 选了一段文字准备追问时，结合这段文字、正在看的那一步、之前问过的问题，想几个值得问的追问（研究者可以直接用或改）
    @discardableResult
    public func suggestQuestions(_ pid: String, quote: String, focus: String, recent: [String], onDone: @escaping @MainActor ([String]) -> Void) -> LiveRun {
        start(kind: "suggest", pid: pid, title: "想几个追问", key: "\(pid):suggest") { [unowned self] run in
            let summary = self.store.readString(pid, "summary.txt")
            let user = "论文：\(self.store.meta(pid)?.title ?? "")" + (summary.isEmpty ? "" : "\n论文概要：\(summary.prefix(300))")
                + (focus.isEmpty ? "" : "\n研究者正在看：\(focus)") + (self.config.focus.isEmpty ? "" : "\n研究者的方向：\(self.config.focus)") + self.profileLine(pid)
                + (recent.isEmpty ? "" : "\n研究者之前问过：\n" + recent.suffix(4).map { "- " + $0.prefix(80) }.joined(separator: "\n"))
                + "\n\n研究者选中的这段：\n> \(quote.prefix(1200))\n\n" + self.prompts.text("_suggest.md")
            let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "user", text: self.readingContext(pid) + "\n\n" + user)])
            onDone(Engine.parseSuggestions(c.result.text))
        }
    }

    /// 这篇论文用的研究画像（给建议问题用，只取开头）
    func profileLine(_ pid: String) -> String {
        guard let rp = config.profile(for: store.meta(pid)?.profile), !rp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return "\n研究者具体在做的工作（研究画像「\(rp.name)」）：\(rp.text.prefix(800))"
    }

    public nonisolated static func parseSuggestions(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { l in
            var t = l.trimmingCharacters(in: .whitespaces)
            while let f = t.first, "-*•·0123456789.、)） ".contains(f) { t.removeFirst() }
            return t.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”"))
        }.filter { $0.count >= 4 && $0.count <= 60 }.prefix(4).map { $0 }
    }
}

extension Engine {
    /// 这篇论文的快捷问题：从论文本身和研究者读到现在关注的东西出发（问过的问题、批注、正在看的那一步），不是通用模板。存在 questions.json
    public func paperQuestions(_ pid: String) -> [String] {
        store.readJSON([String].self, from: store.paperDir(pid).appendingPathComponent("questions.json")) ?? []
    }

    @discardableResult
    public func makePaperQuestions(_ pid: String, focus: String) -> LiveRun {
        start(kind: "questions", pid: pid, title: "想快捷问题", key: "\(pid):questions") { [unowned self] run in
            let brief = self.store.moduleResult(pid, "brief")?.text ?? self.store.readString(pid, "summary.txt")
            let asked = self.store.chat(pid).filter { $0.role == "user" }.suffix(8).map { "- " + $0.content.prefix(80) }.joined(separator: "\n")
            let notes = self.store.annotations(pid).suffix(10).map { "- 第\($0.page)页：\($0.text.prefix(80))" + ($0.note.isEmpty ? "" : "（批注：\($0.note.prefix(60))）") }.joined(separator: "\n")
            let user = "论文：\(self.store.meta(pid)?.title ?? "")\n\n<速读>\n\(brief.prefix(5000))\n</速读>"
                + (focus.isEmpty ? "" : "\n\n研究者正在看：\(focus)") + (self.config.focus.isEmpty ? "" : "\n研究者的方向：\(self.config.focus)") + self.profileLine(pid)
                + (asked.isEmpty ? "" : "\n\n研究者问过的问题：\n\(asked)") + (notes.isEmpty ? "" : "\n\n研究者的批注：\n\(notes)")
                + "\n\n" + self.prompts.text("_paper_q.md")
            let c = try await self.call(run, role: "util", messages: [LLMMessage(role: "system", text: self.system(pid)), LLMMessage(role: "user", text: self.readingContext(pid) + "\n\n" + user)])
            let list = Array(Engine.parseLines(c.result.text).prefix(6))
            guard !list.isEmpty else { throw LLMError.empty }
            self.store.writeJSON(list, to: self.store.paperDir(pid).appendingPathComponent("questions.json"))
            self.onPaperChanged?(pid)
        }
    }

    /// 和 parseSuggestions 一样清理编号，但不限 4 条
    public nonisolated static func parseLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { l in
            var t = l.trimmingCharacters(in: .whitespaces)
            while let f = t.first, "-*•·0123456789.、)） ".contains(f) { t.removeFirst() }
            return t.trimmingCharacters(in: CharacterSet(charactersIn: " \"“”"))
        }.filter { $0.count >= 4 && $0.count <= 60 }
    }
}

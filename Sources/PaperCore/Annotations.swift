import Foundation

/// PDF 批注：高亮、下划线、删除线，可以写批注内容，也可以让 AI 总结。存在论文文件夹的 annotations.json 里，随云端同步。
extension Engine {
    public func addNote(_ pid: String, _ n: PDFNote) {
        var all = store.annotations(pid)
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
                + (n.note.isEmpty ? "" : "\n\n研究者写的批注：\(n.note)") + "\n\n" + self.prompts.text("_annot.md")
            let c = try await self.call(run, role: "chat", messages: [LLMMessage(role: "system", text: self.system(pid)), LLMMessage(role: "user", text: user)])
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
            let c = try await self.call(run, role: "chat", messages: [LLMMessage(role: "system", text: self.system(pid)),
                LLMMessage(role: "user", text: "研究者在这篇论文上做的批注：\n\(list)\n\n" + self.prompts.text("_annot_all.md"))])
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

import Foundation

/// 阅读身份：读一篇论文之前，先让模型看题目、来源、摘要和章节结构，写出"该请哪一类专家、按什么标准来读这篇论文"。
/// 结果存成论文文件夹里的 persona.md，之后这篇论文的每一次调用（速读、深读、问答、深挖）都以它开头。
/// 这样不需要事先把论文归到某个学科：计算机、传播学、交叉方向或者别的领域，都按论文自己的情况来定。
extension Engine {
    static let fallbackPersona = "**身份**：你是一位严谨的学术论文评审人，熟悉这篇论文所在的领域，按这个领域评价这类论文的通行标准来读它。"

    public func persona(_ pid: String) -> String {
        store.readString(pid, "persona.md").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 研究者手动修改身份设定
    public func savePersona(_ pid: String, _ text: String) {
        store.writeString(pid, "persona.md", text.trimmingCharacters(in: .whitespacesAndNewlines))
        onPaperChanged?(pid)
    }

    /// 还没有身份设定时生成一份。同一篇论文同时有几个任务需要时只生成一次。生成失败不影响后面的任务，这次先用通用身份
    func ensurePersona(_ run: LiveRun, _ pid: String) async {
        guard persona(pid).isEmpty, config.isConfigured, store.hasText(pid) else { return }
        if let t = personaTasks[pid] { await t.value; return }
        let t = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.buildPersona(run, pid)
        }
        personaTasks[pid] = t
        await t.value
        personaTasks[pid] = nil
    }

    func buildPersona(_ run: LiveRun, _ pid: String) async {
        guard let meta = store.meta(pid), let info = store.textInfo(pid) else { return }
        run.addLog("先看题目、摘要和来源，确定用什么身份读这篇论文…")
        let body = info.sections.filter { $0.kind != "references" }
        let all = body.map(\.text).joined(separator: "\n")
        let head = String(all.prefix(3200))
        let cjk = head.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count
        var facts = [Engine.metaBlock(meta), "全文：\(info.nPages) 页，约 \(info.nChars) 字符，正文语言：\(cjk * 4 > head.count ? "中文" : "英文或其他语言")"]
        if !info.source.isEmpty { facts.append("全文取得方式：\(info.source)") }
        if let src = meta.pdfSource, src.hasPrefix("http"), let host = URL(string: src)?.host { facts.append("PDF 下载自：\(host)") }
        let titles = body.prefix(40).map { "\($0.title)（第 \($0.page) 页起）" }.joined(separator: "\n")
        let tail = body.last { $0.kind == "conclusion" }.map { String($0.text.prefix(1500)) } ?? String(all.suffix(1500))
        let user = "<论文信息>\n\(facts.joined(separator: "\n"))\n</论文信息>\n\n<开头>\n\(head)\n</开头>\n\n<章节标题>\n\(titles)\n</章节标题>\n\n<结尾>\n\(tail)\n</结尾>"
        do {
            let c = try await call(run, role: "strong", messages: [LLMMessage(role: "system", text: prompts.text("_persona.md")), LLMMessage(role: "user", text: user)]) { _ in }
            let text = c.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains("身份"), text.count >= 40 else { run.addLog("没有得到可用的身份设定，这次先用通用身份"); return }
            store.writeString(pid, "persona.md", String(text.prefix(1600)))
            onPaperChanged?(pid)
        } catch {
            run.addLog("身份设定没有生成（\(error.localizedDescription)），这次先用通用身份")
        }
    }

    /// 重新生成身份设定。没有生成出来时保留原来的
    @discardableResult
    public func regeneratePersona(_ pid: String) -> LiveRun {
        start(kind: "persona", pid: pid, title: "确定阅读身份", key: "\(pid):persona") { [unowned self] run in
            guard self.store.hasText(pid) else { throw FetchError.failed("还没有全文") }
            let old = self.persona(pid)
            self.store.writeString(pid, "persona.md", "")
            await self.buildPersona(run, pid)
            if self.persona(pid).isEmpty {
                self.store.writeString(pid, "persona.md", old)
                throw FetchError.failed("没有生成新的身份设定" + (old.isEmpty ? "" : "，保留了原来的"))
            }
        }
    }

    /// 身份设定里"身份"那一句，用来在界面上显示
    public nonisolated static func personaLine(_ text: String) -> String {
        guard let g = Rx(#"\*\*身份\*\*[:：]\s*([^\n]+)"#).groups(text), let line = g[1] else { return "" }
        var s = line.trimmingCharacters(in: .whitespaces)
        for p in ["你是一位", "你是一名", "你是"] where s.hasPrefix(p) { s.removeFirst(p.count); break }
        return s.split(whereSeparator: { "，。；,;".contains($0) }).first.map(String.init) ?? s
    }
}

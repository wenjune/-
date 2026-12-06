import Foundation

/// 可由 AI 更新的偏好。用户给出的明确要求单独保存。
public struct ReadingPreferences: Codable, Equatable, Sendable {
    public var background = ""
    public var focus = ""
    public var style = ""
    public var transfer = ""

    public init() {}

    public var isEmpty: Bool { self == ReadingPreferences() }

    public var text: String {
        [("读者背景", background), ("关注重点", focus), ("讲解方式", style), ("研究联系", transfer)]
            .filter { !$0.1.isEmpty }
            .map { "\($0.0)：\($0.1)" }.joined(separator: "\n")
    }
}

public struct ReadingMemory: Codable, Equatable, Sendable {
    public var instructions = ""
    public var preferences = ReadingPreferences()
    public var includeQuestions = false
    public var includeNotes = false
    public var selectedPapers: Set<String> = []
    public var updated: Double = 0

    public init() {}
}

extension AppConfig {
    public func memory(for scope: String) -> ReadingMemory { readingMemories[scope] ?? ReadingMemory() }
}

public struct UsageEvent: Codable, Sendable {
    public var kind: String
    public var text: String
    public var time: Double
    public var scope: String?
    public var paper: String?
}

extension Store {
    var usageURL: URL { root.appendingPathComponent("usage.json") }

    public func usage() -> [UsageEvent] { readJSON([UsageEvent].self, from: usageURL) ?? [] }

    /// 记下用户主动选择的细看、解释、改写，或实际发送的问题。
    public func logUsage(_ kind: String, _ text: String, scope: String? = nil, paper: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var all = usage()
        all.append(UsageEvent(kind: kind, text: String(text.prefix(200)), time: Date().timeIntervalSince1970, scope: scope, paper: paper))
        writeJSON(Array(all.suffix(240)), to: usageURL)
    }
}

extension Engine {
    public func readingScope(_ pid: String) -> String {
        config.profile(for: store.meta(pid)?.profile)?.id ?? ""
    }

    public func remember(_ kind: String, _ text: String, paper pid: String) {
        store.logUsage(kind, text, scope: readingScope(pid), paper: pid)
    }

    public func memoryPapers(_ scope: String) -> [PaperMeta] {
        let library = store.library()
        return library.order.compactMap { library.papers[$0] }.filter { (config.profile(for: $0.profile)?.id ?? "") == scope }
    }

    func memoryEvents(_ scope: String) -> [UsageEvent] {
        let memory = config.memory(for: scope)
        return store.usage().filter { event in
            guard (event.scope ?? "") == scope else { return false }
            if event.kind == "question" { return memory.includeQuestions && event.paper.map(memory.selectedPapers.contains) == true }
            return ["rewrite", "dig", "explain"].contains(event.kind)
        }
    }

    public func shouldUpdateGuide(_ scope: String) -> Bool {
        let memory = config.memory(for: scope)
        let new = memoryEvents(scope).filter { $0.time > memory.updated }
        return new.count >= (memory.updated == 0 ? 4 : 12)
    }

    public func guideMaterial(scope: String = "") -> String {
        let memory = config.memory(for: scope)
        let profile = config.profiles.first { $0.id == scope }
        var parts: [String] = []
        if !config.focus.isEmpty { parts.append("研究方向：\(config.focus.prefix(1200))") }
        if let profile, !profile.text.isEmpty { parts.append("当前画像「\(profile.name)」：\n\(profile.text.prefix(1200))") }
        let instructions = [config.memory(for: "").instructions] + (scope.isEmpty ? [] : [memory.instructions])
        let rules = instructions.filter { !$0.isEmpty }.joined(separator: "\n")
        if !rules.isEmpty { parts.append("用户明示的要求（仅用来排除冲突）：\n\(rules.prefix(2000))") }
        if !memory.preferences.isEmpty { parts.append("已有 AI 偏好：\n\(memory.preferences.text.prefix(2000))") }
        let labels = ["rewrite": "改写要求", "dig": "主动细看", "explain": "主动求解释", "question": "已发送的用户问题"]
        for event in memoryEvents(scope).suffix(24) {
            if let label = labels[event.kind] { parts.append("\(label)：\(event.text)") }
        }

        // 只读显式选中的论文。问答里只取实际发送的用户消息。
        for paper in memoryPapers(scope).filter({ memory.selectedPapers.contains($0.id) }).prefix(12) {
            if memory.includeQuestions {
                let questions = store.chat(paper.id).filter { $0.role == "user" }.suffix(3)
                parts += questions.map { "已发送的用户问题：\($0.content.prefix(120))" }
            }
            if memory.includeNotes {
                let notes = ChatMsg.notesForOrganizing(store.readString(paper.id, "notes.md"), history: store.chat(paper.id))
                if !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append("笔记（可能包含 AI 解释）：\(notes.prefix(240))") }
                parts += store.annotations(paper.id).filter { !$0.note.isEmpty }.suffix(2).map { "用户批注：\($0.note.prefix(120))" }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    @discardableResult
    public func updateGuide(scope: String = "", onDone: @escaping @MainActor (ReadingMemory) -> Void) -> LiveRun {
        start(kind: "guide", pid: nil, title: "更新阅读记忆", key: "guide:\(scope)") { [unowned self] run in
            let material = self.guideMaterial(scope: scope)
            guard !material.isEmpty else { throw FetchError.failed("还没有可参考的阅读记录。可以先填写画像，或读一篇论文并选择想细看的内容") }
            let original = self.config.memory(for: scope)
            let watermark = Date().timeIntervalSince1970
            let call = try await self.call(run, role: "strong", messages: [
                LLMMessage(role: "system", text: self.prompts.text("_guide.md")),
                LLMMessage(role: "user", text: material)
            ])
            try Task.checkCancellation()
            guard !call.result.cut, let data = Engine.jsonObjectData(call.result.text),
                  var preferences = try? JSONDecoder().decode(ReadingPreferences.self, from: data) else {
                throw FetchError.failed("模型返回的阅读记忆格式无效，已保留现有偏好")
            }
            var current = self.config.memory(for: scope)
            guard current.preferences == original.preferences, current.includeNotes == original.includeNotes,
                  current.includeQuestions == original.includeQuestions, current.selectedPapers == original.selectedPapers else {
                throw FetchError.failed("阅读记忆或资料范围已修改，请重新更新")
            }
            for key in [\ReadingPreferences.background, \.focus, \.style, \.transfer] {
                let value = preferences[keyPath: key].trimmingCharacters(in: .whitespacesAndNewlines)
                preferences[keyPath: key] = value.isEmpty ? original.preferences[keyPath: key] : String(value.prefix(350))
            }
            current.preferences = preferences
            current.updated = watermark
            onDone(current)
        }
    }

    nonisolated static func jsonObjectData(_ text: String) -> Data? {
        guard let first = text.firstIndex(of: "{"), let last = text.lastIndex(of: "}"), first < last else { return nil }
        return Data(text[first...last].utf8)
    }
}

extension ChatMsg {
    /// 旧对话正文中仍可能包含建议。读取时识别明确标记的末尾区块。
    public static func splitAnswer(_ text: String) -> (body: String, suggestions: [String]) {
        let lines = text.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: {
            Rx(#"^\s*(?:#{1,6}\s+)?(?:\*\*)?(?:可以接着问|推荐追问|AI\s*建议的追问)(?:\*\*)?\s*[:：]?\s*(?:\*\*)?\s*$"#).test($0)
        }), index > 0 else { return (text, []) }
        let tail = lines.dropFirst(index + 1).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !tail.isEmpty, tail.count <= 6, tail.allSatisfy({ Rx(#"^(\d+[.、)]\s*|[-*•]\s+)"#).test($0) || $0.hasSuffix("？") || $0.hasSuffix("?") }) else { return (text, []) }
        let suggestions = tail.map(questionText).filter { !$0.isEmpty }
        let body = lines.prefix(index).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? (text, []) : (body, suggestions)
    }

    static func questionText(_ line: String) -> String {
        Rx(#"^\s*(?:\d+[.、)]\s*|[-*•]\s+)"#).replace(line, "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var answerBody: String { role == "assistant" ? Self.splitAnswer(content).body : content }

    public var displayContent: String {
        guard let suggestions, !suggestions.isEmpty else { return content }
        return answerBody + "\n\n可以接着问：\n\n" + suggestions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }

    /// 在给整理任务的副本里剔除可与历史明确对上的未发送建议。原始笔记仍用于撤销。
    public static func notesForOrganizing(_ notes: String, history: [ChatMsg]) -> String {
        let proposed = Set(history.filter { $0.role == "assistant" }.flatMap { $0.suggestions ?? splitAnswer($0.content).suggestions })
        let asked = Set(history.filter { $0.role == "user" }.map { questionText($0.content) })
        let unsent = proposed.subtracting(asked)
        guard !unsent.isEmpty else { return notes }
        var assistantSection = false
        return notes.components(separatedBy: "\n").filter { line in
            let heading = Rx(#"^\s*(?:#{1,6}\s+)?(?:\*\*)?(可以接着问|推荐追问|AI\s*建议的追问|研究者疑问)(?:\*\*)?\s*[:：]?\s*$"#)
            if heading.test(line) { assistantSection = true; return true }
            if line.hasPrefix("#") || line.hasPrefix("**问") || line.hasPrefix("**答") { assistantSection = false }
            return !assistantSection || !unsent.contains(questionText(line))
        }.joined(separator: "\n")
    }
}

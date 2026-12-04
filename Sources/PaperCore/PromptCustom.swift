import Foundation

/// 研究者对提示词的定制。不改自带的提示词文件，而是另外记下"补充要求"和"追加的小节"，运行时接在自带提示词后面。
/// 这样更新 App、自带提示词改进之后，定制照样生效，也不会挡住新版本的改进。存在资料库的 prompts/custom.json（随云端同步）。
///
/// 只有和阅读方式、阅读目标直接相关的部分可以定制；总原则、通读、复核、引文修正、找论文、来源识别这类
/// 系统提示词决定了流程和输出格式，只能查看，不能修改。
public struct CustomSection: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID().uuidString
    public var title: String
    /// 这一节要写什么
    public var ask: String
    public init(title: String, ask: String) { self.title = title; self.ask = ask }
}

public struct PromptCustom: Codable, Equatable, Sendable {
    /// 所有带读步骤和问答都遵守的阅读偏好
    public var global = ""
    /// 带读步骤 id → 补充要求
    public var modules: [String: String] = [:]
    /// 带读步骤 id → 追加的小节（会和自带的小节一样逐节撰写、复核）
    public var sections: [String: [CustomSection]] = [:]
    /// 阅读目的 id → 补充说明
    public var purposes: [String: String] = [:]
    /// 追问、逐点深挖、图表讲解、批注总结的补充要求
    public var tools: [String: String] = [:]
    public var updated: Double = 0
    public init() {}

    /// 可以定制的辅助提示词：文件名 → 显示的名称
    public static let toolFiles: [(file: String, name: String)] = [("_chat.md", "追问"), ("_dig.md", "逐点深挖"), ("_figure.md", "图表讲解"), ("_annot.md", "批注总结")]

    public var isEmpty: Bool { self == PromptCustom() || (global.isEmpty && modules.values.allSatisfy(\.isEmpty) && sections.values.allSatisfy(\.isEmpty) && purposes.values.allSatisfy(\.isEmpty) && tools.values.allSatisfy(\.isEmpty)) }

    static func block(_ items: [String]) -> String {
        let t = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return t.isEmpty ? "" : "\n\n<研究者的补充要求（和上面的要求冲突时，以上面的格式和准确性要求为准，其余按这里的偏好调整）>\n" + t.joined(separator: "\n") + "\n</研究者的补充要求>"
    }
}

extension PromptLibrary {
    var customURL: URL { store.userPromptsDir.appendingPathComponent("custom.json") }

    public func custom() -> PromptCustom { store.readJSON(PromptCustom.self, from: customURL) ?? PromptCustom() }

    public func saveCustom(_ c: PromptCustom) {
        var c = c
        c.updated = Date().timeIntervalSince1970
        store.writeJSON(c, to: customURL)
    }

    /// 旧版本是整份覆盖自带的提示词文件，更新后会挡住新版本的改进。第一次运行新版本时把这些文件移到 prompts/旧版改动/ 保存起来，不再生效
    @discardableResult
    public func retireOverrides() -> [String] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: store.userPromptsDir.path)) ?? []).filter { $0.hasSuffix(".md") }
        guard !files.isEmpty else { return [] }
        let dest = store.userPromptsDir.appendingPathComponent("旧版改动")
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for f in files {
            let to = dest.appendingPathComponent(f)
            try? fm.removeItem(at: to)
            try? fm.moveItem(at: store.userPromptsDir.appendingPathComponent(f), to: to)
        }
        return files
    }
}

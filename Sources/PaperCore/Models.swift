import Foundation

// MARK: - 论文

public struct PaperMeta: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var url: String = ""
    public var pdfURL: String = ""
    public var tags: [String] = []
    public var note: String = ""
    public var venue: String = ""
    public var score: String = ""
    public var extra: [String: String] = [:]
    public var added: Double = Date().timeIntervalSince1970
    /// 论文文件夹名（"标题 [id]"）。创建后保持不变，改标题不会移动文件夹。
    public var folder: String?
    public var folderSyncLocked: Bool?
    /// PDF 的状态：nil 或 local = 在本地；archived = 已归档到云端；released = 已释放，可按来源重新下载
    public var pdfState: String?
    public var pdfBytes: Int?
    /// PDF 的来源：http 链接表示可以重新下载；其他（手动上传等）表示本地是唯一副本
    public var pdfSource: String?
    /// 归档后的文件名
    public var archiveName: String?
    public var archiveTarget: String?
    /// 在 PDF 里做过高亮等修改：这时不能靠重新下载恢复，只能归档
    public var pdfEdited: Bool?
    public var lastOpened: Double?
    public var starred: Bool?
    /// 导入清单里给出的本地 PDF 路径（例如 Zotero 导出的附件路径）
    public var localFile: String?
    /// 论文信息最近一次修改的时间（多设备同步时新的为准）
    public var updated: Double?
    /// AI 整理给出的文件夹建议，和研究者忽略过的那个文件夹名
    public var suggest: FolderSuggestion?
    public var ignoredSuggest: String?
    /// 读这篇论文时用哪份研究画像（nil 用默认的，"none" 不用）
    public var profile: String?
    /// 来源和等级（见 Venue.swift）
    public var venueInfo: VenueInfo?
    /// 重要程度 1–5（0 或 nil 表示没标）
    public var importance: Int?
    /// 所在的文件夹（PaperCollection 的 id）
    public var collections: [String]?
    /// 读这篇论文的目的（见 Purpose）。nil 表示用设置里的默认值。
    public var purpose: String?

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct Library: Codable {
    public var order: [String] = []
    public var papers: [String: PaperMeta] = [:]
    /// 文件夹（像 Zotero 的分类）。一篇论文可以同时放在几个文件夹里
    public var collections: [PaperCollection]?
    public var deletedCollections: [String: Double]?
    /// AI 整理建议的文件夹改名
    public var renames: [FolderRename]?
    public init() {}
}

/// 研究画像：研究者具体在研究什么。可以直接写，也可以让模型读一个文件夹来总结
public struct ResearchProfile: Codable, Identifiable, Hashable, Sendable {
    public var id: String = "rp_" + UUID().uuidString.prefix(8).lowercased()
    public var name: String
    public var text: String = ""
    public var folder: String = ""
    public var updated: Double = 0
    public init(name: String, text: String = "", folder: String = "") { self.name = name; self.text = text; self.folder = folder }
}

extension AppConfig {
    /// 某篇论文实际使用的画像：论文单独选过就用选的，否则用默认的
    public func profile(for paper: String?) -> ResearchProfile? {
        if paper == "none" { return nil }
        return profiles.first { $0.id == paper } ?? profiles.first { $0.id == activeProfile }
    }
}

public struct PaperCollection: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// 上级文件夹（nil 是最上层）
    public var parent: String?
    public var updated: Double?
    public init(id: String = "c_" + UUID().uuidString.prefix(8).lowercased(), name: String, parent: String? = nil) { self.id = id; self.name = name; self.parent = parent; self.updated = Date().timeIntervalSince1970 }
}

/// PDF 上的批注。存在论文文件夹的 annotations.json 里，不写进 PDF 文件（PDF 保持原样，随时可以重新下载；批注随云端同步）
public struct PDFNote: Codable, Identifiable, Hashable, Sendable {
    public var id: String = UUID().uuidString
    /// highlight / underline / strike
    public var kind: String
    /// yellow / green / blue / pink / purple
    public var color: String = "yellow"
    public var page: Int
    /// 每一行的矩形（PDF 页面坐标）：[x, y, 宽, 高]
    public var rects: [[Double]]
    /// 被标注的原文
    public var text: String
    /// 自己写的批注内容
    public var note: String = ""
    /// AI 对这段的总结
    public var summary: String = ""
    /// 标在哪个版本上：nil 是原文，"tr" 是译文
    public var layer: String?
    public var sourceTime: Double?
    public var time: Double = Date().timeIntervalSince1970
    public init(kind: String, color: String = "yellow", page: Int, rects: [[Double]], text: String) {
        self.kind = kind; self.color = color; self.page = page; self.rects = rects; self.text = text
    }

    public func canLocate(in originalTime: Double?) -> Bool {
        guard layer != "tr", let originalTime else { return true }
        return sourceTime.map { $0 == originalTime } ?? (time >= originalTime)
    }
}

public struct Section: Codable, Hashable {
    public var title: String
    public var kind: String
    public var page: Int
    public var text: String
}

public struct TextInfo: Codable {
    public var nPages: Int
    public var nChars: Int
    public var source: String
    public var isPDF: Bool
    public var time: Double
    public var sections: [Section]
    public var revision: String? = nil
}

public struct Progress: Codable, Equatable {
    public var read: [String] = []
    public var finished: Bool = false
    public init() {}
}

public struct ChatMsg: Codable, Identifiable, Hashable {
    public var id: String = UUID().uuidString
    public var role: String
    public var content: String
    public var time: Double = Date().timeIntervalSince1970
    public var model: String?
    /// 相对论文目录的图片路径（框选提问时的截图）
    public var image: String?
    public var page: Int?
    /// AI 提出的可选追问。只有发送后的消息才写成用户消息。
    public var suggestions: [String]?

    public init(role: String, content: String, model: String? = nil, image: String? = nil, page: Int? = nil) {
        self.role = role
        self.content = content
        self.model = model
        self.image = image
        self.page = page
    }
}

// MARK: - 带读模块

public struct ModuleDef: Identifiable, Hashable {
    public var id: String
    public var title: String
    public var order: Int
    public var role: String
    public var deps: [String]
    public var focus: [String]
    public var needsReviews: Bool
    public var desc: String
    public var body: String
    /// 可选：附带哪类章节的页面截图（例如 experiments），需要多模态模型
    public var pageImages: String
    public var fileName: String
    public var customized: Bool
}

public struct Usage: Codable, Hashable, Sendable {
    public var input: Int = 0
    public var output: Int = 0
    public init(input: Int = 0, output: Int = 0) {
        self.input = input
        self.output = output
    }
}

public struct ModuleMeta: Codable, Hashable {
    public var model: String = ""
    public var provider: String = ""
    public var role: String = ""
    public var time: Double = 0
    public var seconds: Double = 0
    public var usage: Usage = Usage()
    public var truncated: Bool = false
    public var outputCut: Bool? = nil
    public var sourceTime: Double?
    public var reviewState: String?
    public var charsIn: Int = 0
    public var think: String = ""
    public var style: String? = nil
    public init() {}

    public func isFromOlderVersion(than current: Double) -> Bool {
        if let sourceTime { return sourceTime != current }
        return time > 0 && time < current
    }
}

public struct ModuleResult: Hashable {
    public var text: String
    public var meta: ModuleMeta
}

// MARK: - 配置

public struct Provider: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    /// openai（OpenAI 兼容）或 anthropic
    public var kind: String
    public var baseURL: String
    public var preset: String?

    public init(id: String = String(UUID().uuidString.prefix(8)).lowercased(), name: String, kind: String, baseURL: String, preset: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.preset = preset
    }

    public var isMiniMax: Bool {
        let h = (URL(string: baseURL)?.host ?? "").lowercased()
        return h.contains("minimax")
    }
}

public struct RoleConfig: Codable, Hashable, Sendable {
    public var provider: String = ""
    public var model: String = ""
    public var temperature: Double? = 0.3
    public var maxTokens: Int? = 16000
    /// 思考强度：空 = 不传，由服务商决定；low / medium / high / xhigh / max
    public var effort: String? = nil
    public init(provider: String = "", model: String = "", temperature: Double? = 0.3, maxTokens: Int? = 16000) {
        self.provider = provider
        self.model = model
        self.temperature = temperature
        self.maxTokens = maxTokens
    }
}

public struct ArchiveConfig: Codable, Equatable, Sendable {
    /// none = 不归档；folder = 一个文件夹（iCloud 云盘、同步盘、移动硬盘、NAS）；webdav = WebDAV 网盘
    public var kind: String = "none"
    public var path: String = ""
    public var url: String = ""
    public var user: String = ""
    public init() {}
}

public struct ReadingMode: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var modules: [String]
    public init(id: String, name: String, modules: [String]) {
        self.id = id
        self.name = name
        self.modules = modules
    }
}

public struct AppConfig: Codable, Equatable {
    public var providers: [Provider] = []
    /// strong / fast / chat / vision
    public var roles: [String: RoleConfig] = [
        "strong": RoleConfig(maxTokens: 64000),
        "fast": RoleConfig(maxTokens: 32000),
        "chat": RoleConfig(temperature: 0.5, maxTokens: 32000),
        "vision": RoleConfig(maxTokens: 32000),
    ]
    public var moduleRoles: [String: String] = [:]
    public var focus: String = ""
    /// 默认的阅读目的
    public var purpose: String = "triage"
    /// 研究者自己写过的阅读目的，下次直接选
    public var customPurposes: [String] = []
    /// 模块生成后，把没有核对到的引句交给模型对照原文修正一次
    public var repairCitations: Bool = true
    public var maxChars: Int = 160_000
    public var concurrency: Int = 2
    public var autoFetch: Bool = true
    /// single = 单审稿人；panel = 三位审稿人加主审汇总
    public var reviewStyle: String = "single"
    public var modes: [ReadingMode] = AppConfig.defaultModes
    public var defaultMode: String = "quick"
    /// 配置格式的版本，用于升级旧配置
    public var configVersion: Int = 13
    /// 从服务商的模型列表接口取到的模型能力（键是 服务商 id|模型名）
    public var modelCaps: [String: ModelCaps] = [:]
    /// 实验审查时附带实验章节的页面截图（需要多模态模型）
    public var attachPageImages: Bool = true
    public var maxPageImages: Int = 8
    /// 订阅额度用尽时自动等待重置后继续
    public var waitForQuota: Bool = true
    public var notify: Bool = true
    /// PDF 归档位置
    public var archive: ArchiveConfig = ArchiveConfig()
    /// 本地缓存上限（MB），0 表示不限制。设置了云存储时指整个本地资料库，超出后把最久没打开的论文整篇移到云端；没有云存储时只管 PDF。
    public var pdfCapMB: Int = 1024
    /// 找论文时不用的来源（见 Finder.sources）；默认都用
    public var sourcesOff: [String] = []
    /// 阅读记忆按画像 ID 保存，空键用于通用要求和无画像时的偏好。
    public var readingMemories: [String: ReadingMemory] = [:]
    public var guideAuto: Bool = true
    /// 旧版的自由文本可能含用户手写要求，升级时迁入通用要求。
    public var readingGuide: String = ""
    /// 研究画像可以有多份（不同的方向或课题），每份有自己的名字；activeProfile 是默认用的那一份
    public var profiles: [ResearchProfile] = []
    public var activeProfile: String = ""
    /// 以下三项是只有一份画像时的旧字段，读取配置时会并入 profiles
    public var profileFolder: String = ""
    public var researchProfile: String = ""
    public var profileRole: String = "strong"
    public var profileEffort: String = ""
    public var profileUpdated: Double = 0
    /// 导入纯图片的 PDF 时自动加文字层
    public var autoTextLayer: Bool = true
    /// 深读分三步：通读记笔记 → 逐节撰写 → 对照原文复核
    public var deepWorkflow: Bool = true
    /// 自动检查更新；是否接收测试版
    public var checkUpdates: Bool = true
    public var betaUpdates: Bool = true
    /// 用户选择跳过的版本
    public var skippedVersion: String = ""
    /// 设置了云存储时，资料库的内容自动同步到云端
    public var cloudSync: Bool = true
    /// 追问时的快捷问题
    public var quickAsks: [String] = ["用最通俗的话解释核心方法", "最关键的公式里每一项是什么意思？", "这篇论文最大的漏洞是什么？",
                                      "如果要复现，最难的是哪一步？", "和最接近的工作相比，到底新在哪？", "这个结论在什么条件下不成立？"]

    public init() {}

    public static let defaultModes: [ReadingMode] = [
        ReadingMode(id: "quick", name: "速读", modules: ["brief"]),
        ReadingMode(id: "deep", name: "速读 + 精读", modules: ["brief", "deep"]),
    ]

    /// 研究者配置三个模型：读论文（roles["strong"]，最好的模型，只用在带读和笔记整理上）、对话（roles["chat"]，不填就用读论文的）、
    /// 杂活（roles["util"]，翻译、找论文、分类这类不需要深度思考的工作，不填就用对话模型）。其余用途由它们推出来：
    /// - fast：速读、阅读身份、筛选论文、引文修正这类轻量任务，用读论文的模型、取它支持的最低思考强度
    /// - vision：框选图表讲解，在两个模型里选确认支持图像的（优先对话模型）；都不支持时用对话模型，只发文字
    /// - backup：旧配置里设过的备用模型，界面上不再出现
    public func role(_ name: String) -> RoleConfig {
        let reading = withAutoOutput(roles["strong"] ?? RoleConfig())
        let set = { (r: RoleConfig?) -> RoleConfig? in r.flatMap { !$0.provider.isEmpty && !$0.model.isEmpty ? self.withAutoOutput($0) : nil } }
        let chat = set(roles["chat"]) ?? reading
        switch name {
        case "chat": return chat
        case "fast":
            var r = reading
            if let low = caps(provider: r.provider, model: r.model)?.efforts.first { r.effort = low }
            return r
        case "vision":
            if caps(provider: chat.provider, model: chat.model)?.vision == true { return chat }
            if caps(provider: reading.provider, model: reading.model)?.vision == true { return reading }
            return chat
        case "util":
            // 杂活（翻译、找论文、分类、识别来源、整理关联等）：单独配了就用它；没配时用对话模型，对话模型也没配就用读论文模型的最低思考强度
            if let u = set(roles["util"]) { return u }
            if let c = set(roles["chat"]) { return c }
            return role("fast")
        case "backup": return set(roles["backup"]) ?? reading
        default: return reading
        }
    }

    /// 最大输出不用研究者填：取模型允许的上限，但不超过 64000（思考过程也占这个额度）
    func withAutoOutput(_ r: RoleConfig) -> RoleConfig {
        var r = r
        let cap = caps(provider: r.provider, model: r.model)?.maxOutput ?? 64000
        r.maxTokens = min(cap, 64000)
        return r
    }

    /// 框选图表讲解时用哪个模型、能不能看图
    public var visionNote: String {
        let v = role("vision")
        guard !v.model.isEmpty else { return "" }
        return caps(provider: v.provider, model: v.model)?.vision == true ? "框选图表讲解用 \(v.model)（支持图像）" : "两个模型都没有确认支持图像，框选图表时只发那一页的文字"
    }

    public func provider(_ id: String) -> Provider? { providers.first { $0.id == id } }
    public var isConfigured: Bool {
        let s = roles["strong"] ?? RoleConfig()
        return !s.model.isEmpty && provider(s.provider) != nil
    }
    public func mode(_ id: String) -> ReadingMode { modes.first { $0.id == id } ?? modes.first ?? AppConfig.defaultModes[1] }
}

/// 阅读目的。同一篇论文，为了不同的目的去读，要看的东西不一样（Carey 等，"Ten simple rules for reading a scientific paper" 的第一条）。
/// 自带三种；研究者也可以写自己的目的，存在 AppConfig.customPurposes 里，下次直接选。
public struct Purpose: Identifiable, Hashable {
    public var id: String
    public var name: String
    public var guide: String
    /// 速读最后一节"对你有什么用"里要写的内容
    public var ask: String = ""
    /// 详略和侧重：每一步写作时都带上。三种目的走一样的通读和复核流程，区别只在写法
    public var style: String = Purpose.detailed
    public var isCustom = false

    public static let detailed = ""
    public static let all = [
        Purpose(id: "triage", name: "快速了解", guide: "研究者想弄明白这篇论文讲了什么、值不值得深入。", style: ""),
        Purpose(id: "learn", name: "学习", guide: "研究者想真正学会这篇论文：能用自己的话讲给同行听，能借鉴到自己的研究里。超出研究者方向的概念要解释清楚。", style: ""),
        Purpose(id: "apply", name: "借鉴研究设计", guide: "重点读设计选择、材料与方法、外部复用的前提和局限。"),
        Purpose(id: "cite", name: "核对是否可引用", guide: "重点核实研究对象、主张原句、结果的适用范围与反例，给出可跳转的证据。"),
    ]

    /// 研究者自己写的目的
    public static func custom(_ text: String) -> Purpose {
        Purpose(id: text, name: text, guide: "研究者这次读这篇论文的目的：\(text)。所有内容都围绕这个目的取舍，和它无关的一笔带过。",
                ask: "围绕读者的目的（\(text)），最有用的 2–3 条信息，具体到页码或章节。", isCustom: true)
    }

    public static func get(_ id: String?) -> Purpose {
        guard let id, !id.isEmpty else { return all[0] }
        if let p = all.first(where: { $0.id == id }) { return p }
        // 旧版本的目的
        switch id {
        case "use", "review": return all[1]
        default: return custom(id)
        }
    }
}

// MARK: - 工具

/// 宽松解码：先把默认值编码成字典，再用磁盘上的字段覆盖，这样新增的顶层字段不会让旧配置解码失败。
/// 嵌套结构里后续新增的字段必须是 Optional。
public func lenientDecode<T: Codable>(_ data: Data, default def: T) -> T {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let defData = try? JSONEncoder().encode(def),
          var base = try? JSONSerialization.jsonObject(with: defData) as? [String: Any]
    else { return def }
    for (k, v) in obj { base[k] = v }
    guard let merged = try? JSONSerialization.data(withJSONObject: base),
          let out = try? JSONDecoder().decode(T.self, from: merged)
    else { return (try? JSONDecoder().decode(T.self, from: data)) ?? def }
    return out
}

public struct Rx {
    let re: NSRegularExpression
    public init(_ pattern: String, _ options: NSRegularExpression.Options = []) {
        // 模式都是代码里的常量，写错应当在开发期直接暴露
        re = try! NSRegularExpression(pattern: pattern, options: options)
    }

    public func test(_ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// 第一个匹配的各捕获组（下标 0 是整体）
    public func groups(_ s: String) -> [String?]? {
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
    }

    public func all(_ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s))
    }

    public func replace(_ s: String, _ template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}

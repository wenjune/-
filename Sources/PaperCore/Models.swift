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
    /// PDF 的状态：nil 或 local = 在本地；archived = 已归档到云端；released = 已释放，可按来源重新下载
    public var pdfState: String?
    public var pdfBytes: Int?
    /// PDF 的来源：http 链接表示可以重新下载；其他（手动上传等）表示本地是唯一副本
    public var pdfSource: String?
    /// 归档后的文件名
    public var archiveName: String?
    /// 在 PDF 里做过高亮等修改：这时不能靠重新下载恢复，只能归档
    public var pdfEdited: Bool?
    public var lastOpened: Double?
    public var starred: Bool?
    /// 学科版本：cs（计算机科学）或 comm（传播学）。nil 表示用设置里的默认值。
    public var field: String?
    /// 导入清单里给出的本地 PDF 路径（例如 Zotero 导出的附件路径）
    public var localFile: String?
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
    public init() {}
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
    public var charsIn: Int = 0
    public var think: String = ""
    public var style: String? = nil
    public init() {}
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
    public var focus: String = "3D 生成、城市场景、建筑、CAD，以及 LLM Agent 与这些方向的结合"
    /// 传播学方向的研究方向（计算机方向用上面的 focus）
    public var focusComm: String = ""
    /// 默认的阅读目的
    public var purpose: String = "triage"
    /// 模块生成后，把没有核对到的引句交给模型对照原文修正一次
    public var repairCitations: Bool = true
    public var maxChars: Int = 160_000
    public var concurrency: Int = 2
    public var autoFetch: Bool = true
    /// single = 单审稿人；panel = 三位审稿人加 AC 汇总
    public var reviewStyle: String = "single"
    public var modes: [ReadingMode] = AppConfig.defaultModes
    public var defaultMode: String = "quick"
    /// 配置格式的版本，用于升级旧配置
    public var configVersion: Int = 4
    /// 实验审查时附带实验章节的页面截图（需要多模态模型）
    public var attachPageImages: Bool = false
    public var maxPageImages: Int = 8
    /// 订阅额度用尽时自动等待重置后继续
    public var waitForQuota: Bool = true
    public var notify: Bool = true
    /// 新导入论文默认的学科版本
    public var defaultField: String = "cs"
    /// PDF 归档位置
    public var archive: ArchiveConfig = ArchiveConfig()
    /// 本地 PDF 的总大小上限（MB），0 表示不限制。超出后把最久没打开的自动归档或释放。
    public var pdfCapMB: Int = 2048
    /// 追问时的快捷问题
    public var quickAsks: [String] = ["用最通俗的话解释核心方法", "最关键的公式里每一项是什么意思？", "这篇论文最大的漏洞是什么？",
                                      "如果要复现，最难的是哪一步？", "和最接近的工作相比，到底新在哪？", "如果用到建筑或城市场景，需要改什么？"]

    public init() {}

    public func focus(for field: String) -> String { field == "comm" ? focusComm : focus }

    public static let defaultModes: [ReadingMode] = [
        ReadingMode(id: "quick", name: "速读", modules: ["brief"]),
        ReadingMode(id: "deep", name: "精读", modules: ["brief", "method", "experiments", "weaknesses"]),
        ReadingMode(id: "review", name: "审稿", modules: ["method", "experiments", "weaknesses", "review", "realreview"]),
    ]

    public func role(_ name: String) -> RoleConfig {
        let strong = roles["strong"] ?? RoleConfig()
        guard let r = roles[name], !r.provider.isEmpty, !r.model.isEmpty else {
            if name == "vision", let c = roles["chat"], !c.provider.isEmpty, !c.model.isEmpty { return c }
            return strong
        }
        return r
    }

    public func provider(_ id: String) -> Provider? { providers.first { $0.id == id } }
    public var isConfigured: Bool {
        let s = roles["strong"] ?? RoleConfig()
        return !s.model.isEmpty && provider(s.provider) != nil
    }
    public func mode(_ id: String) -> ReadingMode { modes.first { $0.id == id } ?? modes.first ?? AppConfig.defaultModes[1] }
}

public struct Field: Identifiable, Hashable {
    public var id: String
    public var name: String
    public var hint: String
    public static let all = [
        Field(id: "cs", name: "计算机科学", hint: "按顶会审稿的标准：技术正确性、实验证据、创新性、可复现性"),
        Field(id: "comm", name: "传播学", hint: "按期刊匿名评审的标准：理论对话、研究设计、测量与抽样、论证与贡献"),
    ]
    public static func name(_ id: String) -> String { all.first { $0.id == id }?.name ?? id }
}

/// 阅读目的。同一篇论文，为了不同的目的去读，要看的东西不一样。
public struct Purpose: Identifiable, Hashable {
    public var id: String
    public var name: String
    public var guide: String
    /// 速读最后一节"对你有什么用"里要写的内容
    public var ask: String = ""
    public static let all = [
        Purpose(id: "triage", name: "判断值不值得读", guide: "研究者想尽快判断这篇论文值不值得花时间。先给结论，再给支撑结论的最少信息。", ask: "最该细看的章节和页码；哪些部分可以跳过。"),
        Purpose(id: "use", name: "为我的研究所用", guide: "研究者要把这篇论文用到自己的研究里（文献综述、立论、借鉴方法）。重点写：它和研究者方向的关系、可以引用的论点和证据（带页码）、可以借鉴的方法或材料、它没有解决而研究者可以接着做的问题。", ask: "它和读者研究方向的关系；可以引用的论点或数据（带页码）；可以借鉴的做法。读者没有填研究方向时，写这篇论文最适合被用在什么样的研究里。"),
        Purpose(id: "review", name: "审稿或评议", guide: "研究者要对这篇论文写评审或评议。重点写：证据撑不住的论断、缺失的实验或材料、需要作者回答的问题；优点简要带过。", ask: "最该追问作者的 2–3 个问题，每个问题指向具体的页码或论断。"),
        Purpose(id: "learn", name: "学方法、复现", guide: "研究者想学会或复现这篇论文的做法。重点写：具体步骤、数据与材料的来源、关键参数或操作细节，以及论文没有交代而复现时必须补上的信息。", ask: "关键步骤在哪几页；论文没有交代、复现时必须自己补上的信息。"),
    ]
    public static func get(_ id: String?) -> Purpose { all.first { $0.id == id } ?? all[0] }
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

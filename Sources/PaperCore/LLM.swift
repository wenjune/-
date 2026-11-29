import Foundation

// MARK: - 服务商预设

public struct ProviderPreset: Identifiable, Hashable {
    public var id: String
    public var name: String
    public var kind: String
    public var baseURL: String
    /// 已知的模型名，作为输入建议（其余服务商用"获取模型列表"）
    public var models: [String] = []
    public var hint: String = ""
}

public enum Presets {
    public static let all: [ProviderPreset] = [
        ProviderPreset(id: "minimax-cn", name: "MiniMax 订阅 Plan（国内）", kind: "anthropic", baseURL: "https://api.minimax.cn/anthropic",
                       models: ["MiniMax-M3.1-Flash", "MiniMax-M3"],
                       hint: "填订阅 Key（sk-cp- 开头，在 platform.minimax.cn 的套餐页获取）。按量付费的 sk-api- Key 也可以用。"),
        ProviderPreset(id: "minimax-global", name: "MiniMax Plan（海外）", kind: "anthropic", baseURL: "https://api.minimax.io/anthropic",
                       models: ["MiniMax-M3.1-Flash", "MiniMax-M3"],
                       hint: "海外站 platform.minimax.io 的 Key，和国内站不通用。"),
        ProviderPreset(id: "openai", name: "OpenAI", kind: "openai", baseURL: "https://api.openai.com/v1"),
        ProviderPreset(id: "anthropic", name: "Anthropic Claude", kind: "anthropic", baseURL: "https://api.anthropic.com"),
        ProviderPreset(id: "gemini", name: "Google Gemini", kind: "openai", baseURL: "https://generativelanguage.googleapis.com/v1beta/openai"),
        ProviderPreset(id: "deepseek", name: "DeepSeek", kind: "openai", baseURL: "https://api.deepseek.com/v1"),
        ProviderPreset(id: "moonshot", name: "Kimi（月之暗面）", kind: "openai", baseURL: "https://api.moonshot.cn/v1"),
        ProviderPreset(id: "dashscope", name: "通义千问（阿里云百炼）", kind: "openai", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ProviderPreset(id: "zhipu", name: "智谱 GLM", kind: "openai", baseURL: "https://open.bigmodel.cn/api/paas/v4"),
        ProviderPreset(id: "ark", name: "豆包（火山方舟）", kind: "openai", baseURL: "https://ark.cn-beijing.volces.com/api/v3"),
        ProviderPreset(id: "siliconflow", name: "硅基流动 SiliconFlow", kind: "openai", baseURL: "https://api.siliconflow.cn/v1"),
        ProviderPreset(id: "openrouter", name: "OpenRouter", kind: "openai", baseURL: "https://openrouter.ai/api/v1"),
        ProviderPreset(id: "ollama", name: "Ollama（本地）", kind: "openai", baseURL: "http://localhost:11434/v1", hint: "本地模型不需要 Key。"),
        ProviderPreset(id: "custom-openai", name: "自定义（OpenAI 兼容）", kind: "openai", baseURL: "",
                       hint: "任何兼容 OpenAI Chat Completions 的服务，包括各家的订阅套餐和中转服务。"),
        ProviderPreset(id: "custom-anthropic", name: "自定义（Anthropic 兼容）", kind: "anthropic", baseURL: "",
                       hint: "任何兼容 Anthropic Messages 的服务。"),
    ]

    public static func preset(_ id: String?) -> ProviderPreset? { all.first { $0.id == id } }

    /// 根据 Key 的前缀猜服务商，猜不出返回 nil
    public static func detect(key: String) -> String? {
        let k = key.trimmingCharacters(in: .whitespaces)
        if k.hasPrefix("sk-cp-") || k.hasPrefix("sk-api-") { return "minimax-cn" }
        if k.hasPrefix("sk-ant-") { return "anthropic" }
        if k.hasPrefix("sk-or-") { return "openrouter" }
        if k.hasPrefix("AIza") { return "gemini" }
        if k.hasPrefix("sk-proj-") { return "openai" }
        return nil
    }

    /// 从模型列表里挑一个做深度分析的、一个做速读的
    public static func pick(_ models: [String]) -> (strong: String, fast: String) {
        guard let first = models.first else { return ("", "") }
        let chat = models.filter { m in !["embed", "tts", "whisper", "image", "audio", "rerank", "moderation", "video", "speech"].contains { m.lowercased().contains($0) } }
        func best(_ keys: [String]) -> String? { keys.lazy.compactMap { k in chat.last { $0.lowercased().contains(k) } }.first }
        let strong = best(["opus", "reasoner", "pro", "sonnet", "max", "plus", "large", "m3"]) ?? chat.first ?? first
        let fast = best(["flash", "haiku", "mini", "lite", "turbo", "chat", "small"]) ?? strong
        return (strong, fast)
    }

    /// MiniMax 两种协议的地址只差后缀，切换协议时自动换
    public static func swapProtocol(_ baseURL: String, to kind: String) -> String {
        guard (URL(string: baseURL)?.host ?? "").contains("minimax") else { return baseURL }
        var b = baseURL
        while b.hasSuffix("/") { b.removeLast() }
        if kind == "openai", b.hasSuffix("/anthropic") { return String(b.dropLast("/anthropic".count)) + "/v1" }
        if kind == "anthropic", b.hasSuffix("/v1") { return String(b.dropLast("/v1".count)) + "/anthropic" }
        return baseURL
    }
}

// MARK: - 请求与结果

public struct LLMMessage: Sendable {
    public var role: String
    public var text: String
    public var images: [Data]
    public init(role: String, text: String, images: [Data] = []) {
        self.role = role
        self.text = text
        self.images = images
    }
}

public struct LLMRequest: Sendable {
    public var provider: Provider
    public var apiKey: String
    public var model: String
    public var messages: [LLMMessage]
    public var temperature: Double?
    public var maxTokens: Int?
    public var effort: String?
    /// 限流或服务端错误时最多自动重试几次
    public var maxRetries = 4

    public init(provider: Provider, apiKey: String, model: String, messages: [LLMMessage],
                temperature: Double? = 0.3, maxTokens: Int? = 8192, effort: String? = nil) {
        self.provider = provider
        self.apiKey = apiKey
        self.model = model
        self.messages = messages
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.effort = effort
    }
}

public struct LLMResult: Sendable {
    public var text: String
    public var thinking: String
    public var usage: Usage
    /// 输出因长度上限被截断
    public var cut: Bool
}

public enum LLMEvent: Sendable {
    case text(String)
    case thinking(String)
    case note(String)
}

public enum LLMError: LocalizedError {
    case config(String)
    case http(Int, String)
    case network(String)
    case empty

    public var errorDescription: String? {
        switch self {
        case let .config(m): return m
        case let .http(code, m): return "HTTP \(code)：\(m)"
        case let .network(m): return "网络错误：\(m)"
        case .empty: return "模型返回了空内容（可能是输出长度不够，可在设置里调大 max_tokens）"
        }
    }

    /// 限流或额度用尽这类"过一会儿可能恢复"的错误
    public var isRateOrQuota: Bool {
        guard case let .http(code, msg) = self else { return false }
        if code == 429 || code == 529 { return true }
        let low = msg.lowercased()
        return ["quota", "rate limit", "usage limit", "insufficient", "额度", "限流", "余额不足", "exceeded"].contains { low.contains($0) }
    }

    public var isAuth: Bool {
        guard case let .http(code, _) = self else { return false }
        return code == 401 || code == 403
    }
}

/// 有些模型把思考过程放在正文里的 <think>…</think> 中，流式输出时标签可能被切成两半
struct ThinkSplitter {
    private var buf = ""
    private var inside = false
    static let open = "<think>", close = "</think>"

    mutating func feed(_ s: String) -> (text: String, think: String) {
        buf += s
        var text = "", think = ""
        while !buf.isEmpty {
            let tag = inside ? Self.close : Self.open
            if let r = buf.range(of: tag) {
                if inside { think += buf[..<r.lowerBound] } else { text += buf[..<r.lowerBound] }
                buf = String(buf[r.upperBound...])
                inside.toggle()
                continue
            }
            // 结尾可能是半个标签，先留着
            var keep = 0
            for k in 1..<tag.count where buf.hasSuffix(tag.prefix(k)) { keep = k }
            let out = String(buf.dropLast(keep))
            buf = String(buf.suffix(keep))
            if inside { think += out } else { text += out }
            break
        }
        return (text, think)
    }

    mutating func flush() -> (text: String, think: String) {
        let out = buf
        buf = ""
        return inside ? ("", out) : (out, "")
    }
}

// MARK: - 客户端

public final class LLMClient: @unchecked Sendable {
    public let session: URLSession
    /// 重试等待的倍率，自测时调成 0 以免真的等
    public var backoffScale: Double = 1

    public init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 300      // 两次数据之间最长等待（推理模型思考时可能很久没有输出）
        c.timeoutIntervalForResource = 3600
        c.urlCache = nil
        c.httpAdditionalHeaders = ["User-Agent": "PaperReader/1.0"]
        self.session = URLSession(configuration: c)
    }

    static func trimSlash(_ s: String) -> String {
        var b = s.trimmingCharacters(in: .whitespaces)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    static func anthropicURL(_ base: String, _ path: String) -> String {
        let b = trimSlash(base)
        return b + (b.hasSuffix("/v1") ? "" : "/v1") + path
    }

    static func headers(_ p: Provider, _ key: String) -> [String: String] {
        var h = ["Content-Type": "application/json"]
        if p.kind == "anthropic" {
            h["x-api-key"] = key
            h["anthropic-version"] = "2023-06-01"
            // Anthropic 兼容的第三方服务（MiniMax 等）普遍用 Bearer 鉴权，两种头都带上
            if !(URL(string: p.baseURL)?.host ?? "").hasSuffix("anthropic.com"), !key.isEmpty { h["Authorization"] = "Bearer \(key)" }
        } else if !key.isEmpty {
            h["Authorization"] = "Bearer \(key)"
        }
        return h
    }

    static func errorText(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
            if let e = obj["error"] as? String { return e }
            if let b = obj["base_resp"] as? [String: Any], let m = b["status_msg"] as? String { return "\(b["status_code"] ?? "") \(m)" }
            if let m = obj["message"] as? String { return m }
        }
        return String(String(data: data, encoding: .utf8)?.prefix(300) ?? "")
    }

    func request(_ url: String, _ p: Provider, _ key: String, body: [String: Any]?) throws -> URLRequest {
        guard let u = URL(string: url), u.scheme != nil, u.host != nil else { throw LLMError.config("服务商地址无效：\(url)") }
        var req = URLRequest(url: u)
        for (k, v) in Self.headers(p, key) { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return req
    }

    public func listModels(_ p: Provider, apiKey: String) async throws -> [String] {
        let url = p.kind == "anthropic" ? Self.anthropicURL(p.baseURL, "/models?limit=200") : Self.trimSlash(p.baseURL) + "/models"
        var req = try request(url, p, apiKey, body: nil)
        req.timeoutInterval = 30
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(code) else { throw LLMError.http(code, Self.errorText(data)) }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let items = (obj["data"] as? [[String: Any]]) ?? (obj["models"] as? [[String: Any]]) ?? []
            let names = items.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
                .map { $0.replacingOccurrences(of: "models/", with: "") }
            return Array(Set(names)).sorted()
        } catch let e as LLMError { throw e } catch { throw LLMError.network(error.localizedDescription) }
    }

    struct Opts {
        var temperature: Double?
        var maxTokens: Int?
        var tokField = "max_tokens"
        var effort: String?
    }

    /// 流式调用。自动处理：参数不被接受时去掉重试（max_tokens / temperature / 思考强度），限流和网络错误时退避重试。
    public func stream(_ r: LLMRequest, onEvent: @escaping @Sendable (LLMEvent) -> Void = { _ in }) async throws -> LLMResult {
        guard !LLMClient.trimSlash(r.provider.baseURL).isEmpty else { throw LLMError.config("未配置模型服务商（请在设置中配置）") }
        guard !r.model.isEmpty else { throw LLMError.config("未指定模型名称（请在设置中填写）") }
        var opts = Opts(temperature: r.temperature, maxTokens: r.maxTokens, effort: (r.effort ?? "").isEmpty ? nil : r.effort)
        let waits: [Double] = [3, 8, 20, 40]
        var attempt = 0
        while true {
            let started = Flag()
            do {
                let cb: @Sendable (LLMEvent) -> Void = { ev in
                    if case .text = ev { started.set() }
                    onEvent(ev)
                }
                return r.provider.kind == "anthropic" ? try await anthropic(r, opts, cb) : try await openai(r, opts, cb)
            } catch let e as LLMError {
                try Task.checkCancellation()
                guard case let .http(code, msg) = e, !started.value else { throw e }
                let low = msg.lowercased()
                if code == 400 {
                    if low.contains("max_completion_tokens"), opts.tokField == "max_tokens" { opts.tokField = "max_completion_tokens"; continue }
                    if opts.effort != nil, low.contains("effort") || low.contains("output_config") || low.contains("reasoning") { opts.effort = nil; continue }
                    if low.contains("temperature"), opts.temperature != nil { opts.temperature = nil; continue }
                    if low.contains("max_tokens") || low.contains("max_completion_tokens"), opts.maxTokens != nil, r.provider.kind != "anthropic" { opts.maxTokens = nil; continue }
                    if low.contains("max_tokens"), let m = opts.maxTokens, m > 4096, r.provider.kind == "anthropic" { opts.maxTokens = m / 2; continue }
                }
                if [408, 409, 429, 500, 502, 503, 504, 529].contains(code), attempt < min(waits.count, r.maxRetries) {
                    onEvent(.note("服务端返回 \(code)，\(Int(waits[attempt])) 秒后重试…"))
                    try await Task.sleep(nanoseconds: UInt64(waits[attempt] * backoffScale * 1e9))
                    attempt += 1
                    continue
                }
                throw e
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if error is CancellationError { throw error }
                if !started.value, attempt < 3 {
                    onEvent(.note("网络错误，\(Int(waits[attempt])) 秒后重试…"))
                    try await Task.sleep(nanoseconds: UInt64(waits[attempt] * backoffScale * 1e9))
                    attempt += 1
                    continue
                }
                throw LLMError.network(error.localizedDescription)
            }
        }
    }

    /// 等响应头的最长时间（秒）
    nonisolated(unsafe) public static var headerTimeout: Double = 90

    /// 逐行读取 SSE。HTTP 状态不是 2xx 时把响应体读出来当错误信息。
    func sse(_ req: URLRequest, _ onData: (String) throws -> Bool) async throws {
        // 流式接口在开始生成之前就会返回响应头。90 秒还没有任何回应，多半是连接卡住了（代理、网络切换），
        // 放弃这次连接交给外层重试，不要干等到 5 分钟的空闲超时。
        let session = self.session
        let (bytes, resp) = try await withThrowingTaskGroup(of: (URLSession.AsyncBytes, URLResponse)?.self) { g in
            g.addTask { try await session.bytes(for: req) }
            g.addTask { try await Task.sleep(nanoseconds: UInt64(LLMClient.headerTimeout * 1e9)); return nil }
            defer { g.cancelAll() }
            guard let first = try await g.next(), let got = first else { throw URLError(.timedOut) }
            return got
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 20_000 { break } }
            throw LLMError.http(code, Self.errorText(data))
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            if try onData(line.dropFirst(5).trimmingCharacters(in: .whitespaces)) { break }
        }
    }

    static func mime(_ d: Data) -> String { d.first == 0x89 ? "image/png" : "image/jpeg" }

    func openai(_ r: LLMRequest, _ o: Opts, _ cb: @escaping @Sendable (LLMEvent) -> Void) async throws -> LLMResult {
        let msgs: [[String: Any]] = r.messages.map { m in
            if m.images.isEmpty { return ["role": m.role, "content": m.text] }
            var parts: [[String: Any]] = [["type": "text", "text": m.text]]
            for img in m.images {
                parts.append(["type": "image_url", "image_url": ["url": "data:\(Self.mime(img));base64,\(img.base64EncodedString())"]])
            }
            return ["role": m.role, "content": parts]
        }
        var body: [String: Any] = ["model": r.model, "messages": msgs, "stream": true]
        if let t = o.temperature { body["temperature"] = t }
        if let m = o.maxTokens { body[o.tokField] = m }
        if let e = o.effort { body["reasoning_effort"] = e }
        let req = try request(Self.trimSlash(r.provider.baseURL) + "/chat/completions", r.provider, r.apiKey, body: body)

        var sp = ThinkSplitter()
        var text = "", think = "", usage = Usage(), cut = false
        try await sse(req) { data in
            if data == "[DONE]" { return true }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return false }
            if let err = obj["error"] {
                let msg = (err as? [String: Any])?["message"] as? String ?? "\(err)"
                throw LLMError.http(200, msg)
            }
            if let u = obj["usage"] as? [String: Any] {
                usage = Usage(input: (u["prompt_tokens"] as? Int) ?? (u["input_tokens"] as? Int) ?? 0,
                              output: (u["completion_tokens"] as? Int) ?? (u["output_tokens"] as? Int) ?? 0)
            }
            for ch in obj["choices"] as? [[String: Any]] ?? [] {
                if (ch["finish_reason"] as? String) == "length" { cut = true }
                guard let d = ch["delta"] as? [String: Any] else { continue }
                if let rc = (d["reasoning_content"] as? String) ?? (d["reasoning"] as? String), !rc.isEmpty {
                    think += rc; cb(.thinking(rc))
                }
                if let c = d["content"] as? String, !c.isEmpty {
                    let (a, b) = sp.feed(c)
                    if !b.isEmpty { think += b; cb(.thinking(b)) }
                    if !a.isEmpty { text += a; cb(.text(a)) }
                }
            }
            return false
        }
        let (a, b) = sp.flush()
        if !a.isEmpty { text += a; cb(.text(a)) }
        if !b.isEmpty { think += b; cb(.thinking(b)) }
        return LLMResult(text: text, thinking: think, usage: usage, cut: cut)
    }

    func anthropic(_ r: LLMRequest, _ o: Opts, _ cb: @escaping @Sendable (LLMEvent) -> Void) async throws -> LLMResult {
        let system = r.messages.filter { $0.role == "system" }.map(\.text).joined(separator: "\n\n")
        let msgs: [[String: Any]] = r.messages.filter { $0.role != "system" }.map { m in
            if m.images.isEmpty { return ["role": m.role, "content": m.text] }
            var parts: [[String: Any]] = m.images.map {
                ["type": "image", "source": ["type": "base64", "media_type": Self.mime($0), "data": $0.base64EncodedString()]]
            }
            parts.append(["type": "text", "text": m.text])
            return ["role": m.role, "content": parts]
        }
        var body: [String: Any] = ["model": r.model, "messages": msgs, "stream": true, "max_tokens": o.maxTokens ?? 8192]
        if !system.isEmpty { body["system"] = system }
        if let t = o.temperature { body["temperature"] = t }
        if let e = o.effort { body["output_config"] = ["effort": e] }
        let req = try request(Self.anthropicURL(r.provider.baseURL, "/messages"), r.provider, r.apiKey, body: body)

        var sp = ThinkSplitter()
        var text = "", think = "", usage = Usage(), cut = false
        try await sse(req) { data in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return false }
            switch obj["type"] as? String {
            case "error":
                throw LLMError.http(200, ((obj["error"] as? [String: Any])?["message"] as? String) ?? data)
            case "message_start":
                if let u = (obj["message"] as? [String: Any])?["usage"] as? [String: Any] { usage.input = (u["input_tokens"] as? Int) ?? usage.input }
            case "message_delta":
                if let u = obj["usage"] as? [String: Any] {
                    usage.output = (u["output_tokens"] as? Int) ?? usage.output
                    if let i = u["input_tokens"] as? Int, i > 0 { usage.input = i }
                }
                if ((obj["delta"] as? [String: Any])?["stop_reason"] as? String) == "max_tokens" { cut = true }
            case "content_block_delta":
                guard let d = obj["delta"] as? [String: Any] else { break }
                if d["type"] as? String == "text_delta", let t = d["text"] as? String {
                    let (a, b) = sp.feed(t)
                    if !b.isEmpty { think += b; cb(.thinking(b)) }
                    if !a.isEmpty { text += a; cb(.text(a)) }
                } else if d["type"] as? String == "thinking_delta", let t = d["thinking"] as? String {
                    think += t; cb(.thinking(t))
                }
            case "message_stop":
                return true
            default: break
            }
            return false
        }
        let (a, b) = sp.flush()
        if !a.isEmpty { text += a; cb(.text(a)) }
        if !b.isEmpty { think += b; cb(.thinking(b)) }
        return LLMResult(text: text, thinking: think, usage: usage, cut: cut)
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

// MARK: - MiniMax 订阅额度

/// MiniMax 订阅 Plan 的额度：5 小时窗口和周窗口各自的剩余百分比。
/// 接口：GET {host}/v1/token_plan/remains（订阅 Key），按量付费 Key 走余额接口。
public struct PlanQuota: Sendable, Hashable {
    public struct Item: Sendable, Hashable {
        public var model: String
        public var intervalPercent: Double
        public var weeklyPercent: Double
        public var intervalEnd: Date
        public var weeklyEnd: Date
        public var notInPlan: Bool
    }

    public var items: [Item] = []
    /// 按量付费账户的可用余额（订阅 Key 时为 nil）
    public var balance: Double?
    public var fetched = Date()

    /// 文本模型里最紧的那一项（优先匹配当前用的模型名）
    public func item(for model: String) -> Item? {
        let usable = items.filter { !$0.notInPlan }
        let m = model.lowercased()
        return usable.first { $0.model.lowercased() == m }
            ?? usable.first { m.contains($0.model.lowercased()) || $0.model.lowercased().contains(m) }
            ?? usable.max { $0.intervalPercent < $1.intervalPercent }
    }

    /// 额度已用尽时返回要等到什么时候；还有额度返回 nil
    public func exhaustedUntil(model: String) -> Date? {
        guard let it = item(for: model) else { return nil }
        if it.weeklyPercent <= 0.01 { return it.weeklyEnd }
        if it.intervalPercent <= 0.01 { return it.intervalEnd }
        return nil
    }

    public var summary: String {
        if let b = balance { return String(format: "余额 %.2f", b) }
        guard let it = items.filter({ !$0.notInPlan }).max(by: { $0.intervalPercent < $1.intervalPercent }) else { return "无额度信息" }
        return String(format: "5 小时窗口剩 %.0f%% · 本周剩 %.0f%%", it.intervalPercent, it.weeklyPercent)
    }

    public static func parse(_ data: Data) throws -> PlanQuota {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LLMError.empty }
        if let br = root["base_resp"] as? [String: Any], let code = br["status_code"] as? Int, code != 0 {
            throw LLMError.http(200, "\(code) \(br["status_msg"] as? String ?? "")")
        }
        if let avail = root["available_amount"] as? Double { return PlanQuota(balance: avail) }
        guard let list = root["model_remains"] as? [[String: Any]], !list.isEmpty else { throw LLMError.empty }
        func num(_ d: [String: Any], _ k: String) -> Double? { (d[k] as? Double) ?? (d[k] as? Int).map(Double.init) }
        func pct(_ v: Double?) -> Double { guard let v, v.isFinite, v > 0 else { return 0 }; return min(100, v) }
        let items = list.map { d -> Item in
            let start = num(d, "start_time") ?? 0
            let iEnd = num(d, "end_time") ?? (start + 5 * 3_600_000)
            let wEnd = num(d, "weekly_end_time") ?? ((num(d, "weekly_start_time") ?? start) + 7 * 86_400_000)
            return Item(model: d["model_name"] as? String ?? "unknown",
                        intervalPercent: pct(num(d, "current_interval_remaining_percent")),
                        weeklyPercent: pct(num(d, "current_weekly_remaining_percent")),
                        intervalEnd: Date(timeIntervalSince1970: iEnd / 1000), weeklyEnd: Date(timeIntervalSince1970: wEnd / 1000),
                        notInPlan: num(d, "current_interval_status") == 3 && num(d, "current_weekly_status") == 3)
        }
        return PlanQuota(items: items)
    }

    public static func fetch(provider: Provider, apiKey: String, session: URLSession) async throws -> PlanQuota {
        guard provider.isMiniMax, let u = URL(string: provider.baseURL), let scheme = u.scheme, let host = u.host else {
            throw LLMError.config("只有 MiniMax 支持查询订阅额度")
        }
        let origin = "\(scheme)://\(host)" + (u.port.map { ":\($0)" } ?? "")
        let path = apiKey.hasPrefix("sk-api-") ? "/account/query_balance" : "/v1/token_plan/remains"
        var req = URLRequest(url: URL(string: origin + path)!)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 20
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(code) else { throw LLMError.http(code, LLMClient.errorText(data)) }
        return try parse(data)
    }
}

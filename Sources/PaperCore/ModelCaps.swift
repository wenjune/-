import Foundation

/// 一个模型支持哪些思考强度。界面上只列出这里确认过的档位，请求时也只发这些档位。
public struct ModelCaps: Codable, Hashable, Sendable {
    /// 可以选的思考强度，按从低到高排列。空数组表示这个模型不接受思考强度参数
    public var efforts: [String]
    /// 不指定时服务端用的档位
    public var defaultEffort: String?
    /// 能不能关闭思考（关闭后最快）
    public var canDisable = false
    public var vision: Bool?
    public var maxOutput: Int?
    /// 这份信息从哪里来：服务商的模型列表接口，或者内置的官方文档摘录
    public var source: String

    public init(efforts: [String], defaultEffort: String? = nil, canDisable: Bool = false, vision: Bool? = nil, maxOutput: Int? = nil, source: String) {
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.canDisable = canDisable
        self.vision = vision
        self.maxOutput = maxOutput
        self.source = source
    }

    /// 关闭思考在请求里的写法
    public static let off = "none"
    static let scale = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    /// 把一个档位换成这个模型支持的档位：支持就原样返回；不支持就换成最接近的（一样近时取靠近 high 的，和 DeepSeek 的映射一致）；
    /// 模型不接受思考强度时返回 nil，表示不发这个参数
    public func normalize(_ effort: String?) -> String? {
        guard let e = effort, !e.isEmpty else { return nil }
        if e == Self.off { return canDisable ? Self.off : efforts.first }
        if efforts.contains(e) { return e }
        guard !efforts.isEmpty, let want = Self.scale.firstIndex(of: e) else { return nil }
        let high = Self.scale.firstIndex(of: "high")!
        return efforts.min { a, b in
            let da = abs((Self.scale.firstIndex(of: a) ?? 0) - want), db = abs((Self.scale.firstIndex(of: b) ?? 0) - want)
            if da != db { return da < db }
            return abs((Self.scale.firstIndex(of: a) ?? 0) - high) < abs((Self.scale.firstIndex(of: b) ?? 0) - high)
        }
    }

    /// 内置的官方文档摘录。服务商的模型列表接口没有给出思考强度时用这里的
    public static func builtin(_ model: String) -> ModelCaps? {
        let m = model.lowercased()
        if m.hasPrefix("minimax-m4") {
            // MiniMax 文档（2026-12）：M4 和 M3.1-Flash 一样，output_config.effort / reasoning_effort 可取 low、medium、high、xhigh、max，省略时为 max；始终思考，不能关闭（disabled 返回 400）；支持图像输入
            return ModelCaps(efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "max", vision: true, source: "MiniMax 官方文档")
        }
        if m.hasPrefix("minimax-m3.1") {
            // MiniMax 文档：output_config.effort / reasoning_effort 可取 low、medium、high、xhigh、max，省略时为 max；不能关闭思考
            return ModelCaps(efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "max", vision: true, source: "MiniMax 官方文档")
        }
        if m == "minimax-m3" {
            // MiniMax 文档：M3 会忽略思考强度参数
            return ModelCaps(efforts: [], vision: true, source: "MiniMax 官方文档")
        }
        if m.hasPrefix("deepseek-flash") || m.hasPrefix("deepseek-v4") {
            // DeepSeek 文档：reasoning_effort 可取 low、high、max（medium、xhigh 会被当成 high），默认 high；none 关闭思考
            return ModelCaps(efforts: ["low", "high", "max"], defaultEffort: "high", canDisable: true, vision: m.hasPrefix("deepseek-flash"), maxOutput: 393_216, source: "DeepSeek 官方文档")
        }
        return nil
    }

    /// 从模型列表接口的一条记录里读出能力信息（DeepSeek 等服务商会给出 effort.supported_levels）
    static func parse(_ item: [String: Any], provider: String) -> ModelCaps? {
        guard let e = item["effort"] as? [String: Any], let levels = e["supported_levels"] as? [String] else { return nil }
        let order = levels.filter { $0 != off }.sorted { (scale.firstIndex(of: $0) ?? 99) < (scale.firstIndex(of: $1) ?? 99) }
        let inputs = item["input_modalities"] as? [String]
        var caps = ModelCaps(efforts: order, defaultEffort: e["default_level"] as? String, vision: inputs.map { $0.contains("image") },
                             maxOutput: item["max_output_tokens"] as? Int, source: "\(provider) 的模型列表接口")
        // 接口不列出 none；DeepSeek 文档写明 none 关闭思考
        caps.canDisable = builtin(item["id"] as? String ?? "")?.canDisable ?? false
        return caps
    }

    public func label(_ effort: String) -> String {
        effort == Self.off ? "不思考（最快）" : effort
    }
}

extension AppConfig {
    public static func capsKey(_ provider: String, _ model: String) -> String { provider + "|" + model.lowercased() }

    /// 这个模型支持的思考强度。先看从服务商接口取到的，再看内置的文档摘录；都没有就返回 nil（不确定）
    public func caps(provider: String, model: String) -> ModelCaps? {
        guard !model.isEmpty else { return nil }
        return modelCaps[AppConfig.capsKey(provider, model)] ?? ModelCaps.builtin(model)
    }

    /// 实际要发出的思考强度：模型支持哪些就只发哪些；不确定这个模型支持什么时，不发
    public func effectiveEffort(_ rc: RoleConfig) -> String? {
        guard let e = rc.effort, !e.isEmpty else { return nil }
        guard let c = caps(provider: rc.provider, model: rc.model) else { return nil }
        return c.normalize(e)
    }
}

extension LLMClient {
    /// 取模型列表，同时读出服务商给出的能力信息（目前 DeepSeek 会给）
    public func modelInfo(_ p: Provider, apiKey: String) async throws -> (names: [String], caps: [String: ModelCaps]) {
        let url = p.kind == "anthropic" ? Self.anthropicURL(p.baseURL, "/models?limit=200") : Self.trimSlash(p.baseURL) + "/models"
        var req = try request(url, p, apiKey, body: nil)
        req.timeoutInterval = 30
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(code) else { throw LLMError.http(code, Self.errorText(data)) }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let items = (obj["data"] as? [[String: Any]]) ?? (obj["models"] as? [[String: Any]]) ?? []
            var caps: [String: ModelCaps] = [:]
            var names: [String] = []
            for it in items {
                guard let n = ((it["id"] as? String) ?? (it["name"] as? String))?.replacingOccurrences(of: "models/", with: "") else { continue }
                names.append(n)
                if let c = ModelCaps.parse(it, provider: p.name) { caps[n] = c }
            }
            return (Array(Set(names)).sorted(), caps)
        } catch let e as LLMError { throw e } catch { throw LLMError.network(error.localizedDescription) }
    }
}

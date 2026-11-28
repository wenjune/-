import Foundation
import PaperCore

/// 进程内的模拟模型服务：拦截 URLSession 请求，按路径和模型名返回 OpenAI / Anthropic 格式的流式响应。
final class MockLLM: URLProtocol {
    struct Seen { var path: String; var headers: [String: String]; var body: [String: Any] }
    private static let lock = NSLock()
    private static var _seen: [Seen] = []
    private static var counters: [String: Int] = [:]
    static var quotaExhausted = false

    static var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return _seen }
    static func reset() { lock.lock(); _seen = []; counters = [:]; quotaExhausted = false; lock.unlock() }
    /// 某次请求里最后一条用户消息的文字
    static func userText(_ s: Seen?) -> String {
        let last = (s?.body["messages"] as? [[String: Any]])?.last?["content"]
        return (last as? String) ?? ((last as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
    }

    static func bump(_ k: String) -> Int { lock.lock(); defer { lock.unlock() }; counters[k, default: 0] += 1; return counters[k]! }

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [MockLLM.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { (request.url?.host ?? "").hasSuffix("mock.test") }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    func bodyData() -> Data {
        if let d = request.httpBody { return d }
        guard let s = request.httpBodyStream else { return Data() }
        s.open(); defer { s.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    func respond(_ code: Int, _ type: String, _ chunks: [String]) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        for c in chunks { client?.urlProtocol(self, didLoad: Data(c.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    func json(_ code: Int, _ obj: Any) {
        respond(code, "application/json", [String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!])
    }

    override func startLoading() {
        let path = request.url!.path
        let body = (try? JSONSerialization.jsonObject(with: bodyData()) as? [String: Any]) ?? [:]
        MockLLM.lock.lock()
        MockLLM._seen.append(Seen(path: path, headers: request.allHTTPHeaderFields ?? [:], body: body))
        MockLLM.lock.unlock()

        if path.hasSuffix("/models") { return json(200, ["data": [["id": "mock-strong"], ["id": "mock-fast"]]]) }
        if path.hasSuffix("/token_plan/remains") {
            // 查询额度时模拟"额度刚好重置"
            let end = (Date().timeIntervalSince1970 + 1) * 1000
            let pct = MockLLM.quotaExhausted ? 0 : 62
            MockLLM.quotaExhausted = false
            return json(200, ["base_resp": ["status_code": 0], "model_remains": [[
                "model_name": "MiniMax-M3.1-Flash", "current_interval_remaining_percent": pct, "current_weekly_remaining_percent": 80,
                "end_time": end, "weekly_end_time": end + 86_400_000, "current_interval_status": 1, "current_weekly_status": 1]]])
        }
        let model = body["model"] as? String ?? ""
        if model == "fail500" { return json(500, ["error": ["message": "internal error"]]) }
        if model == "need-mct", body["max_tokens"] != nil {
            return json(400, ["error": ["message": "Unsupported parameter: 'max_tokens'. Use 'max_completion_tokens' instead."]])
        }
        if model == "no-effort", body["reasoning_effort"] != nil || body["output_config"] != nil {
            return json(400, ["error": ["message": "unknown field output_config / reasoning_effort"]])
        }
        if model == "rate-once", MockLLM.bump("rate") == 1 { return json(429, ["error": ["message": "rate limited"]]) }
        if model == "quota-model", MockLLM.quotaExhausted { return json(429, ["error": ["message": "usage limit exceeded"]]) }
        let hasImage = (body["messages"] as? [[String: Any]] ?? []).contains { m in
            (m["content"] as? [[String: Any]] ?? []).contains { ["image", "image_url"].contains($0["type"] as? String ?? "") }
        }
        if model == "no-vision", hasImage { return json(400, ["error": ["message": "image input not supported"]]) }

        let msgs = body["messages"] as? [[String: Any]] ?? []
        let last = msgs.last?["content"]
        let user = (last as? String) ?? ((last as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
        var task = "问答"
        if let r = user.range(of: "<任务", options: .backwards), let e = user[r.upperBound...].firstIndex(of: ">") {
            task = String(user[r.upperBound..<e]).trimmingCharacters(in: CharacterSet(charactersIn: "：: "))
        }
        var text = "<think>先读全文。</think>## 模拟输出\n\n- 模型：`\(model)`\n- 任务：\(task.isEmpty ? "对比" : task)\n"
        text += "- 证据：并行化更好【P2 \"The Transformer allows for significantly more parallelization\"】，编造的引句【P3 \"this sentence was never written by the authors at all\"】，见【P4·图1】。\n"
        if task.contains("速览") { text += "\n## 一句话看懂\n\n只用注意力机制做序列转换【P1】。\n" }
        if task.contains("独立审稿") { text += "\n### 评分\n- Rating：3\n" }
        if model == "cut-model" { text += "未完" }
        let chunks = stride(from: 0, to: text.count, by: 9).map { i -> String in
            let a = text.index(text.startIndex, offsetBy: i), b = text.index(a, offsetBy: 9, limitedBy: text.endIndex) ?? text.endIndex
            return String(text[a..<b])
        }
        func enc(_ obj: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)! }
        var out: [String] = []
        if path.hasSuffix("/messages") {
            out.append("event: message_start\ndata: \(enc(["type": "message_start", "message": ["usage": ["input_tokens": 1000]]]))\n\n")
            out.append("event: content_block_delta\ndata: \(enc(["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "思考中"]]))\n\n")
            for c in chunks { out.append("event: content_block_delta\ndata: \(enc(["type": "content_block_delta", "delta": ["type": "text_delta", "text": c]]))\n\n") }
            out.append("event: message_delta\ndata: \(enc(["type": "message_delta", "delta": ["stop_reason": model == "cut-model" ? "max_tokens" : "end_turn"], "usage": ["output_tokens": 200]]))\n\n")
            out.append("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        } else {
            out.append("data: \(enc(["choices": [["delta": ["reasoning_content": "推理"]]]]))\n\n")
            for c in chunks { out.append("data: \(enc(["choices": [["delta": ["content": c]]]]))\n\n") }
            out.append("data: \(enc(["choices": [["delta": [:] as [String: Any], "finish_reason": model == "cut-model" ? "length" : "stop"]], "usage": ["prompt_tokens": 1000, "completion_tokens": 200]]))\n\n")
            out.append("data: [DONE]\n\n")
        }
        respond(200, "text/event-stream", out)
    }
}

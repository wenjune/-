import Foundation
import PaperCore

extension Checks {
    /// 用你真实的资料库、配置和钥匙串里的 Key 跑一个模块，看实际的耗时、用量和是否被截断
    @MainActor
    static func live(_ mid: String) async {
        let store = Store()
        let eng = Engine(store: store, secrets: KeychainSecrets())
        let lib = store.library()
        guard let pid = lib.order.first(where: { store.hasText($0) }), let m = lib.papers[pid] else { print("资料库里没有带全文的论文"); return }
        let rc = eng.config.role(eng.modules(for: pid).first { $0.id == mid }?.role ?? "strong")
        print("论文：\(m.title)（\(Field.name(eng.field(pid)))）\n模块：\(mid)　模型：\(rc.model)　思考强度：\(rc.effort ?? "默认")　最大输出：\(rc.maxTokens ?? 0)")
        let t0 = Date()
        let run = eng.runModule(pid, mid)
        await run.wait()
        guard run.status == .done, let r = store.moduleResult(pid, mid) else { print("失败：\(run.error)\n\(run.log.joined(separator: "\n"))"); return }
        let st = eng.pages(for: pid)?.stats(CiteParser.extract(r.text).cites)
        print(String(format: "完成：%.0f 秒，输入 %d / 输出 %d token，正文 %d 字，截断：%@，日志：%@", Date().timeIntervalSince(t0), r.meta.usage.input, r.meta.usage.output, r.text.count, r.meta.outputCut == true ? "是" : "否", run.log.joined(separator: " | ")))
        if let st { print("引文 \(st.total) 条：核对到 \(st.exact)，相近 \(st.approx)，未找到 \(st.missing)，仅页码 \(st.pageOnly)") }
        print("—— 开头 ——\n\(r.text.prefix(420))\n—— 结尾 ——\n\(r.text.suffix(160))")
    }
}

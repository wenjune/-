import Foundation
import PaperCore
import PDFKit

extension Checks {
    static func provider(_ kind: String, minimax: Bool = false) -> Provider {
        Provider(id: kind == "anthropic" ? "pa" : "po", name: kind == "anthropic" ? "MockA" : "MockO", kind: kind,
                 baseURL: kind == "anthropic" ? "https://mock.test/anthropic" : "https://mock.test/v1")
    }

    static func llm() async {
        section("模型客户端（进程内模拟服务）")
        let client = LLMClient(session: MockLLM.session())
        client.backoffScale = 0
        let user = [LLMMessage(role: "system", text: "sys"), LLMMessage(role: "user", text: "<任务：测试>hi</任务>")]

        MockLLM.reset()
        var events = 0
        let counter = Counter()
        let r1 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "k1", model: "m", messages: user)) { _ in counter.inc() }
        events = counter.value
        check("OpenAI 兼容：流式文本", r1?.text.hasPrefix("## 模拟输出") == true && r1?.text.contains("<think>") == false, r1?.text ?? "nil")
        check("OpenAI 兼容：思考过程分离（reasoning_content 和 <think>）", r1?.thinking == "推理先读全文。", r1?.thinking ?? "")
        check("OpenAI 兼容：token 用量", r1?.usage == Usage(input: 1000, output: 200))
        check("流式回调多次触发", events > 5, "\(events)")
        check("鉴权头 Bearer", MockLLM.seen.last?.headers["Authorization"] == "Bearer k1")

        MockLLM.reset()
        let r2 = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "k2", model: "m", messages: user, effort: "high"))
        check("Anthropic：流式文本与思考", r2?.text.hasPrefix("## 模拟输出") == true && r2?.thinking == "思考中先读全文。", "\(r2?.thinking ?? "")")
        check("Anthropic：用量", r2?.usage == Usage(input: 1000, output: 200))
        let s2 = MockLLM.seen.last
        check("Anthropic：路径 /v1/messages", s2?.path == "/anthropic/v1/messages", s2?.path ?? "")
        check("Anthropic 兼容服务：x-api-key 和 Bearer 都带", s2?.headers["x-api-key"] == "k2" && s2?.headers["Authorization"] == "Bearer k2")
        check("Anthropic：system 单独传、思考强度放 output_config", (s2?.body["system"] as? String) == "sys" && ((s2?.body["output_config"] as? [String: Any])?["effort"] as? String) == "high")

        MockLLM.reset()
        let r3 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "need-mct", messages: user))
        check("max_tokens 不被接受时自动改用 max_completion_tokens", r3 != nil && MockLLM.seen.count == 2 && MockLLM.seen.last?.body["max_completion_tokens"] != nil)
        MockLLM.reset()
        let r4 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "no-effort", messages: user, effort: "max"))
        check("思考强度不被接受时自动去掉", r4 != nil && MockLLM.seen.last?.body["reasoning_effort"] == nil)
        MockLLM.reset()
        let r5 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "rate-once", messages: user))
        check("429 限流后自动重试成功", r5 != nil && MockLLM.seen.count == 2)
        MockLLM.reset()
        var err = ""
        do { _ = try await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "fail500", messages: user)) } catch { err = error.localizedDescription }
        check("持续 500：重试 4 次后报错", MockLLM.seen.count == 5 && err.contains("500"), "\(MockLLM.seen.count) \(err)")
        let r6 = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "cut-model", messages: user))
        check("识别输出被长度上限截断", r6?.cut == true)
        let r7 = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "", model: "cut-model", messages: user))
        check("Anthropic 协议同样识别截断", r7?.cut == true)

        MockLLM.reset()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        _ = try? await client.stream(LLMRequest(provider: provider("openai"), apiKey: "", model: "m", messages: [LLMMessage(role: "user", text: "看图", images: [png])]))
        let parts = (MockLLM.seen.last?.body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        check("OpenAI 图像输入格式", ((parts?.last?["image_url"] as? [String: Any])?["url"] as? String)?.hasPrefix("data:image/png;base64,") == true)
        _ = try? await client.stream(LLMRequest(provider: provider("anthropic"), apiKey: "", model: "m", messages: [LLMMessage(role: "user", text: "看图", images: [png])]))
        let parts2 = (MockLLM.seen.last?.body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        check("Anthropic 图像输入格式", ((parts2?.first?["source"] as? [String: Any])?["media_type"] as? String) == "image/png")
        let models = try? await client.listModels(provider("openai"), apiKey: "")
        check("获取模型列表", models == ["mock-fast", "mock-strong"])

        check("MiniMax 切换协议时地址自动换后缀",
              Presets.swapProtocol("https://api.minimax.cn/anthropic", to: "openai") == "https://api.minimax.cn/v1"
                  && Presets.swapProtocol("https://api.minimax.io/v1/", to: "anthropic") == "https://api.minimax.io/anthropic"
                  && Presets.swapProtocol("https://api.openai.com/v1", to: "anthropic") == "https://api.openai.com/v1")
        let q = try? PlanQuota.parse(Data(#"{"base_resp":{"status_code":0},"model_remains":[{"model_name":"MiniMax-M3.1-Flash","current_interval_remaining_percent":0,"current_weekly_remaining_percent":40,"end_time":4102444800000,"weekly_end_time":4102531200000},{"model_name":"video-01","current_interval_status":3,"current_weekly_status":3}]}"#.utf8))
        check("解析 MiniMax 订阅额度", q?.items.count == 2 && q?.items[1].notInPlan == true && q?.exhaustedUntil(model: "MiniMax-M3.1-Flash") == Date(timeIntervalSince1970: 4_102_444_800))
        let bad = try? PlanQuota.parse(Data(#"{"base_resp":{"status_code":2049,"status_msg":"invalid api key"}}"#.utf8))
        check("额度接口报错时不当成有效数据", bad == nil)
    }

    @MainActor
    static func engine() async {
        section("带读流程（真实 PDF + 模拟模型）")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-selftest-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(root: dir)
        let client = LLMClient(session: MockLLM.session())
        client.backoffScale = 0
        let eng = Engine(store: store, secrets: MemorySecrets(["po": "key-o", "mm": "sk-cp-test"]), client: client)
        eng.quotaWaitScale = 0.05
        var cfg = AppConfig()
        cfg.providers = [provider("openai"), provider("anthropic"), Provider(id: "mm", name: "MiniMax", kind: "anthropic", baseURL: "https://minimax.mock.test/anthropic")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        cfg.concurrency = 3
        cfg.deepWorkflow = false
        eng.config = cfg

        guard let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) else {
            print("⚠️  跳过：没有 _tmp/fixtures/1706.03762.pdf"); return
        }
        var m = PaperMeta(id: "ax_1706.03762", title: "https://arxiv.org/abs/1706.03762")
        m.url = m.title
        store.upsert([m])
        let info = try? await eng.ingest(m.id, data: pdf, source: "测试")
        check("导入 PDF：页数与章节", info?.nPages == 15 && (info?.sections.count ?? 0) >= 8)
        check("标题是链接时用 PDF 里识别的标题替换", store.meta(m.id)?.title == "Attention Is All You Need", store.meta(m.id)?.title ?? "")

        check("模块定义加载", eng.modules().map(\.id) == ["brief", "core", "method", "review", "realreview"], "\(eng.modules().map(\.id))")
        let waves = Engine_waves(eng)
        check("依赖编排：互不依赖的模块同一批并行，汇总类最后", waves.first?.contains("brief") == true && waves.first?.contains("method") == true && waves.last?.contains("review") == true && waves.count == 2, "\(waves)")
        check("速读模式只需一次调用", eng.pendingModules(m.id, modeID: "quick") == ["brief"])

        MockLLM.reset()
        let run = eng.runPipeline(m.id, modeID: "deep")
        await run.wait()
        check("一键带读完成", run.status == .done, run.error)
        let done = store.doneModules(m.id)
        check("精读模式：速读、方法、证据三步", done.sorted() == ["brief", "core", "method"], "\(done.sorted())")
        let prof = store.moduleResult(m.id, "brief"), meth = store.moduleResult(m.id, "method")
        check("速读和方法都用读论文的模型", prof?.meta.model == "mock-strong" && meth?.meta.model == "mock-strong", "\(prof?.meta.model ?? "") \(meth?.meta.model ?? "")")
        check("思考过程单独保存，不混进正文", meth?.meta.think.contains("推理") == true && meth?.text.contains("<think>") == false)
        MockLLM.reset()
        await eng.runModule(m.id, "review").wait()
        let weakReq = MockLLM.seen.first { MockLLM.userText($0).contains("<任务：评价与启发>") }
        check("评审意见带上了前面的分析", MockLLM.userText(weakReq).contains("前序带读结果") && MockLLM.userText(weakReq).contains("【方法与论证】") && MockLLM.userText(weakReq).contains("【核心思想】"))
        check("一句话总结写入列表摘要", store.readString(m.id, "summary.txt") == "只用注意力机制做序列转换。", store.readString(m.id, "summary.txt"))
        check("再次一键带读不重复生成", eng.pendingModules(m.id, modeID: "deep").isEmpty)

        if let pages = eng.pages(for: m.id), let text = meth?.text {
            let st = pages.stats(CiteParser.extract(text).cites)
            check("引文核验：真引句通过、编造的被标出", st.total >= 3 && st.total % 3 == 0 && st.exact == st.missing && st.exact == st.pageOnly, "\(st)")
        } else { check("引文核验", false) }

        // 多审稿人 + AC
        cfg.reviewStyle = "panel"
        eng.config = cfg
        MockLLM.reset()
        let pr = eng.runModule(m.id, "review")
        await pr.wait()
        let panel = store.moduleResult(m.id, "review")
        check("多审稿人：3 位审稿人 + 主审共 4 次调用", pr.status == .done && MockLLM.seen.count == 4, "\(pr.error) \(MockLLM.seen.count)")
        check("多审稿人：结果包含三份意见和主审汇总", panel?.text.contains("审稿人 A（问题、理论与贡献）") == true && panel?.text.contains("审稿人 C") == true && panel?.text.contains("# 主审汇总") == true && panel?.meta.style == "panel")
        check("主审能看到三位审稿人的意见", MockLLM.userText(MockLLM.seen.last).contains("<三位审稿人的意见>") && MockLLM.userText(MockLLM.seen.last).contains("审稿人 B（方法与研究设计）"))
        cfg.reviewStyle = "single"

        // 真实审稿对照
        store.writeString(m.id, "reviews.md", "Reviewer 1: rating 3 ...")
        check("有真实审稿后，对照模块进入待生成", eng.pendingModules(m.id, modeID: "review").contains("realreview"))

        // 问答与图表
        MockLLM.reset()
        let c1 = eng.chat(m.id, message: "核心方法是什么？", quote: "self-attention")
        await c1.wait()
        check("问答保存到记录", c1.status == .done && store.chat(m.id).count == 2 && store.chat(m.id)[0].content.contains("> self-attention"))
        cfg.roles["chat"] = RoleConfig(provider: "po", model: "no-vision")
        eng.config = cfg
        var region: Data?
        if let doc = PDFDocument(url: store.pdfURL(m.id)), let page = doc.page(at: 2) {
            let box = page.bounds(for: .cropBox)
            region = PDFText.regionPNG(page, rect: CGRect(x: box.minX + 100, y: box.midY, width: 300, height: 200))
        }
        check("框选区域渲染成 PNG", region?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) && (region?.count ?? 0) > 2000, "\(region?.count ?? 0)")
        MockLLM.reset()
        let c2 = eng.chat(m.id, message: "", image: region, page: 3)
        await c2.wait()
        let fig = store.chat(m.id)
        check("图表提问：截图存档并附在问题上", c2.status == .done && fig.count == 4 && fig[2].image?.hasPrefix("figures/") == true && fig[2].page == 3, c2.error)
        check("模型不支持图像时退回纯文字", MockLLM.seen.count == 2 && c2.log.contains { $0.contains("不接受图像") })
        cfg.roles["chat"] = nil
        eng.config = cfg
        check("图表提问带上了该页文字", MockLLM.userText(MockLLM.seen.last).contains("<第 3 页的文字>"))
        // 问答和分析的分工：提问时带上正在看的部分，但不写进记录；按要求改写会带上上一版
        MockLLM.reset()
        let before = store.moduleResult(m.id, "method")?.text ?? ""
        await eng.chat(m.id, message: "这个为什么有效？", viewing: "方法与研究设计").wait()
        check("问答带上正在看的部分，记录里只留问题本身", MockLLM.userText(MockLLM.seen.last).contains("正在看带读里的「方法与研究设计」") && store.chat(m.id).suffix(2).first?.content == "这个为什么有效？")
        check("问答不改动分析", store.moduleResult(m.id, "method")?.text == before && !before.isEmpty)
        MockLLM.reset()
        await eng.runModule(m.id, "method", instruction: "多讲讲位置编码").wait()
        let rev = MockLLM.seen.map { MockLLM.userText($0) }.filter { $0.contains("<任务") }
        check("按要求改写：带上要求和上一版", !rev.isEmpty && rev.allSatisfy { $0.contains("多讲讲位置编码") && $0.contains("<这一部分的上一版分析>") }, "\(rev.count)")

        // 引文自检与修正
        let withBad = store.moduleResult(m.id, "method")?.text ?? ""
        let rw = CiteParser.rewrite("甲【P3 \"old one\"】乙【P4·图1】丙【P5·表2 \"old two\"】", fixes: [0: (2, "new one"), 2: (6, "new two")])
        check("引文改写：只换指定的那几条，保留图表编号", rw == "甲【P2 \"new one\"】乙【P4·图1】丙【P6·表2 \"new two\"】", rw)
        check("模型给不出能核对上的引句时，保持标红", withBad.contains("this sentence was never written") && MockLLM.seen.contains { MockLLM.userText($0).contains("<需要修正的出处>") })
        MockLLM.reset()
        MockLLM.repairFix = true
        let fixRun = eng.runModule(m.id, "method")
        await fixRun.wait()
        MockLLM.repairFix = false
        let fixedText = store.moduleResult(m.id, "method")?.text ?? ""
        let fst = eng.pages(for: m.id)?.stats(CiteParser.extract(fixedText).cites)
        check("引文自检：没核对到的引句对照原文修正后重新核验", fst?.missing == 0 && (fst?.exact ?? 0) >= 2 && !fixedText.contains("this sentence was never written") && fixRun.log.contains { $0.contains("修正了") }, "\(String(describing: fst)) \(fixRun.log)")
        // 问答很长时只带最近 12 条，更早的只留问题
        let savedChat = store.chat(m.id)
        store.saveChat(m.id, (0..<10).flatMap { [ChatMsg(role: "user", content: "第\($0)个问题"), ChatMsg(role: "assistant", content: "第\($0)个回答")] })
        MockLLM.reset()
        await eng.chat(m.id, message: "接着问").wait()
        let longChat = MockLLM.seen.last.map { ($0.body["messages"] as? [[String: Any]] ?? []).compactMap { $0["content"] as? String }.joined(separator: "\n") } ?? ""
        check("问答很长时：最近 12 条带原文，更早的只留问过什么", longChat.contains("<更早的问答>") && longChat.contains("- 第0个问题") && longChat.contains("- 第3个问题") && !longChat.contains("第3个回答") && longChat.contains("第4个回答") && longChat.contains("第9个回答"))
        store.saveChat(m.id, savedChat)

        // 逐点深挖
        let doc = "## 审稿人会怎么看\n\n- **站得住的**：\n  - 点积注意力实现简单【P4 \"dot-product attention is much faster\"】，\n    而且省空间\n  - 并行度高\n- **存疑的**：长序列的代价只做了理论讨论【P6】\n\n## 值不值得精读\n\n必读。"
        let t1 = Dig.find(doc, shown: "点积注意力实现简单⟦C0⟧，而且省空间")
        check("深挖：把显示的文字对回源文件里的那一条（嵌套、折行、带引文）", t1?.line == 3 && t1?.insertAt == 5 && t1?.pad == "    " && t1?.text.contains("【P4") == true && t1?.text.hasSuffix("而且省空间") == true, "\(String(describing: t1))")
        let d1 = Dig.insert(doc, t1, point: "点积", answer: "**依据**　有。\n\n# 判断\n成立。")
        let l1 = d1.components(separatedBy: "\n")
        check("深挖：结果作为引用块插在这一条下面、子列表之前", l1[5] == "" && l1[6] == "    > " + Dig.marker && l1[7] == "    >" && l1[8] == "    > **依据**　有。" && l1[9] == "    >" && l1[10] == "    > 判断" && l1[12] == "" && l1[13] == "  - 并行度高", d1)
        let d2 = Dig.insert(d1, Dig.find(d1, shown: "点积注意力实现简单，而且省空间"), point: "点积", answer: "新的结论")
        check("深挖：再点一次是替换，不是叠加", d2.components(separatedBy: Dig.marker).count == 2 && d2.contains("> 新的结论") && !d2.contains("依据") && d2.contains("  - 并行度高"), d2)
        check("深挖：标签条目和对不上的文字不定位", Dig.find(doc, shown: "完全没有出现过的一句话内容") == nil && Dig.find(doc, shown: "短") == nil)
        check("深挖：对不上位置时追加到文末", Dig.insert(doc, nil, point: "某一条", answer: "结论").hasSuffix("## 逐点深挖\n\n**针对**：某一条\n\n> 结论\n"))
        MockLLM.reset()
        let briefBefore = store.moduleResult(m.id, "brief")?.text ?? ""
        store.saveModule(m.id, "brief", text: doc, meta: ModuleMeta())
        await eng.dig(m.id, "brief", shown: "存疑的：长序列的代价只做了理论讨论⟦C1⟧").wait()
        let digReq = MockLLM.userText(MockLLM.seen.last), dug = store.moduleResult(m.id, "brief")?.text ?? ""
        check("深挖：只带标注页的前后几页，不发全文", MockLLM.seen.count == 1 && digReq.contains("[[P5]]") && digReq.contains("[[P6]]") && digReq.contains("[[P7]]") && !digReq.contains("[[P2]]") && !digReq.contains("<论文全文>"), "\(MockLLM.seen.count)")
        check("深挖：结果写回这一条下面，其余内容不动", dug.contains("【P6】\n\n  > " + Dig.marker) && dug.hasSuffix("## 值不值得精读\n\n必读。") && dug.contains("  - 并行度高"), dug)
        store.saveModule(m.id, "brief", text: briefBefore, meta: store.moduleResult(m.id, "brief")?.meta ?? ModuleMeta())
        // 长论文的深读只带相关章节
        let secs: [[String: Any]] = [("abstract", 800), ("intro", 9000), ("method", 20000), ("experiments", 18000), ("appendix", 30000)].enumerated().map { i, x in
            ["title": x.0, "kind": x.0, "page": i + 1, "text": String(repeating: "字", count: x.1)] }
        let longJSON = try! JSONSerialization.data(withJSONObject: ["nPages": 30, "nChars": 77800, "source": "t", "isPDF": true, "time": 0, "sections": secs])
        let long = try! JSONDecoder().decode(TextInfo.self, from: longJSON)
        let fo = Engine.paperContext(long, focus: ["method"], budget: 200000, focusOnly: true).text
        check("长论文的深读只带相关章节，其余只留开头", Engine.canFocus(long, focus: ["method"]) && !Engine.canFocus(long, focus: ["all"]) && !Engine.canFocus(long, focus: ["related"]) && fo.count < 24000 && fo.count > 21000, "\(fo.count)")
        // 备用模型
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "fail500")
        cfg.roles["backup"] = RoleConfig(provider: "pa", model: "mock-fast")
        eng.config = cfg
        let b = eng.runModule(m.id, "core")
        await b.wait()
        check("主模型失败后自动切到备用模型", b.status == .done && store.moduleResult(m.id, "core")?.meta.model == "mock-fast", b.error)

        // 额度用尽 → 切到备用模型，记住恢复时间；恢复前直接用备用模型；到点后切回
        cfg.roles["strong"] = RoleConfig(provider: "mm", model: "quota-hard")
        cfg.roles["backup"] = RoleConfig(provider: "pa", model: "mock-fast")
        eng.config = cfg
        MockLLM.reset()
        MockLLM.hardQuota = true
        let tq = Date()
        let f1 = eng.runModule(m.id, "core")
        await f1.wait()
        let fb = eng.fallbacks["mm|quota-hard"]
        check("额度用尽：切到备用模型，按额度接口给的时间记下何时切回", f1.status == .done && store.moduleResult(m.id, "core")?.meta.model == "mock-fast" && fb?.backup == "mock-fast"
              && (fb?.until.timeIntervalSinceNow ?? 0) > 3000 && f1.log.contains { $0.contains("切到备用模型") } && Date().timeIntervalSince(tq) < 15, "\(f1.error) \(f1.log)")
        MockLLM.reset()
        await eng.runModule(m.id, "method").wait()
        check("恢复之前不再试主模型，直接用备用模型", !MockLLM.seen.contains { $0.body["model"] as? String == "quota-hard" } && store.moduleResult(m.id, "method")?.meta.model == "mock-fast")
        MockLLM.hardQuota = false
        eng.expireFallbacks()
        MockLLM.reset()
        let f3 = eng.runModule(m.id, "method")
        await f3.wait()
        check("到恢复时间后自动切回主模型", eng.fallbacks.isEmpty && store.moduleResult(m.id, "method")?.meta.model == "quota-hard" && f3.log.contains { $0.contains("切回主模型") }, "\(f3.log)")
        MockLLM.hardQuota = true
        await eng.runModule(m.id, "method").wait()
        eng.recoveryScale = 0
        MockLLM.hardQuota = false
        MockLLM.reset()
        await eng.runModule(m.id, "method").wait()
        check("MiniMax 额度提前恢复时（查额度接口确认）提前切回", eng.fallbacks.isEmpty && store.moduleResult(m.id, "method")?.meta.model == "quota-hard" && MockLLM.seen.contains { $0.path.hasSuffix("/token_plan/remains") })
        eng.recoveryScale = 1

        // MiniMax 订阅额度用尽 → 等重置后继续
        cfg.roles["strong"] = RoleConfig(provider: "mm", model: "quota-model")
        cfg.roles["backup"] = nil
        eng.config = cfg
        MockLLM.reset()
        MockLLM.quotaExhausted = true
        let t0 = Date()
        let qr = eng.runModule(m.id, "method")
        await qr.wait()
        check("MiniMax 额度用尽：查询额度、等待重置、自动继续", qr.status == .done && qr.log.contains { $0.contains("额度已用尽") } && MockLLM.seen.contains { $0.path.hasSuffix("/token_plan/remains") }, "\(qr.error) \(qr.log)")
        check("额度接口用订阅 Key 鉴权", MockLLM.seen.first { $0.path.hasSuffix("/token_plan/remains") }?.headers["Authorization"] == "Bearer sk-cp-test")
        check("额度用尽时不盲目重试（最多 2 次请求后就去查额度）", Date().timeIntervalSince(t0) < 20 && MockLLM.seen.prefix(3).map(\.path).last?.hasSuffix("/token_plan/remains") == true, "\(MockLLM.seen.map(\.path))")

        // 对比、导出、搜索
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        var m2 = PaperMeta(id: "p_second", title: "Second Paper")
        m2.tags = ["测试"]
        store.upsert([m2])
        _ = try? await eng.ingest(m2.id, data: pdf, source: "测试")
        let cmp = eng.compare([m.id, m2.id], question: "谁更好？")
        await cmp.wait()
        check("多篇对比：自动补速读并保存结果", cmp.status == .done && store.compares().count == 1 && store.moduleResult(m2.id, "brief") != nil, cmp.error)
        let md = eng.exportMarkdown(m.id)
        check("导出 Markdown 含各模块和问答", md.contains("# 方法与论证") && md.contains("# 问答记录") && md.hasPrefix("# Attention Is All You Need"))
        store.writeString(m.id, "notes.md", "这里记一下：位置编码很关键")
        let hits = LibrarySearch.search("位置编码", store: store, modules: eng.modules())
        check("全库搜索命中笔记", hits.contains { $0.place == "notes" && $0.paperID == m.id })
        check("全库搜索命中分析内容和标签", !LibrarySearch.search("模拟输出", store: store, modules: eng.modules()).isEmpty && LibrarySearch.search("测试", store: store, modules: eng.modules()).contains { $0.place == "title" })
        let est = eng.estimate([m2.id], modeID: "deep")
        check("批量前估算调用次数和 token", est.calls == 2 && est.inputTokens > 20_000, "\(est)")

        // 取消
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "fail500")
        eng.config = cfg
        client.backoffScale = 1
        let cr = eng.runModule(m2.id, "method")
        try? await Task.sleep(nanoseconds: 300_000_000)
        cr.cancel()
        await cr.wait()
        check("任务可以取消", cr.status == .cancelled, "\(cr.status) \(cr.error)")
        check("任务结束后不再占用活动计数", eng.activeCount == 0 && !eng.isBusy(m2.id))
    }

    static func formats() {
        section("OpenReview 整理、迁移、提示词")
        let notes: [String: Any] = ["notes": [
            ["id": "F1", "forum": "F1", "cdate": 1_000_000, "invitations": ["V/-/Submission"], "signatures": ["V/Submission1/Authors"],
             "content": ["title": ["value": "My Paper"], "venue": ["value": "ICLR 2027 Conference Submission"]]],
            ["id": "R1", "replyto": "F1", "cdate": 2_000_000, "tmdate": 9_000_000, "invitations": ["V/Submission1/-/Official_Review"], "signatures": ["V/Submission1/Reviewer_AbCd"],
             "content": ["rating": ["value": 3], "confidence": ["value": 4], "critical_weaknesses": ["value": "Baselines are weak."], "paper_summary": ["value": "It does X."]]],
            ["id": "R2", "replyto": "F1", "cdate": 2_100_000, "invitations": ["V/Submission1/-/Official_Review"], "signatures": ["V/Submission1/Reviewer_XyZw"],
             "content": ["rating": ["value": "4: Clear accept"], "confidence": ["value": 3]]],
            ["id": "C1", "replyto": "R1", "cdate": 3_000_000, "invitations": ["V/Submission1/-/Official_Comment"], "signatures": ["V/Submission1/Authors"],
             "content": ["comment": ["value": "We added new baselines."]]],
            ["id": "C2", "replyto": "C1", "cdate": 4_000_000, "invitations": ["V/Submission1/-/Official_Comment"], "signatures": ["V/Submission1/Reviewer_AbCd"],
             "content": ["comment": ["value": "Thanks, raising my score."]]],
        ]]
        let r = OpenReviewFormat.format(notesJSON: try! JSONSerialization.data(withJSONObject: notes), forumID: "F1")
        check("OpenReview：标题、评分、审稿数", r?.title == "My Paper" && r?.scores == "3/4" && r?.reviewCount == 2, "\(r?.scores ?? "")")
        let md = r?.markdown ?? ""
        check("OpenReview：审稿人、作者回复、讨论按线索排列", md.contains("## 审稿人 AbCd · 评分 3 · 置信度 4") && md.contains("### 回复 · 作者") && md.contains("#### 回复 · 审稿人 AbCd"), md)
        check("OpenReview：提示审稿意见提交后改过", md.contains("提交后改过"))
        check("OpenReview：回复排在对应审稿意见下面", (md.range(of: "We added new baselines")?.lowerBound ?? md.endIndex) < (md.range(of: "审稿人 XyZw")?.lowerBound ?? md.startIndex))

        // 迁移网页版数据
        let fm = FileManager.default
        let web = fm.temporaryDirectory.appendingPathComponent("paperreader-web-\(UUID().uuidString.prefix(6))")
        let dst = fm.temporaryDirectory.appendingPathComponent("paperreader-mig-\(UUID().uuidString.prefix(6))")
        defer { try? fm.removeItem(at: web); try? fm.removeItem(at: dst) }
        try? fm.createDirectory(at: web.appendingPathComponent("papers/ax_1/analysis"), withIntermediateDirectories: true)
        try? #"{"order":["ax_1"],"papers":{"ax_1":{"id":"ax_1","title":"Old Paper","url":"https://arxiv.org/abs/1","pdf_url":"https://arxiv.org/pdf/1","tags":["a","b"],"extra":{"k":"v"},"added":123}}}"#.write(to: web.appendingPathComponent("papers.json"), atomically: true, encoding: .utf8)
        try? "# 旧分析【P3】".write(to: web.appendingPathComponent("papers/ax_1/analysis/method.md"), atomically: true, encoding: .utf8)
        try? #"{"model":"old-model","provider":"X","usage":{"input":10,"output":5},"chars_in":99,"time":1700000000}"#.write(to: web.appendingPathComponent("papers/ax_1/analysis/method.json"), atomically: true, encoding: .utf8)
        try? #"[{"role":"user","content":"q","ts":1},{"role":"assistant","content":"a","ts":2,"model":"old-model"}]"#.write(to: web.appendingPathComponent("papers/ax_1/chat.json"), atomically: true, encoding: .utf8)
        try? "旧笔记".write(to: web.appendingPathComponent("papers/ax_1/notes.md"), atomically: true, encoding: .utf8)
        try? #"{"read":["method"],"finished":true}"#.write(to: web.appendingPathComponent("papers/ax_1/progress.json"), atomically: true, encoding: .utf8)
        try? #"{"providers":[{"id":"p1","name":"DS","type":"openai","base_url":"https://api.deepseek.com/v1","api_key":"sk-old"}],"roles":{"strong":{"provider":"p1","model":"deepseek-chat"}},"focus":"旧方向"}"#.write(to: web.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let s2 = Store(root: dst)
        let sec = MemorySecrets()
        let rep = Migration.importWebData(from: web, store: s2, secrets: sec)
        check("迁移：论文、分析、服务商数量", rep.papers == 1 && rep.analyses == 1 && rep.providers == 1, "\(rep)")
        check("迁移：元数据", s2.meta("ax_1")?.tags == ["a", "b"] && s2.meta("ax_1")?.pdfURL == "https://arxiv.org/pdf/1" && s2.meta("ax_1")?.extra["k"] == "v")
        check("迁移：分析内容和元信息", s2.moduleResult("ax_1", "method")?.text == "# 旧分析【P3】" && s2.moduleResult("ax_1", "method")?.meta.model == "old-model" && s2.moduleResult("ax_1", "method")?.meta.usage.input == 10)
        check("迁移：问答、笔记、进度", s2.chat("ax_1").count == 2 && s2.readString("ax_1", "notes.md") == "旧笔记" && s2.progress("ax_1").finished)
        check("迁移：服务商配置和 Key", s2.loadConfig().providers.first?.baseURL == "https://api.deepseek.com/v1" && s2.loadConfig().roles["strong"]?.model == "deepseek-chat" && sec.key(for: "p1") == "sk-old" && s2.loadConfig().focus == "旧方向")
        let again = Migration.importWebData(from: web, store: s2, secrets: sec)
        check("重复迁移不会重复导入", again.analyses == 0 && again.providers == 0 && s2.library().order.count == 1)

        // 提示词覆盖
        let pl = PromptLibrary(store: s2)
        check("自带提示词可读", pl.text("_system.md").contains("证据优先") && pl.modules().count == 5)
        let name = "04_method.md"
        // 旧版本整份覆盖的提示词：移到"旧版改动"保存，不再生效
        try? fm.createDirectory(at: s2.userPromptsDir, withIntermediateDirectories: true)
        try? pl.raw(name).replacingOccurrences(of: "title: 方法与论证", with: "title: 旧改动").write(to: s2.userPromptsDir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        let moved = pl.retireOverrides()
        check("旧版整份覆盖的提示词移到旧版改动，不再挡住自带的新版本", moved == [name] && pl.modules().first { $0.id == "method" }?.title == "方法与论证" && fm.fileExists(atPath: s2.userPromptsDir.appendingPathComponent("旧版改动/\(name)").path))

        // 配置向后兼容
        let old = Data(#"{"providers":[],"focus":"x","roles":{"strong":{"provider":"a","model":"b"}}}"#.utf8)
        let cfg = lenientDecode(old, default: AppConfig())
        check("旧版配置缺字段时仍能读取", cfg.focus == "x" && cfg.roles["strong"]?.model == "b" && cfg.maxChars == 160_000 && cfg.modes.count == 3)
    }

    @MainActor
    static func storage() async {
        section("文件管理：归档、释放、取回")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("paperreader-store-\(UUID().uuidString.prefix(8))")
        let arch = fm.temporaryDirectory.appendingPathComponent("paperreader-arch-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: dir); try? fm.removeItem(at: arch) }
        let store = Store(root: dir)
        let eng = Engine(store: store, secrets: MemorySecrets([Engine.webdavSecret: "pw"]), client: LLMClient(session: MockLLM.session()),
                         fetcher: Fetcher(session: MockLLM.session()))
        eng.archiveSession = MockLLM.session()
        guard let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) else { print("⚠️  跳过：没有测试 PDF"); return }
        var a = PaperMeta(id: "ax_1706.03762", title: "https://arxiv.org/abs/1706.03762"), b = PaperMeta(id: "p_manual", title: "Manual: Upload / Test?")
        a.url = a.title
        store.upsert([a, b])
        _ = try? await eng.ingest(a.id, data: pdf, source: "https://arxiv.org/pdf/1706.03762")
        _ = try? await eng.ingest(b.id, data: pdf, source: "手动导入：x.pdf")
        check("文件夹按标题命名", store.paperDir(a.id).lastPathComponent == "Attention Is All You Need [ax_1706.03762]" && store.paperDir(b.id).lastPathComponent == "Manual Upload Test [p_manual]", "\(store.paperDir(a.id).lastPathComponent) | \(store.paperDir(b.id).lastPathComponent)")
        check("arXiv 来源记录带版本号的链接", store.meta(a.id)?.pdfSource == "https://arxiv.org/pdf/1706.03762v7", store.meta(a.id)?.pdfSource ?? "")
        check("记录 PDF 大小和状态", store.meta(a.id)?.pdfBytes == pdf.count && eng.pdfState(a.id) == "local")

        var err = ""
        do { try eng.releasePDF(b.id) } catch { err = error.localizedDescription }
        check("手动导入的唯一副本不允许直接释放", store.hasPDF(b.id) && err.contains("唯一"))
        try? eng.releasePDF(a.id)
        check("释放可重新下载的 PDF", !store.hasPDF(a.id) && eng.pdfState(a.id) == "released")
        let pages = eng.pages(for: a.id)
        check("PDF 不在本地时引文核验照常可用", pages?.check(Citation(page: 2, label: "", quote: "The Transformer allows for significantly more parallelization")).status == .exact)
        check("PDF 不在本地时全文仍可用于带读", store.textInfo(a.id)?.nPages == 15)

        MockLLM.reset()
        MockLLM.files["/pdf/1706.03762v7"] = pdf
        try? await eng.ensurePDF(a.id)
        check("按原始链接重新下载并恢复", store.hasPDF(a.id) && eng.pdfState(a.id) == "local" && MockLLM.seen.last?.path == "/pdf/1706.03762v7", "\(MockLLM.seen.map(\.path))")

        var cfg = eng.config
        cfg.archive.kind = "folder"
        cfg.archive.path = arch.path
        eng.config = cfg
        try? await eng.archivePDF(b.id)
        let name = "Manual Upload Test [p_manual].pdf"
        check("归档到文件夹：本地删除、归档位置有文件", !store.hasPDF(b.id) && eng.pdfState(b.id) == "archived" && fm.fileExists(atPath: arch.appendingPathComponent(name).path))
        try? await eng.ensurePDF(b.id)
        check("从归档文件夹取回", store.hasPDF(b.id) && (try? Data(contentsOf: store.pdfURL(b.id)))?.count == pdf.count)

        cfg.archive.kind = "webdav"
        cfg.archive.url = "https://dav.mock.test/papers"
        cfg.archive.user = "me"
        eng.config = cfg
        MockLLM.reset()
        try? await eng.archivePDF(b.id)
        let put = MockLLM.seen.first { $0.method == "PUT" }
        check("归档到 WebDAV：上传成功后才删除本地", !store.hasPDF(b.id) && MockLLM.files["/papers/\(name)"]?.count == pdf.count, "\(MockLLM.seen.map { $0.method + " " + $0.path })")
        check("WebDAV 用 Basic 鉴权", put?.headers["Authorization"] == "Basic " + Data("me:pw".utf8).base64EncodedString())
        try? await eng.ensurePDF(b.id)
        check("从 WebDAV 取回", store.hasPDF(b.id) && (try? Data(contentsOf: store.pdfURL(b.id)))?.count == pdf.count)
        MockLLM.failPut = true
        err = ""
        do { try await eng.archivePDF(b.id) } catch { err = error.localizedDescription }
        check("上传失败时保留本地副本", store.hasPDF(b.id) && !err.isEmpty, err)
        MockLLM.failPut = false

        // 超过上限：自动处理最久没打开的
        cfg.archive.kind = "none"
        cfg.pdfCapMB = 3
        eng.config = cfg
        store.updateMeta(a.id) { $0.lastOpened = 100 }
        store.updateMeta(b.id) { $0.lastOpened = 200 }
        let r1 = await eng.enforceCap()
        check("没有归档位置：只自动释放 arXiv 来源的，手动导入的保留", r1.released == 1 && !store.hasPDF(a.id) && store.hasPDF(b.id), "\(r1)")
        try? await eng.ensurePDF(a.id)
        cfg.archive.kind = "folder"
        cfg.pdfCapMB = 1
        eng.config = cfg
        let r2 = await eng.enforceCap(keep: [a.id])
        check("有归档位置：超限的自动归档，正在看的那篇不动", r2.archived == 1 && store.hasPDF(a.id) && !store.hasPDF(b.id), "\(r2)")
        let rep = await eng.storageReport()
        check("空间统计", rep.items.count == 2 && rep.count("local") == 1 && rep.count("archived") == 1 && rep.localPDF == pdf.count && rep.other > 50_000, "\(rep.items.map { "\($0.state) \($0.pdfBytes) \($0.otherBytes)" })")

        let moved = fm.temporaryDirectory.appendingPathComponent("paperreader-moved-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: moved) }
        try? Engine.copyLibrary(from: dir, to: moved)
        let s2 = Store(root: moved)
        check("资料库整体搬到新位置后可用", s2.library().order.count == 2 && s2.hasPDF(a.id) && s2.textInfo(b.id) != nil)
    }

    @MainActor
    static func Engine_waves(_ eng: Engine) -> [[String]] {
        let mods = eng.modules()
        return eng.testWaves(mods.map(\.id).filter { $0 != "realreview" })
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func inc() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

extension Checks {
    /// 生成一份演示资料库（真实 PDF + 模拟模型的输出），用来检查界面
    @MainActor
    static func demo(_ path: String) async {
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: dir)
        let store = Store(root: dir)
        let client = LLMClient(session: MockLLM.session())
        let eng = Engine(store: store, secrets: MemorySecrets(), client: client)
        var cfg = AppConfig()
        cfg.providers = [provider("openai")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        store.saveConfig(cfg)
        var a = PaperMeta(id: "ax_1706.03762", title: "Attention Is All You Need")
        a.url = "https://arxiv.org/abs/1706.03762"; a.tags = ["Transformer", "经典"]; a.score = "3/3/4"; a.starred = true
        var b = PaperMeta(id: "or_iC2Y5WF0yT", title: "Vibe Building")
        b.url = "https://openreview.net/forum?id=iC2Y5WF0yT"; b.tags = ["建筑", "Agent"]
        var c = PaperMeta(id: "ax_2308.04079", title: "3D Gaussian Splatting for Real-Time Radiance Field Rendering")
        c.tags = ["3D重建"]
        store.upsert([a, b, c])
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
            _ = try? await eng.ingest(a.id, data: pdf, source: "https://arxiv.org/pdf/1706.03762")
            await eng.runPipeline(a.id, modeID: "deep").wait()
        }
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("2308.04079.pdf")) {
            _ = try? await eng.ingest(c.id, data: pdf, source: "https://arxiv.org/pdf/2308.04079")
            try? eng.releasePDF(c.id)
        }
        let sample = """
        ## 整体框架

        数据流：`输入序列 → Embedding + 位置编码 → N 层编码器 → N 层解码器 → Softmax`【P3·图1 "The Transformer - model architecture"】。

        ## 模块逐个拆解

        ### Scaled Dot-Product Attention
        - **做什么**：对 query 和所有 key 做点积，除以 `√d_k` 后经 softmax 得到权重【P4 "We call our particular attention Scaled Dot-Product Attention"】
        - **为什么这么设计**：点积注意力可以用高度优化的矩阵乘法实现【P4 "dot-product attention is much faster and more space-efficient in practice"】
          - 嵌套要点：缩放是为了避免 softmax 进入梯度极小的区域
        - **审稿人判断**：作者声称完全不需要循环结构【P2 "relying entirely on an attention mechanism to draw global dependencies"】，但这句是模型编的【P5 "our model strictly dominates every recurrent architecture ever proposed"】。

        ## 设计选择与替代方案

        | 设计选择 | 作者方案 | 可能的替代 | 是否有对比实验 |
        |---|---|---|---|
        | 位置编码 | 正弦函数 | 可学习的位置嵌入 | 有【P9·表3】 |
        | 注意力头数 | 8 | 1、4、16、32 | 有，**单头明显变差** |
        | 层数 | 6 | 2、4、8 | 有 |

        ## 方法层面的疑点

        1. 自注意力的复杂度是 `O(n²·d)`，长序列的代价文中只做了理论讨论
        2. 没有分析不同位置编码外推到更长序列的效果

        > 一段话复述：Transformer 用多头自注意力替代循环和卷积，让任意两个位置之间的路径长度变为常数，因而更容易并行，也更容易学到长距离依赖。

        ```python
        attn = softmax(Q @ K.T / sqrt(d_k)) @ V
        ```
        """
        var meta = store.moduleResult(a.id, "method")?.meta ?? ModuleMeta()
        meta.seconds = 41; meta.usage = Usage(input: 18234, output: 2210)
        store.saveModule(a.id, "method", text: sample, meta: meta)
        store.saveModule(a.id, "experiments", text: "### Q1. 为什么点积注意力要除以 √d_k？\n\n> **参考答案**：维度大时点积的数值会变大，softmax 进入梯度极小的区域【P4 \"pushing the softmax function into regions where it has extremely small gradients\"】。\n\n### Q2. 如果去掉位置编码会怎样？\n\n> **参考答案**：模型将无法区分词序。", meta: meta)
        store.writeString(a.id, "notes.md", "位置编码这块值得细看。")
        var p = Progress(); p.read = ["brief"]
        store.saveProgress(a.id, p)
        UserDefaults.standard.set("method", forKey: "tab:ax_1706.03762")
        print("演示资料库：\(dir.path)")
    }
}

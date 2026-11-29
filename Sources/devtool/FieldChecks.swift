import AppKit
import Foundation
import PaperCore
import PDFKit

extension Checks {
    /// 学科版本、知网适配、扫描件识别、发现
    @MainActor
    static func fields() async {
        section("学科版本：计算机科学 / 传播学")
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("paperreader-field-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: dir) }
        let store = Store(root: dir)
        let pl = PromptLibrary(store: store)
        let cs = pl.modules("cs"), comm = pl.modules("comm")
        check("两个版本各 12 个模块，模块编号一致", cs.count == 12 && cs.map(\.id) == comm.map(\.id), "\(comm.map(\.id))")
        check("传播学版的模块名称和内容不同", comm.first { $0.id == "method" }?.title == "研究设计与方法" && comm.first { $0.id == "experiments" }?.body.contains("替代解释") == true)
        check("两个版本的总原则都要求全面视角", pl.text("_system.md", "cs").contains("全面视角") && pl.text("_system.md", "comm").contains("全面视角") && pl.text("_system.md", "comm").contains("传播学"))
        check("通用提示词两个版本共用", pl.text("_chat.md", "comm") == pl.text("_chat.md", "cs") && !pl.text("_screen.md", "cs").isEmpty)
        pl.save("04_method.md", pl.raw("04_method.md", "comm").replacingOccurrences(of: "title: 研究设计与方法", with: "title: 方法"), "comm")
        check("修改传播学版不影响计算机版", pl.modules("comm").first { $0.id == "method" }?.title == "方法" && pl.modules("cs").first { $0.id == "method" }?.title == "方法深读")
        pl.reset("04_method.md", "comm")

        let client = LLMClient(session: MockLLM.session())
        let eng = Engine(store: store, secrets: MemorySecrets(), client: client, fetcher: Fetcher(session: MockLLM.session()))
        var cfg = AppConfig()
        cfg.providers = [provider("openai")]
        cfg.roles["strong"] = RoleConfig(provider: "po", model: "mock-strong")
        eng.config = cfg
        if let pdf = try? Data(contentsOf: fixtures.appendingPathComponent("1706.03762.pdf")) {
            var m = PaperMeta(id: "p_comm", title: "A Communication Paper")
            m.field = "comm"
            store.upsert([m])
            _ = try? await eng.ingest(m.id, data: pdf, source: "测试")
            MockLLM.reset()
            await eng.runModule(m.id, "method").wait()
            let req = MockLLM.seen.first { MockLLM.userText($0).contains("研究设计与方法") }
            let sys = (req?.body["messages"] as? [[String: Any]])?.first?["content"] as? String ?? ""
            check("传播学论文用传播学的提示词", sys.contains("传播学学者") && req != nil)
            check("总原则后面带上读者画像：学科和阅读目的", sys.contains("<读者>") && sys.contains("学科：传播学") && sys.contains("这次读这篇论文的目的：判断值不值得读"))
            store.updateMeta(m.id) { $0.purpose = "use" }
            cfg.focusComm = "平台治理与数字劳动"
            eng.config = cfg
            MockLLM.reset()
            await eng.runModule(m.id, "brief").wait()
            let bsys = (MockLLM.seen.first?.body["messages"] as? [[String: Any]])?.first?["content"] as? String ?? ""
            check("每篇论文可以单独设阅读目的，研究方向按学科区分", bsys.contains("目的：为我的研究所用") && bsys.contains("研究方向：平台治理与数字劳动") && !bsys.contains("3D 生成"))
            check("速读一次调用写完，带学术脉络和按目的的用法", MockLLM.seen.filter { MockLLM.userText($0).contains("<任务：速读>") }.count == 1 && MockLLM.userText(MockLLM.seen.first).contains("## 学术脉络") && MockLLM.userText(MockLLM.seen.first).contains("## 对你有什么用") && MockLLM.userText(MockLLM.seen.first).contains("可以引用的论点或数据") && !MockLLM.userText(MockLLM.seen.first).contains("最该追问作者") && !MockLLM.userText(MockLLM.seen.first).contains("{{purpose}}"))
            cfg.reviewStyle = "panel"
            eng.config = cfg
            await eng.runModule(m.id, "review").wait()
            check("传播学的三位评审人和责任编辑", store.moduleResult(m.id, "review")?.text.contains("审稿人 A（理论与文献对话）") == true && MockLLM.userText(MockLLM.seen.last).contains("编辑决定"))
        }

        section("知网适配")
        let endnote = "%0 Journal Article\n%A 张三\n%A 李四\n%T 平台社会中的算法可见性研究\n%J 新闻与传播研究\n%D 2024\n%K 算法;可见性;平台\n%X 本文基于深度访谈……\n\n%0 Journal Article\n%T 短视频与乡村传播\n%J 国际新闻界\n%D 2023\n"
        let e = CitationImport.parse(endnote, field: "comm")
        check("知网 EndNote 导出：两条题录", e.count == 2 && e[0].title == "平台社会中的算法可见性研究" && e[0].venue == "新闻与传播研究 2024" && e[0].tags == ["算法", "可见性", "平台"] && e[0].extra["作者"] == "张三; 李四" && e[0].field == "comm", "\(e)")
        let refworks = "RT Journal Article\nA1 王五\nT1 健康传播中的恐惧诉求\nJF 新闻大学\nYR 2022\nK1 健康传播;恐惧诉求\nAB 摘要内容\n"
        check("知网 RefWorks 导出", CitationImport.parse(refworks, field: nil).first?.title == "健康传播中的恐惧诉求")
        let gb = "[1]赵六,钱七.社交媒体使用与政治参与[J].现代传播,2021,43(5):12-20.\n[2]孙八.数字劳动研究述评[J].新闻界,2020(3):5-9."
        let g = CitationImport.parse(gb, field: "comm")
        check("GB/T 7714 参考文献格式", g.count == 2 && g[0].title == "社交媒体使用与政治参与" && g[0].venue.hasPrefix("现代传播") && g[0].venue.hasSuffix("2021"), "\(g.map { "\($0.title)|\($0.venue)" })")
        check("能识别粘贴的是题录", CitationImport.looksLikeCitations(endnote) && CitationImport.looksLikeCitations(gb) && !CitationImport.looksLikeCitations("标题,链接\na,b"))
        store.upsert(e)
        check("知网文件名（标题_作者）能对上题录", store.findWithoutText(matching: ["平台社会中的算法可见性研究_张三", "平台社会中的算法可见性研究"]) == e[0].id && store.findWithoutText(matching: ["完全无关的文件名"]) == nil)
        let zotero = "\"Title\",\"Url\",\"Manual Tags\",\"Abstract Note\",\"Publication Title\",\"File Attachments\"\n\"Some Paper\",\"https://doi.org/10.1/x\",\"a; b\",\"abs\",\"New Media & Society\",\"/Users/me/Zotero/storage/AB/x.pdf; /Users/me/snap.html\"\n"
        let z = CSVImport.parse(zotero).first
        check("Zotero 导出的 CSV：标签、摘要、刊物、本地 PDF 路径", z?.tags == ["a", "b"] && z?.note == "abs" && z?.venue == "New Media & Society" && z?.localFile == "/Users/me/Zotero/storage/AB/x.pdf", "\(String(describing: z))")

        let cn = ["摘要:本文研究算法。\n关键词:算法\n一、引言\n平台社会的兴起带来了新的问题。\n二、文献综述与研究假设\n已有研究表明如此。\n三、研究方法\n本研究采用问卷调查法。", "四、研究发现\n结果显示显著。\n五、结论与讨论\n本文认为如此。\n参考文献\n[1] 某某."]
        let kinds = PDFText.splitSections(pages: cn, toc: nil).map(\.kind)
        check("中文章节（一、二、三…）识别和分类", kinds == ["front", "intro", "related", "method", "experiments", "conclusion", "references"], "\(kinds)")
        let cn2 = PDFText.splitSections(pages: ["1 引言\n内容\n2 文献综述\n内容\n3 研究设计\n内容\n4 数据分析\n内容\n5 结语\n内容"], toc: nil).map(\.kind)
        check("中文章节（1 引言、2 文献综述…）", cn2 == ["intro", "related", "method", "experiments", "conclusion"], "\(cn2)")
        let en = PDFText.splitSections(pages: ["Abstract\ntext\nIntroduction\ntext\nLiterature Review\ntext\nMethod\ntext", "Results\ntext\nDiscussion\ntext\nReferences\nrefs"], toc: nil).map(\.kind)
        check("社科期刊没有编号的章节标题", en == ["abstract", "intro", "related", "method", "experiments", "conclusion", "references"], "\(en)")
        let pp = PaperPages(pages: ["本研究发现，算法可见性显著影响创作者的\n内容生产策略，这一影响在头部创作者中更为明显。"])
        check("中文引句：跨行精确匹配", pp.check(Citation(page: 1, label: "", quote: "算法可见性显著影响创作者的内容生产策略")).status == .exact)
        check("中文引句：少量改写判为相近", pp.check(Citation(page: 1, label: "", quote: "算法可见性显著地影响了创作者的内容生产策略，这一影响在头部创作者中明显")).status == .approx)
        check("中文引句：编造的判为未找到", pp.check(Citation(page: 1, label: "", quote: "平台治理政策对普通用户的隐私保护起到了决定性作用")).status == .missing)

        // 扫描件：把一段中英文画成图片做成没有文字层的 PDF，再走识别
        let img = NSImage(size: NSSize(width: 1200, height: 700))
        img.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 1200, height: 700).fill()
        let text = "社交媒体使用与政治参与\n本研究采用问卷调查法，共回收有效问卷 1024 份。\nThis study examines political participation."
        (text as NSString).draw(in: NSRect(x: 60, y: 80, width: 1080, height: 540), withAttributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
        img.unlockFocus()
        let doc = PDFDocument()
        if let page = PDFPage(image: img) { doc.insert(page, at: 0) }
        let ocr = PDFText.ocr(doc: doc).first ?? ""
        check("扫描件文字识别（中英文）", ocr.contains("问卷调查法") && ocr.contains("1024") && ocr.lowercased().contains("political participation"), ocr)
        check("扫描件没有文字层", (doc.page(at: 0)?.string ?? "").count < 5)

        section("按要求找论文")
        Finder.openAlexBase = "https://oa.mock.test"
        Finder.retryScale = 0.01
        defer { Finder.openAlexBase = "https://api.openalex.org" }
        let fq = try? await Finder.run(FindQuery(source: "openalex", q: "algorithmic visibility"), apiKey: "", session: MockLLM.session())
        check("OpenAlex 结果解析：摘要还原、作者、刊物、被引、开放获取链接", fq?.count == 2 && fq?[0].abstract == "Platform creators negotiate visibility." && fq?[0].authors == "Author 1, Author 2, Author 3, Author 4, Author 5 等" && fq?[0].venue == "New Media & Society 2024" && fq?[0].cited == 120 && fq?[0].pdfURL == "https://journals.example/a.pdf" && fq?[0].url == "https://doi.org/10.1/a", "\(String(describing: fq?.first))")
        check("OpenAlex 里的 arXiv 预印本换成 arXiv 的编号和 PDF", fq?[1].id == "ax_2401.01234" && fq?[1].pdfURL == "https://arxiv.org/pdf/2401.01234" && fq?[1].url == "https://arxiv.org/abs/2401.01234" && fq?[1].title == "A Preprint on Urban Gaussians", "\(String(describing: fq?.last))")
        var blocked = "", quota = ""
        do { _ = try await Finder.run(FindQuery(source: "openalex", q: "blocked"), apiKey: "", session: MockLLM.session()) } catch { blocked = error.localizedDescription }
        do { _ = try await Finder.run(FindQuery(source: "openalex", q: "quota"), apiKey: "", session: MockLLM.session()) } catch { quota = error.localizedDescription }
        check("被拦截返回网页、额度用完时给出明确的错误，而不是当成没有结果", blocked.contains("不是预期的数据") && quota.contains("额度用完") && MockLLM.seen.filter { $0.path == "/works" }.count >= 2, blocked + " / " + quota)
        let pp1 = Finder.parsePlan("x {\"understanding\": \"u\", \"criteria\": [\"c1\", \" \"], \"queries\": [{\"source\": \"arxiv\", \"q\": \"all:nerf\", \"cat\": \"cs.CV\", \"year_from\": 2023}, {\"q\": \"\"}], \"cnki\": \"\"} y")
        check("解析检索计划（容忍多余文字，丢掉空的和不认识的检索源）", pp1?.queries.count == 1 && pp1?.queries[0].cat == "cs.CV" && pp1?.queries[0].yearFrom == 2023 && pp1?.criteria == ["c1"] && Finder.parsePlan("没有 JSON") == nil)
        check("没有模型时直接用原话检索", Finder.fallbackPlan("urban gaussian splatting", field: "cs").queries.map(\.source) == ["openalex", "arxiv"] && Finder.fallbackPlan("算法可见性", field: "comm").queries.count == 1)
        var gotPlan: FindPlan?, gotItems: [FeedItem] = []
        MockLLM.reset()
        let fr = eng.find("近三年研究算法可见性怎样影响创作者的论文", field: "comm", onPlan: { gotPlan = $0 }, onItems: { gotItems = $0 })
        await fr.wait()
        check("找论文：模型拟定检索式和入选标准，给出知网检索式", fr.status == .done && gotPlan?.understanding == "找研究算法可见性的论文" && gotPlan?.queries.count == 2 && gotPlan?.queries[0].yearFrom == 2022 && gotPlan?.queries[0].sort == "cited" && gotPlan?.cnki.hasPrefix("SU=(") == true, "\(fr.error) \(String(describing: gotPlan))")
        check("找论文：每条检索式记录命中数，结果合并去重", gotPlan?.queries.map(\.hits) == [2, 2] && gotItems.count == 3 && gotItems.filter { $0.title.lowercased().hasPrefix("algorithmic") }.count == 1, "\(gotItems.map(\.title))")
        check("找论文：按入选标准打分并排序，带上理由", gotItems.map(\.score) == [5, 4, 1] && gotItems.first?.title == "Closed access paper" && gotItems.first?.reason == "理由2" && gotItems.dropFirst().first?.pdfURL == "https://journals.example/a.pdf", "\(gotItems.map { "\($0.score ?? -1) \($0.title)" })")
        let screenReq = MockLLM.seen.last.map { (($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? ($0.body["system"] as? String) ?? "" } ?? ""
        check("找论文：筛选时带上这次的要求和入选标准", screenReq.contains("研究者这次要找的论文：近三年研究算法可见性") && screenReq.contains("- 研究对象是创作者") && screenReq.contains("传播学研究者"))
        var edited = gotPlan ?? FindPlan()
        edited.queries = [FindQuery(source: "openalex", q: "second only")]
        MockLLM.reset()
        await eng.find("同上", field: "comm", plan: edited, onPlan: { gotPlan = $0 }, onItems: { gotItems = $0 }).wait()
        check("找论文：改了检索式重来时不再让模型重拟", gotItems.count == 2 && !MockLLM.seen.contains { ($0.body["system"] as? String ?? "").contains("检索计划") || ((($0.body["messages"] as? [[String: Any]])?.first?["content"] as? String) ?? "").contains("检索计划") })
        let added = eng.addFeedItems(Array(gotItems.prefix(1)), field: "comm").first ?? ""
        check("找到的论文加入资料库：学科、被引", store.meta(added)?.field == "comm" && store.meta(added)?.extra["被引"] != nil, "\(String(describing: store.meta(added)?.extra))")

        section("发现：arXiv 与顶会")
        let xml = "<feed><entry><id>http://arxiv.org/abs/2611.01234v2</id><published>2026-11-25T18:59:59Z</published><title>A  Great\n 3D Paper</title><summary>We do &amp; show.</summary><author><name>A One</name></author><author><name>B Two</name></author><arxiv:comment>Accepted to CVPR 2027</arxiv:comment><link title=\"pdf\" href=\"http://arxiv.org/pdf/2611.01234v2\"/></entry><entry><id>http://arxiv.org/abs/2611.00001v1</id><published>2026-11-24T10:00:00Z</published><title>Other</title><summary>Text about language.</summary><author><name>C</name></author></entry></feed>"
        let items = Discover.parseArxiv(xml)
        check("解析 arXiv 列表", items.count == 2 && items[0].id == "ax_2611.01234" && items[0].title == "A Great 3D Paper" && items[0].abstract == "We do & show." && items[0].authors == "A One, B Two" && items[0].date == "2026-11-25" && items[0].pdfURL == "https://arxiv.org/pdf/2611.01234" && items[0].venue.contains("CVPR"), "\(items)")
        let cvf = "<dl><dt class=\"ptitle\"><br><a href=\"/content/CVPR2025/html/Xiao_Title_CVPR_2025_paper.html\">Deterministic Image Translation</a></dt><dd><form><input type=\"hidden\" name=\"query_author\" value=\"Bohan Xiao\"></form></dd><dd>[<a href=\"/content/CVPR2025/papers/Xiao_Title_CVPR_2025_paper.pdf\">pdf</a>]</dd></dl>"
        let c = Discover.parseCVF(cvf, conf: "CVPR", year: 2025)
        check("解析 CVF 录用列表", c.count == 1 && c[0].title == "Deterministic Image Translation" && c[0].pdfURL == "https://openaccess.thecvf.com/content/CVPR2025/papers/Xiao_Title_CVPR_2025_paper.pdf" && c[0].authors == "Bohan Xiao" && c[0].venue == "CVPR 2025", "\(c)")
        check("本地关键词筛选", Discover.filter(items, keywords: "3d, urban").count == 1 && Discover.filter(items, keywords: "").count == 2)
        let parsed = Engine.parseScreen("好的，结果如下：\n```json\n[{\"i\": 0, \"score\": 5, \"summary\": \"做了 3D 生成\", \"reason\": \"直接相关\"}, {\"i\": \"1\", \"score\": 9, \"summary\": \"NLP\", \"reason\": \"无关\"}]\n```")
        check("解析模型的筛选结果（容忍多余文字，分数限制在 0–5）", parsed.count == 2 && parsed[0].1 == 5 && parsed[1].0 == 1 && parsed[1].1 == 5 && parsed[0].2 == "做了 3D 生成", "\(parsed)")
        var scored = items
        scored[0].score = 5; scored[0].summary = "做了 3D 生成"
        let ids = eng.addFeedItems([scored[0]])
        check("加入资料库：带上总结、来源和相关度", ids == ["ax_2611.01234"] && store.meta(ids[0])?.note == "做了 3D 生成" && store.meta(ids[0])?.field == "cs" && store.meta(ids[0])?.extra["筛选相关度"] == "5/5" && store.meta(ids[0])?.pdfURL == "https://arxiv.org/pdf/2611.01234")
        check("简报导出", Discover.digest(scored, title: "今日简报").contains("相关度：5/5") && Discover.digest(scored, title: "今日简报").contains("未评"))
        eng.saveFeed("t", scored)
        check("发现结果缓存到资料库", eng.loadFeed("t").first?.score == 5)
    }
}

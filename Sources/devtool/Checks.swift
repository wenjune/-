import Foundation
import PaperCore
import PDFKit

enum Checks {
    static var pass = 0, fail = 0

    static func check(_ label: String, _ cond: Bool, _ detail: @autoclosure () -> String = "") {
        if cond { pass += 1; print("✅  \(label)") } else { fail += 1; print("❌  \(label)  \(detail())") }
    }

    static func section(_ name: String) { print("\n── \(name) ──") }

    static let fixtures = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("_tmp/fixtures")

    static func printSections(_ path: String) {
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { print("打不开 \(path)"); return }
        let ex = PDFText.extract(doc: doc)
        let info = PDFText.build(pages: ex.pages, toc: ex.toc, source: path, isPDF: true)
        print("== \(path)\n   标题: \(ex.title ?? "-")  页数: \(info.nPages)  字符: \(info.nChars)  目录: \(ex.toc?.count ?? 0)")
        for s in info.sections {
            print("   \(s.kind.padding(toLength: 11, withPad: " ", startingAt: 0)) P\(s.page)  \(String(s.text.count).padding(toLength: 6, withPad: " ", startingAt: 0)) \(s.title.prefix(60))")
        }
    }

    static func runAll() async {
        csv()
        citations()
        pdf()
        await llm()
        await engine()
        await storage()
        await fields()
        formats()
        print("\n\(fail == 0 ? "✅ 全部通过" : "❌ 有失败")：\(pass) 通过，\(fail) 失败")
        exit(fail == 0 ? 0 : 1)
    }

    static func csv() {
        section("CSV 导入")
        let text = "\u{FEFF}标题,链接,标签,备注,当前均分\n\"A, B: \"\"quoted\"\" title\",https://arxiv.org/abs/2308.04079v2,3D重建;经典,\"多行\n备注\",3.33\nVibe Building,https://openreview.net/forum?id=iC2Y5WF0yT,建筑/Agent,,\n,,,,\n"
        let rows = CSVImport.parse(text)
        check("解析出 2 篇", rows.count == 2, "\(rows.count)")
        check("引号和逗号", rows.first?.title == "A, B: \"quoted\" title", rows.first?.title ?? "")
        check("arXiv id 与 PDF 链接", rows.first?.id == "ax_2308.04079" && rows.first?.pdfURL == "https://arxiv.org/pdf/2308.04079v2", "\(rows.first?.id ?? "") \(rows.first?.pdfURL ?? "")")
        check("标签拆分", rows.first?.tags == ["3D重建", "经典"] && rows.last?.tags == ["建筑", "Agent"])
        check("引号内换行", rows.first?.note == "多行\n备注")
        check("未识别的列保留", rows.first?.extra["当前均分"] == "3.33")
        check("OpenReview id", rows.last?.id == "or_iC2Y5WF0yT" && rows.last?.pdfURL == "https://openreview.net/pdf?id=iC2Y5WF0yT")
        let noHeader = CSVImport.parse("Some Paper Title\thttps://example.com/a.pdf\n")
        check("无表头 + 制表符", noHeader.count == 1 && noHeader[0].url == "https://example.com/a.pdf" && noHeader[0].pdfURL == "https://example.com/a.pdf")
        let links = CSVImport.parseLinks("https://arxiv.org/abs/2412.01506\nhttps://openreview.net/forum?id=abc123  My Title\n随便一行")
        check("链接列表", links.count == 2 && links[0].id == "ax_2412.01506" && links[1].title == "My Title")
        check("同标题得到相同 id", CSVImport.paperID(title: "Hello,  World!", url: "") == CSVImport.paperID(title: "hello world", url: ""))
    }

    static func citations() {
        section("引文解析与核验")
        let md = "方法用了自适应密度控制【P4 \"we adaptively control the number of Gaussians\"】，结果见【P7·表1 \"PSNR\"】和【P9】。\n| a | b |\n|---|---|\n| x【P2 “curly quote text here”】 | y |"
        let (out, cites) = CiteParser.extract(md)
        check("提取 4 条", cites.count == 4, "\(cites.count)")
        check("占位符替换", out.contains("⟦C0⟧") && out.contains("⟦C3⟧") && !out.contains("【"))
        check("页码、标签、引句", cites[1].page == 7 && cites[1].label == "表1" && cites[1].quote == "PSNR", "\(cites[1])")
        check("弯引号", cites[3].quote == "curly quote text here", cites[3].quote)
        check("无引句", cites[2].quote.isEmpty && cites[2].page == 9)

        let pages = PaperPages(pages: [
            "Title of the paper\nAbstract. We present a method.",
            "We adaptively con-\ntrol the number of Gaussians and their density over unit volume, allowing us to go from\nan initial sparse set to a denser set. The ﬁnal result is “high-quality” rendering.",
            "Table 1: PSNR and SSIM scores on Mip-NeRF360.",
        ])
        let a = pages.check(Citation(page: 2, label: "", quote: "we adaptively control the number of Gaussians"))
        check("跨行断词仍能精确匹配", a.status == .exact && a.page == 2, "\(a)")
        if let r = a.range {
            let got = (pages.raw[1] as NSString).substring(with: r)
            check("高亮范围对应原文", got.hasPrefix("We adaptively con-") && got.hasSuffix("Gaussians"), got)
        } else { check("高亮范围对应原文", false) }
        let b = pages.check(Citation(page: 1, label: "", quote: "The final result is \"high-quality\" rendering"))
        check("连字 ﬁ、引号差异；页码标错时自动纠正", b.status == .exact && b.page == 2, "\(b)")
        let c = pages.check(Citation(page: 2, label: "", quote: "adaptively control the number of Gaussians ... from an initial sparse set"))
        check("省略号分段匹配", c.status == .exact, "\(c)")
        let d = pages.check(Citation(page: 2, label: "", quote: "we adaptively control the total number of Gaussians and density over unit volume"))
        check("少量改写 → 近似", d.status == .approx, "\(d)")
        let e = pages.check(Citation(page: 2, label: "", quote: "our method achieves state-of-the-art results on all benchmarks"))
        check("编造的引句 → 未找到", e.status == .missing, "\(e)")
        check("只有页码", pages.check(Citation(page: 3, label: "表1", quote: "")).status == .pageOnly)
        check("页码越界", pages.check(Citation(page: 30, label: "", quote: "")).status == .badPage)
        let numbers = PaperPages(pages: ["The measured difference was −2.5% under the same conditions."])
        let right = Citation(page: 1, label: "", quote: "The measured difference was -2.5% under the same conditions.")
        let wrong = Citation(page: 1, label: "", quote: "The measured difference was +2.5% under the same conditions.")
        check("引文保留符号、单位和小数点", numbers.check(right).status == .exact && numbers.check(wrong).status != .exact &&
              numbers.check(Citation(page: 1, label: "", quote: "The measured difference was -25 under the same conditions.")).status != .exact)
        let st = pages.stats([Citation(page: 2, label: "", quote: "we adaptively control the number of Gaussians"), Citation(page: 2, label: "", quote: "completely invented sentence that is not there")])
        check("统计", st.total == 2 && st.exact == 1 && st.missing == 1)
    }

    static func pdf() {
        section("PDF 文本与章节识别（需要 _tmp/fixtures 下的测试 PDF）")
        let expect: [(String, [String], String)] = [
            ("1706.03762", ["intro", "related", "method", "experiments", "conclusion", "references"], "Attention Is All You Need"),
            ("2308.04079", ["intro", "related", "method", "experiments", "conclusion", "references", "appendix"], "3D Gaussian Splatting"),
            ("2412.01506", ["intro", "related", "method", "experiments", "conclusion", "references", "appendix"], "Structured 3D Latents"),
            ("2312.14132", ["intro", "related", "method", "experiments", "conclusion", "references"], "DUSt3R"),
            ("2610.08156", ["intro", "method", "experiments", "conclusion", "references"], "Vibe Building"),
        ]
        for (name, kinds, title) in expect {
            let url = fixtures.appendingPathComponent("\(name).pdf")
            guard let doc = PDFDocument(url: url) else { print("⚠️  跳过 \(name)：没有测试文件"); continue }
            let ex = PDFText.extract(doc: doc)
            let info = PDFText.build(pages: ex.pages, toc: ex.toc, source: name, isPDF: true)
            let got = Set(info.sections.map(\.kind))
            check("\(name) 章节类型齐全", kinds.allSatisfy(got.contains), "缺 \(kinds.filter { !got.contains($0) })，实际 \(info.sections.map { "\($0.kind):\($0.title.prefix(20))" })")
            check("\(name) 标题识别", (ex.title ?? "").lowercased().contains(title.lowercased()), ex.title ?? "nil")
            // 引文核验要能在 PDFKit 的原始页面文本上定位
            let pp = PaperPages(pages: (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" })
            if name == "1706.03762" {
                let r = pp.check(Citation(page: 2, label: "", quote: "The Transformer allows for significantly more parallelization"))
                check("真实 PDF 上核验引句", r.status == .exact && r.page == 2, "\(r)")
                if let range = r.range, let page = doc.page(at: r.page - 1), let sel = page.selection(for: range) {
                    check("能换算成 PDF 选区", (sel.string ?? "").contains("parallelization"), sel.string ?? "")
                } else { check("能换算成 PDF 选区", false) }
            }
        }
    }
}

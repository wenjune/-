import AppKit
import PaperCore
import PDFKit
import SwiftUI

/// 在 PDF 上拖出一个矩形（框选图表提问时盖在 PDFView 上）
final class RegionOverlay: NSView {
    var onDone: ((CGRect) -> Void)?
    private var start: CGPoint?
    private var rect: CGRect = .zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func mouseDown(with e: NSEvent) { start = convert(e.locationInWindow, from: nil); rect = .zero }

    override func mouseDragged(with e: NSEvent) {
        guard let s = start else { return }
        let p = convert(e.locationInWindow, from: nil)
        rect = CGRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y))
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        let r = rect
        start = nil
        rect = .zero
        needsDisplay = true
        if r.width > 12, r.height > 12 { onDone?(r) }
    }

    override func draw(_ dirty: NSRect) {
        NSColor.black.withAlphaComponent(0.06).setFill()
        bounds.fill()
        guard rect.width > 0 else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        rect.fill()
        NSColor.controlAccentColor.setStroke()
        let p = NSBezierPath(rect: rect)
        p.lineWidth = 1.5
        p.stroke()
    }
}

final class ReaderPDFView: PDFView {
    var onAction: ((String, String, Int) -> Void)?

    var selectionInfo: (text: String, page: Int)? {
        guard let sel = currentSelection, let s = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), s.count > 1,
              let page = sel.pages.first, let doc = document else { return nil }
        return (s, doc.index(for: page) + 1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard selectionInfo != nil else { return menu }
        for (i, (title, key)) in [("追问选中内容", "ask"), ("解释这段话", "explain"), ("翻译成中文", "translate"), ("摘录到笔记", "excerpt"), ("高亮", "highlight")].enumerated() {
            let item = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            menu.insertItem(item, at: i)
        }
        menu.insertItem(.separator(), at: 5)
        return menu
    }

    @objc func fire(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String, let s = selectionInfo else { return }
        onAction?(key, s.text, s.page)
    }
}

struct PDFKitView: NSViewRepresentable {
    let url: URL
    var target: CiteTarget?
    var regionMode: Bool
    var findText: String
    var findToken: Int
    var onAction: (String, String, Int) -> Void
    var onRegion: (Data, Int) -> Void
    var onEdited: () -> Void
    var onFound: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReaderPDFView {
        let v = ReaderPDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.backgroundColor = .underPageBackgroundColor
        context.coordinator.view = v
        return v
    }

    func updateNSView(_ v: ReaderPDFView, context: Context) {
        let c = context.coordinator
        c.parent = self
        v.onAction = { [weak c] key, text, page in c?.action(key, text, page) }
        if c.url != url {
            c.url = url
            // 换论文时先放掉上一份文档，再加载新的
            v.document = nil
            v.document = PDFDocument(url: url)
            c.lastTarget = nil
            c.matches = []
        }
        if let t = target, c.lastTarget != t.id { c.lastTarget = t.id; c.jump(t) }
        if regionMode != (c.overlay != nil) { c.setOverlay(regionMode) }
        if c.findToken != findToken { c.findToken = findToken; c.find(findText) }
    }

    final class Coordinator {
        var parent: PDFKitView?
        weak var view: ReaderPDFView?
        var url: URL?
        var lastTarget: UUID?
        var overlay: RegionOverlay?
        var findToken = 0
        var matches: [PDFSelection] = []
        var matchIndex = 0
        var lastFind = ""

        func jump(_ t: CiteTarget) {
            guard let v = view, let doc = v.document, let page = doc.page(at: min(max(t.page, 1), doc.pageCount) - 1) else { return }
            if let r = t.range, let sel = page.selection(for: r) {
                sel.color = NSColor.systemYellow.withAlphaComponent(0.55)
                v.highlightedSelections = [sel]
                v.go(to: sel)
                // 让高亮的句子落在视野中间而不是贴着顶边
                let b = sel.bounds(for: page)
                v.go(to: CGRect(x: b.minX, y: b.minY - 140, width: b.width, height: b.height + 280), on: page)
            } else {
                v.highlightedSelections = nil
                v.go(to: page)
            }
        }

        func setOverlay(_ on: Bool) {
            guard let v = view else { return }
            overlay?.removeFromSuperview()
            overlay = nil
            guard on else { return }
            let o = RegionOverlay(frame: v.bounds)
            o.autoresizingMask = [.width, .height]
            o.onDone = { [weak self] rect in self?.capture(rect) }
            v.addSubview(o)
            overlay = o
        }

        func capture(_ rect: CGRect) {
            guard let v = view, let o = overlay, let doc = v.document else { return }
            let inView = v.convert(rect, from: o)
            guard let page = v.page(for: CGPoint(x: inView.midX, y: inView.midY), nearest: true) else { return }
            let pr = v.convert(inView, to: page)
            guard let png = PDFText.regionPNG(page, rect: pr) else { return }
            parent?.onRegion(png, doc.index(for: page) + 1)
        }

        func action(_ key: String, _ text: String, _ page: Int) {
            if key == "highlight", let v = view, let sel = v.currentSelection, let doc = v.document, let url {
                for line in sel.selectionsByLine() {
                    guard let p = line.pages.first else { continue }
                    let a = PDFAnnotation(bounds: line.bounds(for: p), forType: .highlight, withProperties: nil)
                    a.color = NSColor.systemYellow.withAlphaComponent(0.5)
                    p.addAnnotation(a)
                }
                v.clearSelection()
                if doc.write(to: url) { parent?.onEdited() }
                return
            }
            parent?.onAction(key, text, page)
        }

        func find(_ text: String) {
            guard let v = view, let doc = v.document else { return }
            let q = text.trimmingCharacters(in: .whitespaces)
            if q.isEmpty { matches = []; v.highlightedSelections = nil; parent?.onFound(0); return }
            if q != lastFind {
                lastFind = q
                matches = doc.findString(q, withOptions: [.caseInsensitive])
                matchIndex = 0
            } else if !matches.isEmpty {
                matchIndex = (matchIndex + 1) % matches.count
            }
            parent?.onFound(matches.count)
            guard !matches.isEmpty else { return }
            let sel = matches[matchIndex]
            sel.color = NSColor.systemYellow.withAlphaComponent(0.6)
            v.highlightedSelections = [sel]
            v.go(to: sel)
        }
    }
}

/// 右侧的原文面板：PDF 阅读、查找、框选图表提问。PDF 不在本地时自动取回。
struct PDFPane: View {
    @EnvironmentObject var state: AppState
    @State private var find = ""
    @State private var findToken = 0
    @State private var found = -1
    @State private var region: (data: Data, page: Int)?
    @State private var question = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("在原文中查找", text: $find)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    .onSubmit { findToken += 1 }
                if found >= 0, !find.isEmpty { Text(found == 0 ? "没有找到" : "\(found) 处").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Toggle(isOn: $state.regionMode) { Label("框选提问", systemImage: "rectangle.dashed") }
                    .toggleStyle(.button).help("在页面上拖出一块区域（图、表、公式），让模型讲解")
                Button { state.showPDF = false } label: { Image(systemName: "sidebar.right") }.help("收起原文")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            content
        }
        .sheet(isPresented: Binding(get: { region != nil }, set: { if !$0 { region = nil } })) { regionSheet }
    }

    @ViewBuilder var content: some View {
        if let pid = state.currentID, let d = state.detail {
            if !d.isPDF {
                hint("这篇论文导入的是文本文件，没有 PDF 可以显示。", icon: "doc.plaintext")
            } else if state.pdfSuspended {
                hint("为了节省内存，原文已暂时卸载，回到窗口后自动恢复。", icon: "moon.zzz")
            } else if state.store.hasPDF(pid) {
                PDFKitView(url: state.store.pdfURL(pid), target: state.citeTarget, regionMode: state.regionMode, findText: find, findToken: findToken,
                           onAction: handle, onRegion: { data, page in region = (data, page); question = ""; state.regionMode = false },
                           onEdited: { state.store.updateMeta(pid) { $0.pdfEdited = true } }, onFound: { found = $0 })
                    .id(pid)
            } else if let run = state.engine.activeRun(pid, "pdf") {
                RunStatusView(run: run, title: "正在取回 PDF…")
            } else {
                VStack(spacing: 10) {
                    hint(d.pdfState == "archived" ? "PDF 已归档到云端。" : d.pdfState == "released" ? "PDF 已从本地释放，可以重新下载。" : "本地没有这篇论文的 PDF。", icon: "icloud.and.arrow.down")
                    Button("取回 PDF") { state.ensurePDFForViewing() }
                }
            }
        } else { Spacer() }
    }

    func hint(_ s: String, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(.secondary)
            Text(s).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func handle(_ key: String, _ text: String, _ page: Int) {
        switch key {
        case "ask": state.ask(text)
        case "explain": state.quote = text; state.setTab("chat"); state.sendChat("用通俗的话解释这段内容（原文第 \(page) 页），并说明它在论文里的作用。")
        case "translate": state.quote = text; state.setTab("chat"); state.sendChat("把这段话准确地翻译成中文，术语保留英文原词，再用一句话说明要点。")
        case "excerpt": state.excerpt(text, page: page)
        default: break
        }
    }

    var regionSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("讲解框选的区域（第 \(region?.page ?? 0) 页）").font(.headline)
            if let d = region?.data, let img = NSImage(data: d) {
                Image(nsImage: img).resizable().scaledToFit().frame(maxWidth: 520, maxHeight: 300)
                    .border(Color.secondary.opacity(0.3))
            }
            TextField("想问什么？留空则完整讲解这张图、表或公式", text: $question, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
            Text("需要支持图像输入的模型。可以在设置的「多模态模型」里单独指定。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { region = nil }.keyboardShortcut(.cancelAction)
                Button("讲解") {
                    if let r = region { state.askRegion(image: r.data, page: r.page, question: question) }
                    region = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 560)
    }
}

/// 显示一个进行中任务的状态和日志
struct RunStatusView: View {
    @ObservedObject var run: LiveRun
    var title: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(title).foregroundStyle(.secondary)
            if !run.log.isEmpty {
                Text(run.log.suffix(4).joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button("取消") { run.cancel() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding()
    }
}

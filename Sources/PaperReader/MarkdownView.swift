import AppKit
import PaperCore
import SwiftUI

/// 点击引文标签时传出的信息
struct CiteTarget: Equatable {
    var id = UUID()
    var page: Int
    var range: NSRange?
    var found: Bool
}

final class ReaderTextView: NSTextView {
    var onAsk: ((String) -> Void)?
    var onExcerpt: ((String) -> Void)?
    var maxLine: CGFloat = 860

    /// 窗口很宽时把正文收窄到适合阅读的行宽，居中显示
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let inset = max(22, (newSize.width - maxLine) / 2)
        if abs(textContainerInset.width - inset) > 0.5 { textContainerInset = NSSize(width: inset, height: 16) }
    }

    var selectedText: String {
        guard selectedRange().length > 0, let s = textStorage?.string as NSString? else { return "" }
        return s.substring(with: selectedRange()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard selectedText.count > 1 else { return menu }
        let ask = NSMenuItem(title: "追问选中内容", action: #selector(askSelected), keyEquivalent: "")
        let note = NSMenuItem(title: "摘录到笔记", action: #selector(excerptSelected), keyEquivalent: "")
        ask.target = self
        note.target = self
        menu.insertItem(ask, at: 0)
        menu.insertItem(note, at: 1)
        menu.insertItem(.separator(), at: 2)
        return menu
    }

    @objc func askSelected() { onAsk?(String(selectedText.prefix(1500))) }
    @objc func excerptSelected() { onExcerpt?(String(selectedText.prefix(3000))) }
}

/// 显示带读内容或问答记录的原生文本视图
struct MarkdownView: NSViewRepresentable {
    enum Source: Equatable {
        case doc(String, streaming: Bool)
        case chat([ChatMsg], live: String?, note: String, dir: URL)
    }

    var source: Source
    var pages: PaperPages?
    /// 换了论文或模块时变化，用来重置滚动位置和答案折叠状态
    var identity: String
    var onCite: (CiteTarget) -> Void = { _ in }
    var onAsk: (String) -> Void = { _ in }
    var onExcerpt: (String) -> Void = { _ in }
    /// 不为空时，每一条列表项后面显示"深挖"入口
    var onDig: ((String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // 表格需要 TextKit 1
        let tv = ReaderTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.textContainerInset = NSSize(width: 22, height: 16)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.delegate = context.coordinator
        tv.displaysLinkToolTips = false
        scroll.documentView = tv
        context.coordinator.tv = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.tv else { return }
        tv.onAsk = onAsk
        tv.onExcerpt = onExcerpt
        let fresh = c.identity != identity
        if fresh { c.identity = identity; c.revealed = [] }
        guard fresh || c.source != source || c.hadPages != (pages != nil) else { return }
        c.source = source
        c.hadPages = pages != nil
        c.rerender(scrollToTop: fresh)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownView?
        weak var tv: ReaderTextView?
        var source: Source?
        var identity = ""
        var hadPages = false
        var revealed = Set<Int>()

        func rerender(scrollToTop: Bool) {
            guard let tv, let parent, let scroll = tv.enclosingScrollView else { return }
            let clip = scroll.contentView
            let nearBottom = clip.bounds.maxY >= tv.frame.height - 60
            let text: NSAttributedString
            var streaming = false
            switch parent.source {
            case let .doc(md, s):
                streaming = s
                text = MarkdownRenderer.render(md, pages: parent.pages, .init(streaming: s, revealed: revealed, dig: parent.onDig != nil))
            case let .chat(msgs, live, note, dir):
                streaming = live != nil
                text = MarkdownRenderer.renderChat(msgs, live: live, liveNote: note, pages: parent.pages, dir: dir)
            }
            tv.textStorage?.setAttributedString(text)
            if scrollToTop, !isChat {
                tv.scroll(.zero)
            } else if (streaming && nearBottom) || (isChat && (scrollToTop || !streaming)) {
                // 问答记录总是停在最新一条。刚创建时视图还没有尺寸，等布局完成后再滚一次
                let toEnd = { [weak tv] in
                    guard let tv, let box = tv.textContainer else { return }
                    tv.layoutManager?.ensureLayout(for: box)
                    tv.scrollToEndOfDocument(nil)
                }
                toEnd()
                if scrollToTop { DispatchQueue.main.async(execute: toEnd) }
            }
        }

        var isChat: Bool { if case .chat = parent?.source { return true }; return false }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            if url.scheme == MarkdownRenderer.revealScheme, let n = Int(url.host ?? "") {
                if !revealed.insert(n).inserted { revealed.remove(n) }
                rerender(scrollToTop: false)
                return true
            }
            if url.scheme == MarkdownRenderer.digScheme {
                if let t = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "t" })?.value { parent?.onDig?(t) }
                return true
            }
            if url.scheme == MarkdownRenderer.citeScheme {
                let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                let s = Int(q["s"] ?? "") ?? -1, l = Int(q["l"] ?? "") ?? 0
                parent?.onCite(CiteTarget(page: Int(q["p"] ?? "") ?? 1, range: s >= 0 && l > 0 ? NSRange(location: s, length: l) : nil,
                                          found: ["exact", "approx"].contains(q["st"] ?? "")))
                return true
            }
            return false
        }
    }
}

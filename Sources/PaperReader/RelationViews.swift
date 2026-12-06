import AppKit
import PaperCore
import SwiftUI

// 关系图、关联、思维导图、词云。都是原生绘制（Canvas），不用网页。

/// 可以拖动和缩放的画布状态
struct PanZoom {
    var offset = CGSize.zero
    var scale: CGFloat = 1
    var dragStart: CGSize?
    var zoomStart: CGFloat?
}

extension View {
    /// 拖动平移、双指捏合缩放
    func panZoom(_ pz: Binding<PanZoom>) -> some View {
        self.gesture(DragGesture(minimumDistance: 3).onChanged { g in
            if pz.wrappedValue.dragStart == nil { pz.wrappedValue.dragStart = pz.wrappedValue.offset }
            let s = pz.wrappedValue.dragStart ?? .zero
            pz.wrappedValue.offset = CGSize(width: s.width + g.translation.width, height: s.height + g.translation.height)
        }.onEnded { _ in pz.wrappedValue.dragStart = nil })
        .gesture(MagnificationGesture().onChanged { v in
            if pz.wrappedValue.zoomStart == nil { pz.wrappedValue.zoomStart = pz.wrappedValue.scale }
            pz.wrappedValue.scale = min(max((pz.wrappedValue.zoomStart ?? 1) * v, 0.3), 4)
        }.onEnded { _ in pz.wrappedValue.zoomStart = nil })
    }
}

struct ZoomButtons: View {
    @Binding var pz: PanZoom
    var body: some View {
        HStack(spacing: 2) {
            Button { pz.scale = max(pz.scale / 1.25, 0.3) } label: { Image(systemName: "minus.magnifyingglass") }.help("缩小")
            Button { pz = PanZoom() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.help("恢复默认大小和位置")
            Button { pz.scale = min(pz.scale * 1.25, 4) } label: { Image(systemName: "plus.magnifyingglass") }.help("放大")
        }.buttonStyle(.borderless).padding(4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// 关系图：蓝色圆点是资料库里的论文，橙色方块是理论、方法、概念，灰色空心圆是被引用但还没收进资料库的论文
struct GraphCanvas: View {
    var graph: RelationGraph
    var positions: [String: CGPoint]
    @Binding var selected: String?
    /// 节点的右键菜单
    var menu: (GraphNode) -> AnyView = { _ in AnyView(EmptyView()) }
    @State private var pz = PanZoom()

    func point(_ id: String, _ size: CGSize) -> CGPoint {
        let p = positions[id] ?? .zero
        // 横竖分别铺满画布（留出标签的位置），扁的窗口里节点也不会挤成一团
        let rx = max(size.width / 2 - 90, 40) * pz.scale, ry = max(size.height / 2 - 34, 30) * pz.scale
        return CGPoint(x: size.width / 2 + p.x * rx + pz.offset.width, y: size.height / 2 + p.y * ry + pz.offset.height)
    }

    func radius(_ n: GraphNode) -> CGFloat { n.kind == "paper" ? 9 : n.kind == "concept" ? 7 + CGFloat(min(n.weight, 6)) : 6 }

    var body: some View {
        GeometryReader { geo in
            let near: Set<String> = selected.map { s in Set(graph.edges.filter { $0.from == s || $0.to == s }.flatMap { [$0.from, $0.to] } + [s]) } ?? []
            Canvas { ctx, size in
                for e in graph.edges {
                    let a = point(e.from, size), b = point(e.to, size)
                    let hot = selected != nil && (e.from == selected || e.to == selected)
                    var path = Path()
                    path.move(to: a); path.addLine(to: b)
                    ctx.stroke(path, with: .color(hot ? Color.accentColor.opacity(0.9) : Color.secondary.opacity(selected == nil ? 0.35 : 0.12)), lineWidth: hot ? 1.6 : 1)
                    if !e.label.isEmpty, hot || (selected == nil && graph.edges.count < 40) {
                        ctx.draw(Text(e.label).font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 - 6))
                    }
                }
                for n in graph.nodes {
                    let p = point(n.id, size), r = radius(n)
                    let dim = selected != nil && !near.contains(n.id)
                    let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
                    switch n.kind {
                    case "paper": ctx.fill(Path(ellipseIn: rect), with: .color(Color.accentColor.opacity(dim ? 0.25 : 1)))
                    case "concept": ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(Color.orange.opacity(dim ? 0.25 : 0.9)))
                    default: ctx.stroke(Path(ellipseIn: rect), with: .color(Color.secondary.opacity(dim ? 0.3 : 0.9)), lineWidth: 1.5)
                    }
                    if n.id == selected { ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -4, dy: -4)), with: .color(.accentColor), lineWidth: 2) }
                    let label = n.label.count > 22 ? String(n.label.prefix(21)) + "…" : n.label
                    ctx.draw(Text(label).font(.system(size: n.kind == "paper" ? 11 : 10, weight: n.id == selected ? .semibold : .regular))
                        .foregroundStyle(dim ? Color.secondary.opacity(0.4) : Color.primary), at: CGPoint(x: p.x, y: p.y + r + 9))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { selected = nil }
            .panZoom($pz)
            .overlay {
                // 每个节点一个热区：点一下选中并显示信息，右键弹出菜单
                ForEach(graph.nodes) { n in
                    Color.clear.frame(width: 34, height: 34).contentShape(Rectangle())
                        .onTapGesture { selected = selected == n.id ? nil : n.id }
                        .contextMenu { menu(n) }
                        .help(n.label)
                        .position(point(n.id, geo.size))
                }
            }
            .overlay(alignment: .bottomTrailing) { ZoomButtons(pz: $pz).padding(10) }
            .overlay {
                if graph.nodes.isEmpty { Text("还没有可以画的关系。先让 AI 整理论文的关联。").foregroundStyle(.secondary) }
            }
        }
    }

    func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot() }
}

struct GraphLegend: View {
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) { Circle().fill(Color.accentColor).frame(width: 9, height: 9); Text("资料库里的论文") }
            HStack(spacing: 4) { RoundedRectangle(cornerRadius: 2).fill(Color.orange).frame(width: 9, height: 9); Text("理论 / 方法 / 概念") }
            HStack(spacing: 4) { Circle().strokeBorder(Color.secondary, lineWidth: 1.5).frame(width: 9, height: 9); Text("被引用、还没收录的论文") }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

/// 一条相关论文：在资料库里就能打开，不在就可以加进来
struct RelatedRow: View {
    @EnvironmentObject var state: AppState
    var item: PaperLinks.Related
    var citedBy: Int = 0

    var body: some View {
        let hit = Relations.match(item.title, in: state.rows.map { ($0.id, $0.meta.title) })
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if !item.relation.isEmpty { Chip(text: item.relation, color: .purple) }
                    Text(item.title).font(.callout.weight(.medium)).lineLimit(2).textSelection(.enabled)
                }
                Text([item.authors, item.year, citedBy > 1 ? "资料库里 \(citedBy) 篇论文引用了它" : ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                if !item.why.isEmpty { Text(item.why).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
            }
            Spacer(minLength: 0)
            if let hit {
                Button("打开") { state.openFromAnywhere(hit) }.controlSize(.small).help("已经在资料库里")
            } else {
                Button("加入资料库") { state.addRelated(item) }.controlSize(.small).help("加进资料库，并自动去找全文")
            }
        }.padding(8).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 一块 AI 解释：没解释过时是一个按钮，解释过就显示内容（已经自动记进笔记）
struct ExplainBlock: View {
    @EnvironmentObject var state: AppState
    /// 记在哪篇论文的关联和笔记里
    var pid: String
    var kind: String
    var name: String
    var label: String
    var related: PaperLinks.Related? = nil

    var body: some View {
        let _ = state.engine.linksVersion
        let key = Engine.explainKey(kind, name)
        let text = state.store.links(pid)?.explains?[key]
        let running = state.engine.runs.contains { $0.isActive && $0.kind == "explain" && $0.paperID == pid && $0.moduleID == key }
        VStack(alignment: .leading, spacing: 3) {
            if let text {
                Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text("已记进笔记").font(.caption2).foregroundStyle(.tertiary)
                    Button("重新解释") { run() }.buttonStyle(.link).font(.caption2).disabled(running)
                }
            } else if running {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("\(label)…").font(.caption).foregroundStyle(.secondary) }
            } else {
                Button(label) { run() }.controlSize(.small)
            }
        }
    }

    func run() { if state.needModel() { state.engine.explain(pid, kind: kind, name: name, related: related); state.syncBusy() } }
}

/// 点开一个节点或一行之后看到的信息：是什么、和谁有关，以及可以让 AI 做的事
struct NodeInfo: View {
    @EnvironmentObject var state: AppState
    var node: GraphNode
    /// 解释记在哪篇论文的笔记里
    var pid: String
    var all: (papers: [(id: String, title: String)], links: [String: PaperLinks])

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Chip(text: node.kind == "concept" ? (node.sub.isEmpty ? "概念" : node.sub) : node.kind == "paper" ? "资料库里的论文" : "未收录的论文", color: node.kind == "concept" ? .orange : node.kind == "paper" ? .blue : .secondary)
                Text(node.label).font(.headline).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            switch node.kind {
            case "concept":
                let users = all.links.filter { $0.value.concepts.contains { "c:" + Relations.key($0.name) == node.id } }.map(\.key).sorted()
                if let note = all.links[pid]?.concepts.first(where: { "c:" + Relations.key($0.name) == node.id })?.note, !note.isEmpty {
                    Text("在这篇论文里：" + note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ExplainBlock(pid: pid, kind: "concept", name: node.label, label: "解释这个概念")
                ExplainBlock(pid: pid, kind: "usage", name: node.label, label: "它在这篇论文里怎么用")
                if users.count > 1 || users.first != pid {
                    Text("用到它的论文").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(users, id: \.self) { u in Button(state.store.meta(u)?.title ?? u) { state.openFromAnywhere(u) }.buttonStyle(.link).font(.callout).lineLimit(2) }
                }
            case "paper":
                let sum = state.store.readString(node.id, "summary.txt")
                let note = state.store.meta(node.id)?.note ?? ""
                Text(sum.isEmpty ? (note.isEmpty ? "还没有速读过这篇论文。" : note) : sum).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let v = state.store.meta(node.id)?.venueInfo?.name, !v.isEmpty { Text(v).font(.caption).foregroundStyle(.secondary) }
                Button("打开这篇论文") { state.openFromAnywhere(node.id) }.controlSize(.small)
            default:
                let item = Relations.readNext(papers: all.papers, links: all.links).first { "r:" + $0.key == node.id }
                if let item {
                    Text([item.item.authors, item.item.year].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    if !item.item.why.isEmpty { Text(item.item.why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    ExplainBlock(pid: item.citedBy.contains(pid) ? pid : (item.citedBy.first ?? pid), kind: "paper", name: item.item.title, label: "介绍这篇论文", related: item.item)
                    Button("加入资料库") { state.addRelated(item.item) }.controlSize(.small).help("加进资料库，并自动去找全文")
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 节点的右键菜单
struct NodeMenu: View {
    @EnvironmentObject var state: AppState
    var node: GraphNode
    var pid: String
    var all: (papers: [(id: String, title: String)], links: [String: PaperLinks])

    var body: some View {
        switch node.kind {
        case "concept":
            Button("解释这个概念") { run("concept", node.label, nil) }
            Button("它在这篇论文里怎么用") { run("usage", node.label, nil) }
        case "paper":
            Button("打开这篇论文") { state.openFromAnywhere(node.id) }
        default:
            if let item = Relations.readNext(papers: all.papers, links: all.links).first(where: { "r:" + $0.key == node.id }) {
                Button("介绍这篇论文") { run("paper", item.item.title, item.item) }
                Button("加入资料库") { state.addRelated(item.item) }
            }
        }
        Button("复制名称") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(node.label, forType: .string) }
    }

    func run(_ kind: String, _ name: String, _ r: PaperLinks.Related?) {
        if state.needModel() { state.engine.explain(pid, kind: kind, name: name, related: r); state.syncBusy(); state.show("解释完会显示在这里，并自动记进笔记") }
    }
}

/// 关联列表里的一个概念：点开看解释和它在这篇论文里的应用
struct ConceptRow: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var c: PaperLinks.Concept
    var all: (papers: [(id: String, title: String)], links: [String: PaperLinks])
    @Binding var expanded: String?

    var others: [String] {
        let k = Relations.key(c.name)
        return all.links.filter { $0.key != pid && $0.value.concepts.contains { Relations.key($0.name) == k } }.map(\.key).sorted()
    }

    var body: some View {
        let open = expanded == "c:" + c.name
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Chip(text: c.kind.isEmpty ? "概念" : c.kind, color: .orange)
                Text(c.name).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.tertiary)
            }
            if !c.note.isEmpty { Text(c.note).font(.caption).foregroundStyle(.secondary) }
            if open { detail }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading).background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onTapGesture { expanded = open ? nil : "c:" + c.name }
        .contextMenu { NodeMenu(node: GraphNode(id: "c:" + Relations.key(c.name), label: c.name, kind: "concept", sub: c.kind, weight: 1), pid: pid, all: all) }
    }

    @ViewBuilder var detail: some View {
        ExplainBlock(pid: pid, kind: "concept", name: c.name, label: "解释这个概念")
        ExplainBlock(pid: pid, kind: "usage", name: c.name, label: "它在这篇论文里怎么用")
        if !others.isEmpty {
            FlowLayout(spacing: 4) {
                Text("资料库里也用到它的：").font(.caption2).foregroundStyle(.secondary)
                ForEach(others, id: \.self) { o in
                    Button(String((state.store.meta(o)?.title ?? o).prefix(34))) { state.open(o) }.buttonStyle(.link).font(.caption2)
                }
            }
        }
    }
}

/// 关联列表里的一篇相关论文：点开看一段介绍
struct RelatedDetailRow: View {
    @EnvironmentObject var state: AppState
    var pid: String
    var r: PaperLinks.Related
    var all: (papers: [(id: String, title: String)], links: [String: PaperLinks])
    @Binding var expanded: String?

    var body: some View {
        let open = expanded == "r:" + r.title
        VStack(alignment: .leading, spacing: 5) {
            RelatedRow(item: r)
            if open { detail.padding(.horizontal, 8) }
        }
        .contentShape(Rectangle())
        .onTapGesture { expanded = open ? nil : "r:" + r.title }
    }

    @ViewBuilder var detail: some View {
        if let hit = Relations.match(r.title, in: all.papers) {
            let sum = state.store.readString(hit, "summary.txt")
            Text(sum.isEmpty ? "还没有速读过这篇论文。" : sum).font(.callout)
        } else {
            ExplainBlock(pid: pid, kind: "paper", name: r.title, label: "介绍这篇论文", related: r)
        }
    }
}

/// 论文的"关联"页：这篇论文用到的理论和方法、最重要的相关论文，以及它周围的关系图
struct LinksTab: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    // 界面自检时可以用环境变量直接切到关系图
    @State private var mode = ProcessInfo.processInfo.environment["PAPER_LINKS_MODE"] == "1" ? 1 : 0
    @State private var selected: String?
    /// 列表里点开的那一行
    @State private var expanded: String?

    var body: some View {
        if let pid = state.currentID {
            let _ = state.engine.linksVersion
            let links = state.store.links(pid)
            let running = state.engine.activeRun(pid, "links") != nil
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Picker("", selection: $mode) { Text("列表").tag(0); Text("关系图").tag(1) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    if running { ProgressView().controlSize(.small); Text("正在整理…").font(.caption).foregroundStyle(.secondary) }
                    Button(links == nil ? "AI 整理关联" : "重新整理") { if state.needModel() { state.engine.extractLinks(pid) } }.disabled(running)
                        .help("让 AI 从正文和参考文献里整理出：这篇论文用到的理论和方法、最重要的相关论文")
                    Button { openWindow(id: "graph") } label: { Label("整个资料库的关系图", systemImage: "point.3.connected.trianglepath.dotted") }
                }
                if let links {
                    if mode == 0 { list(pid, links) } else { graph(pid) }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").font(.largeTitle).foregroundStyle(.tertiary)
                        Text("让 AI 整理这篇论文和其他工作、理论之间的关系：\n用到了哪些理论和方法，接着谁的工作做，和谁对比，值得接着读哪几篇。").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
    }

    func list(_ pid: String, _ links: PaperLinks) -> some View {
        let all = state.engine.allLinks()
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !links.concepts.isEmpty {
                    Text("理论、方法和概念").font(.headline)
                    ForEach(links.concepts, id: \.self) { c in ConceptRow(pid: pid, c: c, all: all, expanded: $expanded) }
                }
                if !links.related.isEmpty {
                    Text("最重要的相关论文").font(.headline).padding(.top, 4)
                    ForEach(links.related, id: \.self) { r in RelatedDetailRow(pid: pid, r: r, all: all, expanded: $expanded) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func graph(_ pid: String) -> some View {
        let all = state.engine.allLinks()
        let g = Relations.graph(papers: all.papers, links: all.links, focus: pid)
        return VStack(alignment: .leading, spacing: 6) {
            GraphLegend()
            HStack(alignment: .top, spacing: 8) {
                GraphCanvas(graph: g, positions: Relations.layout(g), selected: $selected, menu: { n in AnyView(NodeMenu(node: n, pid: pid, all: all).environmentObject(state)) })
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                if let n = g.nodes.first(where: { $0.id == selected }) {
                    ScrollView { NodeInfo(node: n, pid: pid, all: all).padding(10) }
                        .frame(width: 270).background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            Text("点一个节点看它的信息，右键可以让 AI 解释；拖动平移，双指捏合缩放。").font(.caption2).foregroundStyle(.tertiary)
        }
    }
}

/// 整个资料库的关系图（单独一个窗口）：左边是图，右边是选中节点的详情和"推荐接着读"
struct GraphPage: View {
    @EnvironmentObject var state: AppState
    @State private var selected: String?
    @State private var showConcepts = true
    @State private var showRefs = true

    var body: some View {
        let _ = state.engine.linksVersion
        let all = state.engine.allLinks()
        var g = Relations.graph(papers: all.papers, links: all.links)
        let _ = { if !showConcepts { g.nodes.removeAll { $0.kind == "concept" } }; if !showRefs { g.nodes.removeAll { $0.kind == "ref" } }
                  let ids = Set(g.nodes.map(\.id)); g.edges.removeAll { !ids.contains($0.from) || !ids.contains($0.to) } }()
        let todo = state.rows.filter { $0.hasText && all.links[$0.id] == nil }.count
        let run = state.engine.runs.first { $0.kind == "linksAll" && $0.isActive }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                GraphLegend()
                Spacer()
                Toggle("理论和方法", isOn: $showConcepts).toggleStyle(.checkbox)
                Toggle("未收录的论文", isOn: $showRefs).toggleStyle(.checkbox)
                if let run {
                    ProgressView(value: Double(run.done), total: Double(max(run.total, 1))).frame(width: 90)
                    Text("\(run.done)/\(run.total)").font(.caption).foregroundStyle(.secondary)
                    Button("停止") { run.cancel() }.controlSize(.small)
                } else {
                    Button(todo > 0 ? "AI 整理剩下的 \(todo) 篇" : "都整理过了") { if state.needModel() { state.engine.extractAllLinks() } }.disabled(todo == 0)
                        .help("给还没有整理过关联的论文逐篇整理（只处理已经有全文的）")
                }
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            HSplitView {
                GraphCanvas(graph: g, positions: Relations.layout(g), selected: $selected, menu: { n in AnyView(NodeMenu(node: n, pid: contextPaper(n, all), all: all).environmentObject(state)) })
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                inspector(g, all).frame(minWidth: 260, idealWidth: 320, maxWidth: 420, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
    }

    /// 在图谱里让 AI 解释时，记到哪篇论文的笔记里：优先正在读的那篇，否则是第一篇用到（或引用）它的
    func contextPaper(_ n: GraphNode, _ all: (papers: [(id: String, title: String)], links: [String: PaperLinks])) -> String {
        if n.kind == "paper" { return n.id }
        let users = all.links.filter { l in
            n.kind == "concept" ? l.value.concepts.contains { "c:" + Relations.key($0.name) == n.id } : l.value.related.contains { "r:" + Relations.key($0.title) == n.id }
        }.map(\.key).sorted()
        if let c = state.currentID, users.contains(c) { return c }
        return users.first ?? state.currentID ?? ""
    }

    @ViewBuilder func inspector(_ g: RelationGraph, _ all: (papers: [(id: String, title: String)], links: [String: PaperLinks])) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let n = g.nodes.first(where: { $0.id == selected }) {
                    NodeInfo(node: n, pid: contextPaper(n, all), all: all)
                    Divider()
                }
                let next = Relations.readNext(papers: all.papers, links: all.links)
                Text("推荐接着读").font(.headline)
                Text("被资料库里的论文引用、但你还没有收录的，被引用得越多越靠前。").font(.caption).foregroundStyle(.secondary)
                if next.isEmpty { Text("还没有推荐。整理过关联的论文越多，推荐越准。").font(.caption).foregroundStyle(.tertiary) }
                ForEach(next.prefix(30)) { r in RelatedRow(item: r.item, citedBy: r.citedBy.count) }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 思维导图：把 Markdown 大纲画成从左到右展开的树
struct MindMapView: View {
    var text: String
    var title: String
    @State private var pz = PanZoom()

    static let fills: [Color] = [.accentColor, .green, .orange, .purple, .pink]

    var body: some View {
        let boxes = Outline.parse(text, title: title).map { Outline.layout($0) } ?? []
        let bounds = boxes.reduce(CGRect.null) { $0.union($1.rect) }
        GeometryReader { geo in
            // 默认缩放到刚好放进窗口
            let fit = boxes.isEmpty ? 1 : min(1.15, min((geo.size.width - 40) / max(bounds.width, 1), (geo.size.height - 40) / max(bounds.height, 1)))
            let s = fit * pz.scale
            let origin = CGPoint(x: (geo.size.width - bounds.width * s) / 2 + pz.offset.width, y: (geo.size.height - bounds.height * s) / 2 + pz.offset.height)
            Canvas { ctx, _ in
                func frame(_ b: Outline.Box) -> CGRect { CGRect(x: origin.x + b.rect.minX * s, y: origin.y + b.rect.minY * s, width: b.rect.width * s, height: b.rect.height * s) }
                let byID = Dictionary(uniqueKeysWithValues: boxes.map { ($0.id, $0) })
                for b in boxes {
                    guard let p = b.parent.flatMap({ byID[$0] }) else { continue }
                    let a = frame(p), c = frame(b)
                    var path = Path()
                    let from = CGPoint(x: a.maxX, y: a.midY), to = CGPoint(x: c.minX, y: c.midY), mid = (from.x + to.x) / 2
                    path.move(to: from)
                    path.addCurve(to: to, control1: CGPoint(x: mid, y: from.y), control2: CGPoint(x: mid, y: to.y))
                    ctx.stroke(path, with: .color(Self.fills[min(b.depth, Self.fills.count - 1)].opacity(0.55)), lineWidth: 1.4)
                }
                for b in boxes {
                    let r = frame(b), color = Self.fills[min(b.depth, Self.fills.count - 1)]
                    let shape = Path(roundedRect: r, cornerRadius: 6 * s)
                    ctx.fill(shape, with: .color(color.opacity(b.depth == 0 ? 0.9 : 0.14)))
                    ctx.stroke(shape, with: .color(color.opacity(0.6)), lineWidth: 1)
                    ctx.draw(Text(b.text).font(.system(size: max(13 * s, 6), weight: b.depth == 0 ? .semibold : .regular)).foregroundStyle(b.depth == 0 ? Color.white : Color.primary),
                             at: CGPoint(x: r.midX, y: r.midY))
                }
            }
            .contentShape(Rectangle())
            .panZoom($pz)
            .overlay(alignment: .bottomTrailing) { ZoomButtons(pz: $pz).padding(10) }
        }
    }
}

/// 词云：出现得越多的词越大
struct CloudView: View {
    var terms: [(word: String, count: Int)]
    static let colors: [Color] = [.accentColor, .orange, .green, .purple, .pink, .teal]

    var body: some View {
        let top = CGFloat(terms.first?.count ?? 1), low = CGFloat(terms.last?.count ?? 1)
        ScrollView {
            FlowLayout(spacing: 10) {
                ForEach(Array(terms.enumerated()), id: \.offset) { i, t in
                    let f = top == low ? 0.5 : (CGFloat(t.count) - low) / (top - low)
                    Text(t.word).font(.system(size: 13 + 25 * f, weight: f > 0.5 ? .semibold : .regular))
                        .foregroundStyle(Self.colors[i % Self.colors.count].opacity(0.55 + 0.45 * f)).help("出现 \(t.count) 次")
                }
            }.padding(16)
        }
    }
}

/// 笔记页里的"导图"：AI 生成、可以改大纲、可以导出到 draw.io
struct MindMapPane: View {
    @EnvironmentObject var state: AppState
    var pid: String
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        let text = state.detail?.mindmap ?? ""
        let running = state.engine.activeRun(pid, "mindmap") != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(text.isEmpty ? "AI 生成思维导图" : "重新生成") { if state.needModel() { editing = false; state.engine.makeMindmap(pid) } }.disabled(running)
                    .help("根据带读分析、你的笔记和批注生成；你的笔记要点会标 ★")
                if running { ProgressView().controlSize(.small) }
                if !text.isEmpty {
                    Button(editing ? "完成" : "改大纲") {
                        if editing { state.store.saveMindmap(pid, draft); state.reloadDetail() } else { draft = text }
                        editing.toggle()
                    }.help("思维导图就是一份带缩进的大纲，改文字、增删行、调缩进都会反映到图上")
                    Spacer()
                    Menu("导出") {
                        Button("draw.io 文件（可以继续编辑）") { export(text, "drawio") }
                        Button("Markdown 大纲（可以导入 XMind、幕布、Obsidian）") { export(text, "md") }
                    }.fixedSize()
                }
            }
            if editing {
                TextEditor(text: $draft).font(.system(size: 13, design: .monospaced))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
            } else if text.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet.indent").font(.largeTitle).foregroundStyle(.tertiary)
                    Text("把这篇论文的带读分析和你的笔记整理成一张思维导图。").font(.callout).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MindMapView(text: text, title: state.detail?.meta.title ?? "").background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    func export(_ text: String, _ ext: String) {
        guard let root = Outline.parse(text, title: state.detail?.meta.title ?? "") else { return }
        let name = (state.detail?.meta.title ?? "思维导图").replacingOccurrences(of: "/", with: "-").prefix(60) + " 思维导图." + ext
        let url = state.store.exportsDir.appendingPathComponent(String(name))
        try? FileManager.default.createDirectory(at: state.store.exportsDir, withIntermediateDirectories: true)
        try? (ext == "drawio" ? Outline.drawio(root) : Outline.markdown(root)).write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

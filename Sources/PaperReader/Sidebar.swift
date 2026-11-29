import AppKit
import PaperCore
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            if let u = state.update {
                Button { state.promptUpdate(u) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.green)
                        Text(state.updating.isEmpty ? "有新版本 \(u.version)，点这里更新" : state.updating).font(.caption.weight(.medium)).lineLimit(1)
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).padding(.vertical, 6).background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.horizontal, 8).padding(.top, 8).disabled(!state.updating.isEmpty)
            }
            // 常用的工具放在最上面
            VStack(spacing: 2) {
                Button { state.discoverSource = "find"; state.sheet = .discover } label: {
                    Label("找论文", systemImage: "sparkle.magnifyingglass").font(.callout.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 6).foregroundStyle(.white)
                        .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                }.buttonStyle(.plain).help("用一段话描述要找的论文，AI 拟检索式、联网搜索、补搜并筛选").padding(.bottom, 2)
                tool("arXiv 每日新论文", "newspaper", "按分类看 arXiv 最新提交，AI 按你的方向打分") { state.discoverSource = "daily"; state.sheet = .discover }
                tool("搜索资料库", "magnifyingglass", "在所有论文的分析、笔记和问答里搜索（⇧⌘F）") { state.sheet = .search }
                tool("导入论文", "plus.circle", "链接、PDF、CSV、知网导出（⌘I）") { state.sheet = .importer }
            }.padding(.horizontal, 8).padding(.top, 8)
            Divider().padding(.top, 6)
            HStack(spacing: 6) {
                TextField("筛选列表：标题或标签", text: $state.search).textFieldStyle(.roundedBorder)
                Menu {
                    Picker("状态", selection: $state.statusFilter) {
                        Text("全部状态").tag("")
                        Text("缺全文").tag("notext")
                        Text("待带读").tag("ready")
                        Text("带读中").tag("partial")
                        Text("已生成").tag("done")
                        Text("已读完").tag("finished")
                        Text("星标").tag("starred")
                    }
                    Picker("标签", selection: $state.tagFilter) {
                        Text("全部标签").tag("")
                        ForEach(state.allTags, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("排序", selection: $state.sortKey) {
                        Text("导入顺序").tag("added")
                        Text("标题").tag("title")
                        Text("评分").tag("score")
                        Text("最近打开").tag("recent")
                    }
                } label: {
                    Image(systemName: state.statusFilter.isEmpty && state.tagFilter.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }.menuStyle(.borderlessButton).fixedSize().help("筛选和排序")
            }.padding(.horizontal, 10).padding(.vertical, 8)

            List(selection: $state.selection) {
                ForEach(state.visibleRows) { r in
                    RowView(row: r).tag(r.id).contextMenu { menu(for: r) }
                }
            }
            .listStyle(.sidebar)
            .onChange(of: state.selection) { _, sel in if sel.count == 1, let id = sel.first, id != state.currentID { state.open(id) } }
            .overlay {
                if state.rows.isEmpty {
                    Text("还没有论文\n把 PDF 拖进窗口，或者点上方的「导入论文」").multilineTextAlignment(.center).foregroundStyle(.secondary).font(.callout)
                }
            }

            Divider()
            if !state.fallbackLine.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "arrow.triangle.swap").foregroundStyle(.orange)
                    Text(state.fallbackLine).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("现在试") { state.engine.expireFallbacks() }.buttonStyle(.borderless).font(.caption).help("下一次调用先试主模型；额度还没恢复的话会再切回备用模型")
                }.padding(.horizontal, 10).padding(.top, 6).help("主模型的额度恢复后会自动切回，不需要手动操作")
            }
            HStack(spacing: 6) {
                Text(footer).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(state.syncLine.isEmpty ? footer : state.syncLine)
                if !state.syncLine.isEmpty { Image(systemName: state.syncLine.hasPrefix("同步出错") ? "exclamationmark.icloud" : "checkmark.icloud").foregroundStyle(state.syncLine.hasPrefix("同步出错") ? .orange : .secondary).help(state.syncLine) }
                Spacer()
                Button { state.sheet = .storage } label: { Image(systemName: "externaldrive") }.buttonStyle(.borderless).help("存储管理")
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    var footer: String {
        let sel = state.selection.count
        if sel > 1 { return "已选 \(sel) 篇" }
        return "\(state.rows.count) 篇 · 读完 \(state.rows.filter(\.finished).count)" + (state.storageLine.isEmpty ? "" : " · \(state.storageLine)")
    }

    func tool(_ title: String, _ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
        }
        .buttonStyle(SidebarToolStyle()).help(help)
    }

    @ViewBuilder func menu(for r: PaperRow) -> some View {
        let ids = state.selection.contains(r.id) ? Array(state.selection) : [r.id]
        let many = ids.count > 1 ? "（\(ids.count) 篇）" : ""
        Button("带读\(many)") { runBatch(ids) }
        Button("获取全文\(many)") { state.engine.runBatch(ids.filter { !state.store.hasText($0) }, fetchOnly: true); state.syncBusy() }
        if ids.count > 1 { Button("对比这 \(ids.count) 篇…") { state.selection = Set(ids); state.sheet = .compare } }
        Divider()
        Button(r.meta.starred == true ? "取消星标" : "加星标") { ids.forEach(state.toggleStar) }
        Button("导出 Markdown\(many)") { state.export(ids) }
        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([state.store.paperDir(r.id)]) }
        Divider()
        Button("归档 PDF 到云端\(many)") { pdf(ids, "archive") }
        Button("释放本地 PDF\(many)") { pdf(ids, "release") }
        Button("取回 PDF\(many)") { pdf(ids, "restore") }
        Divider()
        Button("删除\(many)…", role: .destructive) { confirmDelete(ids) }
    }

    func runBatch(_ ids: [String]) {
        guard state.needModel() else { return }
        if ids.count == 1 { state.selection = [ids[0]]; state.open(ids[0]); state.runPipeline(); return }
        let est = state.engine.estimate(ids, modeID: state.config.defaultMode)
        let a = NSAlert()
        a.messageText = "批量带读 \(ids.count) 篇"
        a.informativeText = "按「\(state.config.mode(state.config.defaultMode).name)」模式，大约需要调用模型 \(est.calls) 次，输入约 \(est.inputTokens / 10000) 万 token（粗略估算）。已经生成过的模块会跳过。任务在后台进行，可以随时停止。"
        a.addButton(withTitle: "开始")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn { state.engine.runBatch(ids, modeID: state.config.defaultMode); state.syncBusy() }
    }

    func pdf(_ ids: [String], _ op: String) {
        Task {
            var ok = 0, errs: [String] = []
            for id in ids {
                do {
                    switch op {
                    case "archive": if state.store.hasPDF(id) { try await state.engine.archivePDF(id); ok += 1 }
                    case "release": if state.store.hasPDF(id) { try state.engine.releasePDF(id); ok += 1 }
                    default: if !state.store.hasPDF(id) { try await state.engine.ensurePDF(id); ok += 1 }
                    }
                } catch { errs.append(error.localizedDescription) }
            }
            state.reloadRows()
            state.reloadDetail()
            await state.refreshStorage(enforce: false)
            let name = ["archive": "归档", "release": "释放", "restore": "取回"][op] ?? op
            state.show(errs.isEmpty ? "已\(name) \(ok) 个 PDF" : "\(name)了 \(ok) 个，\(errs.count) 个失败：\(errs[0])")
        }
    }

    func confirmDelete(_ ids: [String]) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = ids.count == 1 ? "删除这篇论文？" : "删除 \(ids.count) 篇论文？"
        a.informativeText = "本地的 PDF、分析、笔记和问答记录都会被删除。已经上传到云存储的副本会保留在云端（papers 文件夹里），需要时可以手动找回。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn { state.delete(ids) }
    }
}

struct RowView: View {
    var row: PaperRow

    var color: Color {
        switch row.state {
        case "cloud": return .blue
        case "run": return .orange
        case "finished": return .purple
        case "done": return .green
        case "partial": return .yellow
        case "ready": return .blue
        default: return .gray.opacity(0.5)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.meta.title).font(.callout).lineLimit(2)
            if !row.summary.isEmpty { Text(row.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(PaperRow.stateText[row.state] ?? "").font(.caption2).foregroundStyle(.secondary)
                if row.hasText { Text("\(row.done)/\(row.total)").font(.caption2).foregroundStyle(.secondary) }
                if !row.meta.score.isEmpty { Text(row.meta.score).font(.caption2).foregroundStyle(.secondary) }
                if row.meta.starred == true { Image(systemName: "star.fill").font(.system(size: 8)).foregroundStyle(.yellow) }
                if row.hasText, row.pdfState == "archived" || row.pdfState == "released" { Image(systemName: "icloud").font(.system(size: 9)).foregroundStyle(.secondary).help("PDF 不在本地，需要时自动取回") }
                ForEach(row.meta.tags.prefix(2), id: \.self) { Text($0).font(.caption2).padding(.horizontal, 4).background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 3)) }
            }
        }
        .padding(.vertical, 2)
        .help(row.summary.isEmpty ? row.meta.title : "\(row.meta.title)\n\(row.summary)")
    }
}

struct SidebarToolStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.callout)
            .background(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.0001), in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(.primary)
    }
}

import AppKit
import PaperCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var state: AppState

    @State private var tab = ProcessInfo.processInfo.environment["PAPER_SETTINGS_TAB"] ?? "model"

    var body: some View {
        TabView(selection: $tab) {
            ModelSettings().tabItem { Label("模型", systemImage: "cpu") }.tag("model")
            ReadingSettings().tabItem { Label("带读", systemImage: "book") }.tag("reading")
            PromptSettings().tabItem { Label("提示词", systemImage: "text.quote") }.tag("prompts")
            StorageSettings().tabItem { Label("存储", systemImage: "externaldrive") }.tag("storage")
        }
        .frame(minWidth: 680, idealWidth: 760, maxWidth: .infinity, minHeight: 480, idealHeight: 620, maxHeight: .infinity)
    }
}

// MARK: - 模型

struct ModelSettings: View {
    @EnvironmentObject var state: AppState
    @State private var preset = Presets.all[0].id
    @State private var models: [String: [String]] = [:]
    @State private var keys: [String: String] = [:]
    @State private var keysLoaded = false
    @State private var status: [String: String] = [:]
    @State private var quickKey = ""
    @State private var quickPreset = Presets.all[0].id
    @State private var quickStatus = ""
    @State private var quickBusy = false
    @State private var advanced = false

    static let roles: [(String, String, String)] = [
        ("strong", "读论文", "速读、方法、证据、评审意见、阅读身份、找论文"),
        ("chat", "对话", "问答、逐点深挖、框选图表讲解。不填就用读论文的模型"),
        ("backup", "备用", "上面的模型额度用尽或被限流时自动切过来，额度恢复后自动切回。不填则不启用"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("快速配置").font(.headline)
                Text("粘贴 API Key 就行：会自动识别服务商、选好模型、确认它支持的思考强度和图像输入，并测试连接。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    SecureField("API Key", text: $quickKey).textFieldStyle(.roundedBorder)
                        .onChange(of: quickKey) { _, k in if let id = Presets.detect(key: k) { quickPreset = id } }
                    Picker("", selection: $quickPreset) { ForEach(Presets.all.filter { !$0.baseURL.isEmpty }) { Text($0.name).tag($0.id) } }.labelsHidden().frame(width: 220)
                    Button(quickBusy ? "连接中…" : "连接") {
                        quickBusy = true
                        Task { quickStatus = await state.quickSetup(key: quickKey, presetID: quickPreset); quickBusy = false; if quickStatus.hasPrefix("连接成功") { quickKey = ""; keysLoaded = false; loadKeys() } }
                    }.disabled(quickBusy || (quickKey.isEmpty && quickPreset != "ollama")).keyboardShortcut(.defaultAction)
                }
                if !quickStatus.isEmpty { Text(quickStatus).font(.callout).foregroundStyle(quickStatus.hasPrefix("连接成功") ? .green : .red) }

                Divider().padding(.vertical, 4)
                Text("模型").font(.headline)
                Text("读论文和对话两个模型，对话可以不填；备用模型在额度用尽时自动顶上。速读、筛选这类轻量任务自动用读论文模型的最低思考强度；最大输出按模型的上限自动设置。").font(.caption).foregroundStyle(.secondary)
                ForEach(Self.roles, id: \.0) { id, name, hint in roleRow(id, name, hint) }
                if !state.config.visionNote.isEmpty { Text(state.config.visionNote).font(.caption).foregroundStyle(.secondary) }

                DisclosureGroup("服务商与 Key（\(state.config.providers.count)）", isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach($state.config.providers) { $p in providerCard($p) }
                        HStack {
                            Picker("", selection: $preset) { ForEach(Presets.all) { Text($0.name).tag($0.id) } }.labelsHidden().frame(width: 260)
                            Button("添加服务商") { add() }
                        }
                    }.padding(.top, 8)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .onAppear(perform: loadKeys)
    }

    func loadKeys() {
        guard !keysLoaded else { return }
        keysLoaded = true
        for p in state.config.providers { keys[p.id] = state.secrets.key(for: p.id) }
    }

    func add() {
        guard let ps = Presets.preset(preset) else { return }
        let p = Provider(name: ps.name, kind: ps.kind, baseURL: ps.baseURL, preset: ps.id)
        state.config.providers.append(p)
        if !ps.models.isEmpty { models[p.id] = ps.models }
        if (state.config.roles["strong"]?.provider ?? "").isEmpty {
            state.config.roles["strong"]?.provider = p.id
            if let m = ps.models.first { state.config.roles["strong"]?.model = m }
        }
    }

    func providerCard(_ p: Binding<Provider>) -> some View {
        let id = p.wrappedValue.id
        let ps = Presets.preset(p.wrappedValue.preset)
        return GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    TextField("名称", text: p.name).frame(width: 200)
                    Picker("", selection: Binding(get: { p.wrappedValue.kind }, set: { k in
                        p.wrappedValue.baseURL = Presets.swapProtocol(p.wrappedValue.baseURL, to: k)
                        p.wrappedValue.kind = k
                    })) {
                        Text("OpenAI 兼容").tag("openai")
                        Text("Anthropic 兼容").tag("anthropic")
                    }.labelsHidden().frame(width: 150)
                    Spacer()
                    Button("获取模型列表") { Task { await fetchModels(p.wrappedValue) } }
                    Button("删除", role: .destructive) { remove(id) }
                }
                TextField("接口地址", text: p.baseURL, prompt: Text("https://…/v1"))
                SecureField("API Key", text: Binding(get: { keys[id] ?? "" }, set: { keys[id] = $0; state.secrets.setKey($0, for: id) }), prompt: Text("本地模型可以留空"))
                if let h = ps?.hint, !h.isEmpty { Text(h).font(.caption).foregroundStyle(.secondary) }
                if p.wrappedValue.isMiniMax {
                    HStack {
                        Button("查询订阅额度") { Task { let q = await state.engine.refreshQuota(id); status[id] = q?.summary ?? "查询失败：请检查 Key 和地址" } }
                        if FileManager.default.fileExists(atPath: Self.quotaToolConfig.path), (keys[id] ?? "").isEmpty {
                            Button("从 MiniMaxQuota 导入 Key") { importQuotaKey(id) }
                        }
                    }
                }
                if let s = status[id] { Text(s).font(.caption).foregroundStyle(s.contains("失败") ? .red : .green) }
            }.textFieldStyle(.roundedBorder).padding(4)
        }
    }

    static var quotaToolConfig: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MiniMaxQuota/config.json")
    }

    /// 你的另一个小工具 MiniMaxQuota 里已经存了订阅 Key，点按钮时才读取
    func importQuotaKey(_ id: String) {
        guard let d = try? Data(contentsOf: Self.quotaToolConfig), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let k = j["apiKey"] as? String, !k.isEmpty else { status[id] = "导入失败：MiniMaxQuota 里没有 Key"; return }
        keys[id] = k
        state.secrets.setKey(k, for: id)
        status[id] = "已导入 Key"
    }

    func remove(_ id: String) {
        state.config.providers.removeAll { $0.id == id }
        for k in state.config.roles.keys where state.config.roles[k]?.provider == id { state.config.roles[k]?.provider = "" }
        state.secrets.setKey("", for: id)
    }

    func fetchModels(_ p: Provider) async {
        do {
            let info = try await state.engine.client.modelInfo(p, apiKey: keys[p.id] ?? "")
            let list = info.names
            state.storeCaps(p.id, info.caps)
            models[p.id] = list
            status[p.id] = "获取到 \(list.count) 个模型，可以在下面的模型输入框里选择"
        } catch { status[p.id] = "获取失败：\(error.localizedDescription)" }
    }

    func roleRow(_ id: String, _ name: String, _ hint: String) -> some View {
        let rc = Binding<RoleConfig>(get: { state.config.roles[id] ?? RoleConfig(maxTokens: 8000) }, set: { state.config.roles[id] = $0 })
        let known = models[rc.wrappedValue.provider] ?? Presets.preset(state.config.provider(rc.wrappedValue.provider)?.preset)?.models ?? []
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(.headline)
                    Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    CapsBadges(rc: rc.wrappedValue)
                }
                HStack(spacing: 8) {
                    Picker("", selection: rc.provider) {
                        Text(id == "strong" ? "选择服务商" : id == "backup" ? "不启用" : "同读论文").tag("")
                        ForEach(state.config.providers) { Text($0.name).tag($0.id) }
                    }.labelsHidden().frame(minWidth: 130, maxWidth: 190)
                    HStack(spacing: 2) {
                        TextField("模型名称", text: rc.model).textFieldStyle(.roundedBorder)
                        if !known.isEmpty {
                            Menu("") { ForEach(known, id: \.self) { m in Button(m) { rc.wrappedValue.model = m } } }.menuStyle(.borderlessButton).frame(width: 18)
                        }
                    }.frame(minWidth: 150)
                    Text("思考").font(.caption).foregroundStyle(.secondary)
                    EffortPicker(rc: rc)
                    Button("测试") { Task { await test(id) } }
                }
                if let st = status["role:\(id)"] { Text(st).font(.caption).foregroundStyle(st.hasPrefix("连接成功") ? .green : st.hasPrefix("测试中") ? .secondary : .red).lineLimit(2) }
            }.padding(4)
        }
    }

    func test(_ id: String) async {
        let rc = state.config.role(id)
        guard let p = state.config.provider(rc.provider), !rc.model.isEmpty else { status["role:\(id)"] = "请先选择服务商并填写模型名称"; return }
        status["role:\(id)"] = "测试中…"
        let t0 = Date()
        do {
            var req = LLMRequest(provider: p, apiKey: keys[p.id] ?? state.secrets.key(for: p.id), model: rc.model,
                                 messages: [LLMMessage(role: "user", text: "请只回复：连接成功")], temperature: nil, maxTokens: 1024, effort: state.config.effectiveEffort(rc))
            req.maxRetries = 0
            let r = try await state.engine.client.stream(req)
            status["role:\(id)"] = String(format: "连接成功（%.1f 秒）：%@", Date().timeIntervalSince(t0), String((r.text.isEmpty ? r.thinking : r.text).prefix(30)))
        } catch { status["role:\(id)"] = "失败：\(error.localizedDescription)" }
    }
}

// MARK: - 带读

struct ReadingSettings: View {
    @EnvironmentObject var state: AppState
    @State private var asks = ""

    var body: some View {
        Form {
            Section("阅读模式") {
                Picker("一键带读默认使用", selection: $state.config.defaultMode) { ForEach(state.config.modes) { Text($0.name).tag($0.id) } }
                ForEach($state.config.modes) { $mode in
                    DisclosureGroup("\(mode.name)：\(mode.modules.count) 个模块") {
                        ForEach(state.modules) { m in
                            Toggle("\(m.order). \(m.title)", isOn: Binding(get: { mode.modules.contains(m.id) }, set: { on in
                                if on { mode.modules.append(m.id) } else { mode.modules.removeAll { $0 == m.id } }
                            }))
                        }
                    }
                }
            }
            Section("深读流程") {
                Toggle("分三步深读：先通读记笔记，再逐节撰写，最后对照原文复核", isOn: $state.config.deepWorkflow)
                Text("方法、证据、评审意见三步都这样做。分析更充分、错误更少，但每一步多两次调用（通读和复核用轻量档）。速读始终一次写完。").font(.caption).foregroundStyle(.secondary)
            }
            Section("评审意见") {
                Picker("方式", selection: $state.config.reviewStyle) {
                    Text("单审稿人").tag("single")
                    Text("三位审稿人 + 主审汇总").tag("panel")
                }
                Text("三位审稿人分别侧重问题与贡献、方法与设计、证据与结论，独立审稿后由主审对照原文裁决分歧。更接近真实审稿，这一步的消耗约为单审稿人的 4 倍。").font(.caption).foregroundStyle(.secondary)
            }
            Section("更新") {
                Toggle("自动检查更新（启动时和每 6 小时）", isOn: $state.config.checkUpdates)
                Toggle("接收测试版", isOn: $state.config.betaUpdates)
                HStack {
                    Text("当前版本 \(Updater.currentVersion)").foregroundStyle(.secondary)
                    Spacer()
                    Button("检查更新…") { Task { await state.checkForUpdates(manual: true) } }
                    Button("发布页") { NSWorkspace.shared.open(Updater.releasesPage) }
                }
            }
            Section("偏好") {
                TextField("我的研究方向（可以写多个方向）", text: $state.config.focus, axis: .vertical).lineLimit(2...4)
                Picker("默认的阅读目的", selection: $state.config.purpose) {
                    ForEach(Purpose.all) { Text($0.name).tag($0.id) }
                    ForEach(state.config.customPurposes, id: \.self) { Text($0).tag($0) }
                }
                ForEach(state.config.customPurposes, id: \.self) { t in
                    HStack {
                        Text(t).font(.caption).lineLimit(1)
                        Spacer()
                        Button { state.config.customPurposes.removeAll { $0 == t }; if state.config.purpose == t { state.config.purpose = "triage" } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help("删除这个自定义目的")
                    }
                }
                Text("研究方向和阅读目的会告诉模型：你熟悉什么、这次想从论文里得到什么，分析会据此取舍，而不是面面俱到。每篇论文可以在标题下方单独改目的。").font(.caption).foregroundStyle(.secondary)
                Toggle("引文自检：没有在原文里找到的引句，自动对照原文修正一次", isOn: $state.config.repairCitations)
                TextField("每次送入的全文字符上限", value: $state.config.maxChars, format: .number.grouping(.never))
                Text("超出时按模块关注的章节截取。1M 上下文的模型（如 MiniMax-M3.1）可以设到 400000；32k 上下文的模型建议 50000。").font(.caption).foregroundStyle(.secondary)
                Stepper("同时进行的模型调用：\(state.config.concurrency)", value: $state.config.concurrency, in: 1...8)
                Toggle("实验审查时附带实验章节的页面截图（需要多模态模型，更费额度）", isOn: $state.config.attachPageImages)
                Toggle("MiniMax 订阅额度用尽时，等到重置后自动继续", isOn: $state.config.waitForQuota)
                Toggle("导入后自动获取全文", isOn: $state.config.autoFetch)
                Toggle("后台任务完成时发通知", isOn: $state.config.notify)
            }
            Section("追问的快捷问题（每行一个）") {
                TextEditor(text: $asks).frame(height: 90).font(.system(size: 12))
                    .onChange(of: asks) { _, t in state.config.quickAsks = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
            }
        }
        .formStyle(.grouped)
        .onAppear { asks = state.config.quickAsks.joined(separator: "\n") }
    }
}

// MARK: - 提示词

struct PromptSettings: View {
    @EnvironmentObject var state: AppState
    @State private var sel = "global"
    @State private var c = PromptCustom()
    @State private var dirty = false

    /// 可以定制的项：id → 名称；带读步骤用 "m:" 前缀，阅读目的用 "p:"，辅助提示词用文件名
    var items: [(id: String, name: String)] {
        [("global", "全局阅读偏好")] + state.modules.map { ("m:" + $0.id, "带读 · " + $0.title) }
            + Purpose.all.map { ("p:" + $0.id, "目的 · " + $0.name) } + PromptCustom.toolFiles.map { ($0.file, $0.name) }
    }
    var systemFiles: [String] {
        let custom = Set(PromptCustom.toolFiles.map(\.file) + ["_annot_all.md"])
        return state.engine.prompts.allFiles().filter { $0.hasPrefix("_") && !custom.contains($0) }
    }
    static let names = ["_persona.md": "阅读身份", "_system.md": "总原则", "_compare.md": "多篇对比", "_notes.md": "深读第 1 步：通读记笔记", "_check.md": "深读第 3 步：复核", "_fix.md": "深读第 3 步：复核补充",
                        "_repair.md": "引文修正", "_find_plan.md": "找论文：拟检索式", "_find_more.md": "找论文：补搜", "_find_report.md": "找论文：检索报告", "_screen.md": "筛选打分", "_venue.md": "识别来源和等级",
                        "_suggest.md": "追问建议", "_paper_q.md": "快捷问题", "_panel_r1.md": "审稿人 A", "_panel_r2.md": "审稿人 B", "_panel_r3.md": "审稿人 C", "_panel_ac.md": "主审汇总"]

    var body: some View {
        HSplitView {
            List(selection: Binding(get: { sel }, set: { if let v = $0 { sel = v } })) {
                Section("可以定制") {
                    ForEach(items, id: \.id) { it in
                        HStack { Text(it.name).lineLimit(1); if has(it.id) { Spacer(); Image(systemName: "pencil.circle.fill").foregroundStyle(.orange).help("有补充要求") } }.tag(it.id)
                    }
                }
                Section("系统提示词（只读）") {
                    ForEach(systemFiles, id: \.self) { f in Text(Self.names[f] ?? f).lineLimit(1).foregroundStyle(.secondary).tag("sys:" + f) }
                }
            }.frame(minWidth: 220, maxWidth: 270)
            detail.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { c = state.engine.prompts.custom() }
    }

    func has(_ id: String) -> Bool {
        if id == "global" { return !c.global.isEmpty }
        if id.hasPrefix("m:") { let m = String(id.dropFirst(2)); return !(c.modules[m] ?? "").isEmpty || !(c.sections[m] ?? []).isEmpty }
        if id.hasPrefix("p:") { return !(c.purposes[String(id.dropFirst(2))] ?? "").isEmpty }
        return !(c.tools[id] ?? "").isEmpty
    }

    func binding(_ id: String) -> Binding<String> {
        Binding(get: {
            if id == "global" { return c.global }
            if id.hasPrefix("m:") { return c.modules[String(id.dropFirst(2))] ?? "" }
            if id.hasPrefix("p:") { return c.purposes[String(id.dropFirst(2))] ?? "" }
            return c.tools[id] ?? ""
        }, set: { v in
            if id == "global" { c.global = v } else if id.hasPrefix("m:") { c.modules[String(id.dropFirst(2))] = v }
            else if id.hasPrefix("p:") { c.purposes[String(id.dropFirst(2))] = v } else { c.tools[id] = v }
            dirty = true
        })
    }

    func builtin(_ id: String) -> String {
        if id == "global" { return state.engine.prompts.text("_system.md") }
        if id.hasPrefix("m:"), let f = state.engine.prompts.modules().first(where: { $0.id == String(id.dropFirst(2)) }) { return state.engine.prompts.raw(f.fileName) }
        if id.hasPrefix("p:") { let p = Purpose.get(String(id.dropFirst(2))); return p.guide + "\n\n" + p.style + "\n\n速读最后一节：" + p.ask }
        if id.hasPrefix("sys:") { return state.engine.prompts.raw(String(id.dropFirst(4))) }
        return state.engine.prompts.raw(id)
    }

    @ViewBuilder var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            if sel.hasPrefix("sys:") {
                Text("系统提示词决定了工作流程和输出格式，只能查看。它们会随 App 更新改进。").font(.caption).foregroundStyle(.secondary)
                ScrollView { Text(builtin(sel)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .padding(6).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text(sel == "global" ? "写给所有带读步骤和问答的偏好，例如「术语给出中英文对照」「多用表格对比」「举例优先用传播学的情境」。"
                     : "补充要求接在自带提示词后面，更新 App 后照样生效，也不会挡住新版本的改进。和自带的格式、准确性要求冲突时以自带的为准。").font(.caption).foregroundStyle(.secondary)
                Text("补充要求").font(.callout.weight(.semibold))
                TextEditor(text: binding(sel)).font(.system(size: 12)).frame(minHeight: 90, maxHeight: 160)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
                if sel.hasPrefix("m:") { sectionsEditor(String(sel.dropFirst(2))) }
                HStack {
                    Button("清空这一项") { clear(sel) }.disabled(!has(sel))
                    Spacer()
                    Button("保存") { state.engine.prompts.saveCustom(c); dirty = false; state.reloadModules() }.disabled(!dirty).keyboardShortcut("s")
                }
                DisclosureGroup("自带的提示词（只读）") {
                    ScrollView { Text(builtin(sel)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(minHeight: 160)
                }.font(.caption)
            }
        }
    }

    func sectionsEditor(_ mid: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("追加的小节").font(.callout.weight(.semibold))
                Text("会和自带的小节一样逐节撰写、复核").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { c.sections[mid, default: []].append(CustomSection(title: "", ask: "")); dirty = true } label: { Image(systemName: "plus") }.help("添加一节")
            }
            ForEach(Array((c.sections[mid] ?? []).enumerated()), id: \.element.id) { i, _ in
                HStack(alignment: .top) {
                    TextField("小节标题", text: Binding(get: { c.sections[mid]?[safe: i]?.title ?? "" }, set: { c.sections[mid]?[i].title = $0; dirty = true })).frame(width: 150)
                    TextField("这一节要写什么", text: Binding(get: { c.sections[mid]?[safe: i]?.ask ?? "" }, set: { c.sections[mid]?[i].ask = $0; dirty = true }), axis: .vertical).lineLimit(1...3)
                    Button { c.sections[mid]?.remove(at: i); dirty = true } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                }
            }
        }
    }

    func clear(_ id: String) {
        if id == "global" { c.global = "" } else if id.hasPrefix("m:") { let m = String(id.dropFirst(2)); c.modules[m] = nil; c.sections[m] = nil }
        else if id.hasPrefix("p:") { c.purposes[String(id.dropFirst(2))] = nil } else { c.tools[id] = nil }
        dirty = true
    }
}

// MARK: - 存储

struct StorageSettings: View {
    @EnvironmentObject var state: AppState
    @State private var davPassword = ""
    @State private var footprint: [Housekeeping.Item] = []

    func loadFootprint() async {
        let root = state.store.root
        footprint = await Task.detached(priority: .utility) { Housekeeping.report(appBundle: Bundle.main.bundleURL, libraryRoot: root) }.value
    }

    func deleteOldLibrary(_ path: String) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "删除旧位置的资料库副本？"
        a.informativeText = "\(path)\n\n这是资料库搬到现在的位置之前留下的副本，App 已经不再使用它。删除后不能恢复，请确认现在的资料库里内容齐全。"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.removeItem(atPath: path)
        Task { await loadFootprint() }
    }
    @State private var message = ""

    var body: some View {
        Form {
            Section("云存储") {
                Picker("存到", selection: $state.config.archive.kind) {
                    Text("不使用云存储").tag("none")
                    Text("文件夹（iCloud 云盘、同步盘、移动硬盘、NAS）").tag("folder")
                    Text("WebDAV 网盘（坚果云、Nextcloud、群晖等）").tag("webdav")
                }
                if state.config.archive.kind == "folder" {
                    HStack {
                        Text(state.config.archive.path.isEmpty ? "还没有选择" : state.config.archive.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Spacer()
                        Button("选择文件夹…") { if let u = pickFolder() { state.config.archive.path = u.path } }
                    }
                    Text("选在 iCloud 云盘里时，文件上传完成后会让系统清掉本地副本，只在云端保留。").font(.caption).foregroundStyle(.secondary)
                }
                if state.config.archive.kind == "webdav" {
                    TextField("地址", text: $state.config.archive.url, prompt: Text("https://dav.example.com/dav/papers"))
                    TextField("账号", text: $state.config.archive.user)
                    SecureField("密码或应用密码", text: $davPassword).onChange(of: davPassword) { _, p in state.secrets.setKey(p, for: Engine.webdavSecret) }
                    Button("测试连接") { Task { await testDAV() } }
                }
                if state.config.archive.kind != "none" {
                    Toggle("自动同步：论文、分析、笔记、问答都上传到云端", isOn: $state.config.cloudSync)
                    Text("内容有变化几秒后自动上传，每 15 分钟再检查一遍；云端每天另存一份论文列表的快照。本地只是缓存，换电脑时可以从云端恢复。只在一台电脑上使用，多台电脑同时改同一篇时以最后上传的为准。").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("立即同步") { Task { message = "同步中…"; let r = await state.engine.syncAll(); message = r.failed == 0 ? "已同步，上传了 \(r.uploaded) 个文件" : state.engine.syncStatus; await state.refreshStorage(enforce: false) } }
                            .disabled(!state.config.cloudSync)
                        Button("从云端恢复资料库…") { Task { do { let n = try await state.engine.restoreFromCloud(); state.reloadRows(); message = "已恢复 \(n) 篇论文的列表，打开时会从云端取回内容" } catch { message = "恢复失败：\(error.localizedDescription)" } } }
                            .help("换电脑或重装后使用：本地资料库为空时，从云端取回论文列表；论文内容打开时再下载")
                        Spacer()
                        if !state.syncLine.isEmpty { Text(state.syncLine).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            Section("本地缓存") {
                TextField("本地上限（MB，0 表示不限）", value: $state.config.pdfCapMB, format: .number.grouping(.never))
                Text(state.config.archive.kind != "none" && state.config.cloudSync
                     ? "本地资料库超过上限时，从最久没打开的论文开始，把已经上传完的整篇从本地移除（列表里仍然显示），打开时自动从云端取回，PDF 等到看原文时才下载。默认 1024 MB。"
                     : "没有使用云存储时只管理 PDF：超过上限时只释放来自 arXiv 的 PDF（随时可以重新下载）。手动导入的、做过标注的、来自其他网站的 PDF 不会被自动删除。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("打开存储管理…") { state.sheet = .storage }
            }
            Section("本地资料库位置") {
                Text(state.store.root.path).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                Text("本地缓存和基础设置（config.json）都放在这里。每篇论文一个文件夹（标题 [编号]），里面是 paper.pdf、notes.md、analysis/各模块.md、chat.json 等普通文件。API Key 和云存储密码存在本机的 ~/Library/Application Support/com.wenjune.paperreader/secrets.json（只有你的账户能读），不在这个文件夹，也不会同步到云端。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("在访达中显示") { NSWorkspace.shared.open(state.store.root) }
                    Button("移到别的位置…") { moveLibrary() }
                    if state.store.root != Store.defaultRoot { Button("改回默认位置（不移动文件）") { UserDefaults.standard.removeObject(forKey: Store.libraryPathKey); message = "重新打开 App 后生效" } }
                }
            }
            Section("系统盘占用") {
                ForEach(footprint) { it in
                    HStack {
                        Text(it.name)
                        Spacer()
                        Text(StorageReport.size(it.bytes)).foregroundStyle(.secondary).monospacedDigit()
                        if it.name.hasPrefix("旧位置") {
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: it.path)]) }.controlSize(.small)
                        }
                    }.help(it.path)
                }
                HStack {
                    Text("论文、分析和 PDF 都在上面的资料库位置，不占系统盘。「清理缓存」只清网络缓存和临时文件，不会动资料库和设置；每次更新后第一次启动会先把设置、论文列表和 API Key 各备份一份（资料库的 .backups 文件夹）。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("清理缓存") { Housekeeping.cleanCaches(tempAge: 0); Task { await loadFootprint() } }.controlSize(.small)
                }
            }
            Section("从网页版迁移") {
                Text("把之前网页版（论文带读助手文件夹里的 data 目录）的论文、分析、笔记、问答和模型配置搬过来。").font(.caption).foregroundStyle(.secondary)
                Button("选择网页版的 data 文件夹…") { migrate() }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .onAppear { davPassword = state.config.archive.kind == "webdav" ? state.secrets.key(for: Engine.webdavSecret) : "" }
        .task { await loadFootprint() }
    }

    func pickFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        return p.runModal() == .OK ? p.url : nil
    }

    func testDAV() async {
        guard let b = state.engine.archiveBackend() as? WebDAVArchive else { message = "请先填写地址"; return }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("paperreader-test.txt")
        try? "test".write(to: tmp, atomically: true, encoding: .utf8)
        do {
            try await b.put(tmp, name: ".paperreader-test.txt")
            try await b.delete(".paperreader-test.txt")
            message = "WebDAV 连接正常，可以读写"
        } catch { message = "WebDAV 测试失败：\(error.localizedDescription)" }
    }

    func moveLibrary() {
        guard state.engine.activeCount == 0 else { message = "有任务在进行，结束后再移动"; return }
        guard let dir = pickFolder() else { return }
        let dest = dir.appendingPathComponent("PaperReader 资料库")
        do {
            try Engine.copyLibrary(from: state.store.root, to: dest)
            UserDefaults.standard.set(dest.path, forKey: Store.libraryPathKey)
            message = "已复制到 \(dest.path)。重新打开 App 后使用新位置；确认无误后可以手动删除旧文件夹。"
        } catch { message = "移动失败：\(error.localizedDescription)" }
    }

    func migrate() {
        guard let dir = pickFolder() else { return }
        let rep = Migration.importWebData(from: dir, store: state.store, secrets: state.secrets)
        state.config = state.store.loadConfig()
        state.reloadRows()
        Task {
            for pid in rep.needsText {
                if let d = try? Data(contentsOf: state.store.pdfURL(pid)) { _ = try? await state.engine.ingest(pid, data: d, source: state.store.meta(pid)?.pdfURL ?? "迁移") }
            }
            state.reloadRows()
            message = "迁移完成：\(rep.papers) 篇论文，\(rep.analyses) 份分析，\(rep.providers) 个服务商"
        }
    }
}


/// 思考强度：只列出这个模型确认支持的档位
struct EffortPicker: View {
    @EnvironmentObject var state: AppState
    @Binding var rc: RoleConfig

    var body: some View {
        let caps = state.config.caps(provider: rc.provider, model: rc.model)
        let options = (caps?.canDisable == true ? [ModelCaps.off] : []) + (caps?.efforts ?? [])
        Picker("", selection: Binding(get: { caps?.normalize(rc.effort) ?? "" }, set: { rc.effort = $0.isEmpty ? nil : $0 })) {
            Text(caps?.defaultEffort.map { "默认（\($0)）" } ?? "默认").tag("")
            ForEach(options, id: \.self) { Text(caps?.label($0) ?? $0).tag($0) }
        }
        .labelsHidden().frame(width: 110)
        .disabled(options.isEmpty)
        .help(help(caps))
    }

    func help(_ caps: ModelCaps?) -> String {
        guard !rc.model.isEmpty else { return "先选择模型" }
        guard let caps else { return "无法确认 \(rc.model) 支持哪些思考强度，所以不发送这个参数，由服务商按默认处理。点服务商卡片上的「获取模型列表」可以再查一次" }
        if caps.efforts.isEmpty { return "\(rc.model) 不接受思考强度参数（来源：\(caps.source)）" }
        return "\(rc.model) 支持：" + ((caps.canDisable ? [ModelCaps.off] : []) + caps.efforts).map { caps.label($0) }.joined(separator: "、") + (caps.defaultEffort.map { "；不指定时为 \($0)" } ?? "") + "（来源：\(caps.source)）。档位越高想得越久、越慢，也越占输出额度"
    }
}


/// 模型的能力：能不能看图、思考强度的依据
struct CapsBadges: View {
    @EnvironmentObject var state: AppState
    var rc: RoleConfig

    var body: some View {
        let caps = state.config.caps(provider: rc.provider, model: rc.model)
        HStack(spacing: 4) {
            if rc.model.isEmpty {
                Text("—").foregroundStyle(.tertiary)
            } else if let caps {
                badge(caps.vision == true ? "图像 ✓" : caps.vision == false ? "仅文字" : "图像 ?", caps.vision == true ? .green : .secondary)
                badge(caps.efforts.isEmpty ? "无思考强度" : "\(caps.efforts.count + (caps.canDisable ? 1 : 0)) 档思考", .secondary)
            } else {
                badge("能力未知", .orange)
            }
        }
        .fixedSize()
        .help(caps.map { "来源：\($0.source)" + ($0.maxOutput.map { "；最大输出 \($0)" } ?? "") } ?? "没有找到这个模型的能力信息：不发送思考强度；框选图表时如果模型不接受图像，会自动改为只发文字")
    }

    func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2).padding(.horizontal, 5).padding(.vertical, 2).background(c.opacity(0.12), in: Capsule()).foregroundStyle(c)
    }
}

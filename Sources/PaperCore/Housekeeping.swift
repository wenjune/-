import Foundation

/// 系统盘上的占用：App 本身、配置、系统缓存、临时文件。资料库（论文、分析、PDF）在用户指定的位置，不在这里统计。
public enum Housekeeping {
    public struct Item: Identifiable, Sendable {
        public var id: String { path }
        public var name: String
        public var path: String
        public var bytes: Int
        /// 可以放心清掉（缓存、临时文件）
        public var cache: Bool
    }

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "com.wenjune.paperreader" }
    static var lib: URL { FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library") }

    public static func size(_ url: URL) -> Int {
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else {
            return (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        }
        var n = 0
        while let f = en.nextObject() as? URL { n += (try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0 }
        return n
    }

    static func tempLeftovers(olderThan age: TimeInterval) -> [URL] {
        let tmp = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { u in
            u.lastPathComponent.hasPrefix("paperreader-") &&
            Date().timeIntervalSince((try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > age
        }
    }

    /// 系统盘上的各项占用（放到后台线程调用）
    public static func report(appBundle: URL, libraryRoot: URL) -> [Item] {
        let id = bundleID
        var out: [Item] = [
            Item(name: "App 本身", path: appBundle.path, bytes: size(appBundle), cache: false),
            Item(name: "配置和 API Key", path: lib.appendingPathComponent("Application Support/\(id)").path, bytes: size(lib.appendingPathComponent("Application Support/\(id)")), cache: false),
            Item(name: "网络缓存", path: lib.appendingPathComponent("Caches/\(id)").path, bytes: size(lib.appendingPathComponent("Caches/\(id)")), cache: true),
            Item(name: "OpenReview 网页缓存", path: lib.appendingPathComponent("WebKit/\(id)").path, bytes: size(lib.appendingPathComponent("WebKit/\(id)")), cache: true),
        ]
        let tmp = tempLeftovers(olderThan: 0).reduce(0) { $0 + size($1) }
        out.append(Item(name: "更新和临时文件", path: FileManager.default.temporaryDirectory.path, bytes: tmp, cache: true))
        // 资料库搬走以后，默认位置可能还留着一份旧的
        let old = Store.defaultRoot
        if old.standardizedFileURL != libraryRoot.standardizedFileURL, FileManager.default.fileExists(atPath: old.appendingPathComponent("library.json").path) {
            out.append(Item(name: "旧位置的资料库副本（已不使用）", path: old.path, bytes: size(old), cache: false))
        }
        return out.filter { $0.bytes > 0 || !$0.cache }
    }

    /// 版本变化时（更新后第一次启动）先把设置、论文列表和 API Key 各备份一份，最多留最近 8 份。
    /// 设置和论文列表备份在资料库的 .backups 里（隐藏文件夹，不同步到云端）；API Key 备份在本机配置目录里。
    public static func backupOnVersionChange(store: Store, current: String) {
        let key = "lastRunVersion"
        let last = UserDefaults.standard.string(forKey: key) ?? ""
        guard last != current else { return }
        let fm = FileManager.default
        let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
        let name = "\(last.isEmpty ? "旧版本" : last)-\(stamp)"
        let dir = store.root.appendingPathComponent(".backups/\(name)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in ["config.json", "library.json"] {
            let src = store.root.appendingPathComponent(f)
            if fm.fileExists(atPath: src.path) { try? fm.copyItem(at: src, to: dir.appendingPathComponent(f)) }
        }
        let sec = FileSecrets.defaultURL
        if fm.fileExists(atPath: sec.path) {
            let sdir = sec.deletingLastPathComponent().appendingPathComponent("backups/\(name)")
            try? fm.createDirectory(at: sdir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.copyItem(at: sec, to: sdir.appendingPathComponent("secrets.json"))
        }
        for base in [store.root.appendingPathComponent(".backups"), sec.deletingLastPathComponent().appendingPathComponent("backups")] {
            let all = ((try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.creationDateKey])) ?? [])
                .sorted { ((try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            for old in all.dropFirst(8) { try? fm.removeItem(at: old) }
        }
        UserDefaults.standard.set(current, forKey: key)
    }

    /// 清掉缓存和临时文件。OpenReview 的登录状态（cookie）保留
    public static func cleanCaches(tempAge: TimeInterval = 600) {
        URLCache.shared.removeAllCachedResponses()
        let fm = FileManager.default
        for u in tempLeftovers(olderThan: tempAge) { try? fm.removeItem(at: u) }
        let caches = lib.appendingPathComponent("Caches/\(bundleID)")
        for f in (try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: f) }
    }
}

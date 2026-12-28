import Foundation
import SwiftUI
import WebKit
import ExtensionImport

// MARK: - 模型

struct ExtScript: Codable, Hashable {
    var matches: [String]
    var excludeMatches: [String]
    var code: String
    var css: String
    var runAt: String
    var allFrames: Bool
}

struct InstalledExtension: Codable, Identifiable, Equatable {
    var id: String            // 也用作 kzext:// 的 host
    var name: String
    var version: String
    var manifestVersion: Int
    var desc: String
    var enabled: Bool = true
    var scripts: [ExtScript] = []
    var i18n: [String: String] = [:]
    var hostPermissions: [String] = []
    var blockerJSON: String?         // 静态 DNR 规则转出来的拦截规则
    var blockerRuleCount: Int = 0
    var warnings: [String] = []
    var addedAt: Date = Date()
    var source: String = ""
    var fileList: [String] = []      // 资源相对路径（kzext:// 用）

    var kind: String { blockerJSON != nil && scripts.isEmpty ? "拦截规则" : "内容脚本" }
}

struct BlockedRule: Codable, Identifiable, Equatable {
    var id: String
    var label: String        // 显示用（网址或域名）
    var urlFilter: String    // 内容拦截的 url-filter 正则
    var scope: String        // "url" 或 "domain"
    var addedAt: Date = Date()
}

struct FilterSubscription: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var source: String       // URL 或 "粘贴"
    var enabled: Bool = true
    var ruleCount: Int = 0
    var skipped: Int = 0
    var addedAt: Date = Date()
    var updatedAt: Date = Date()
}

// MARK: - 存储

@MainActor
final class ExtensionStore: ObservableObject {
    static let shared = ExtensionStore()

    @Published private(set) var extensions: [InstalledExtension] = []
    @Published private(set) var filters: [FilterSubscription] = []
    @Published private(set) var blocked: [BlockedRule] = []
    @Published var contentBlockingVersion = 0   // 规则变化时 +1，driver 刷新所有页面

    let fm = FileManager.default
    private let root: URL
    weak var web: WebController?

    private init() {
        root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("extensions", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    private var metaURL: URL { root.appendingPathComponent("meta.json") }
    private func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func load() {
        guard let d = try? Data(contentsOf: metaURL),
              let box = try? JSONDecoder().decode(MetaBox.self, from: d) else { return }
        extensions = box.extensions
        filters = box.filters
        blocked = box.blocked
    }

    struct MetaBox: Codable {
        var extensions: [InstalledExtension] = []
        var filters: [FilterSubscription] = []
        var blocked: [BlockedRule] = []
    }

    private func save() {
        if let d = try? JSONEncoder().encode(MetaBox(extensions: extensions, filters: filters, blocked: blocked)) {
            try? d.write(to: metaURL)
        }
    }

    // MARK: 屏蔽单个请求 / 域名

    /// scope: "url" 按地址（忽略问号后的参数），"domain" 按整个域名
    @discardableResult
    func block(urlString: String, scope: String) -> BlockedRule? {
        guard let url = URL(string: urlString), let host = url.host else { return nil }
        var filter = "", label = ""
        if scope == "domain" {
            filter = FilterListConverter.toRegex("||\(host)^")
            label = host
        } else {
            var comp = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comp?.query = nil; comp?.fragment = nil
            let clean = comp?.string ?? urlString
            filter = FilterListConverter.toRegex("|" + clean)
            label = clean
        }
        guard !filter.isEmpty else { return nil }
        if blocked.contains(where: { $0.urlFilter == filter }) { return blocked.first { $0.urlFilter == filter } }
        let rule = BlockedRule(id: "b" + String(UUID().uuidString.prefix(8)), label: label, urlFilter: filter, scope: scope)
        blocked.insert(rule, at: 0)
        save(); compileBlockers()
        return rule
    }

    func unblock(_ id: String) {
        blocked.removeAll { $0.id == id }
        save(); compileBlockers()
    }

    func isBlocked(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let host = url.host else { return false }
        return blocked.contains { r in
            r.scope == "domain" ? (url.absoluteString.contains(host) && r.label == host)
                                : (try? NSRegularExpression(pattern: r.urlFilter))?.firstMatch(in: urlString, range: NSRange(urlString.startIndex..., in: urlString)) != nil
        }
    }

    var enabledScripts: [(InstalledExtension, ExtScript)] {
        extensions.filter(\.enabled).flatMap { ext in ext.scripts.map { (ext, $0) } }
    }

    func resourceData(ext id: String, path: String) -> Data? {
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = dir(id).appendingPathComponent(clean)
        // 防目录穿越
        guard url.standardizedFileURL.path.hasPrefix(dir(id).standardizedFileURL.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: 安装

    @discardableResult
    func install(crxOrZip data: Data, source: String) throws -> InstalledExtension {
        let pkg = try ExtensionImporter.read(data)
        let id = "x" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
        let idStr = String(id)
        // 落盘资源
        let base = dir(idStr)
        try? fm.removeItem(at: base)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        for (name, bytes) in pkg.files {
            let f = base.appendingPathComponent(name)
            try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? bytes.write(to: f)
        }
        var ext = InstalledExtension(
            id: idStr, name: pkg.name.isEmpty ? "未命名扩展" : pkg.name, version: pkg.version,
            manifestVersion: pkg.manifestVersion, desc: pkg.description,
            scripts: pkg.contentScripts.map { ExtScript(matches: $0.matches, excludeMatches: $0.excludeMatches, code: $0.code, css: $0.css, runAt: $0.runAt, allFrames: $0.allFrames) },
            i18n: pkg.i18nMessages, hostPermissions: pkg.hostPermissions,
            blockerJSON: pkg.contentBlockerJSON, blockerRuleCount: pkg.blockerRuleCount,
            warnings: pkg.warnings, source: source, fileList: pkg.files.keys.sorted())
        extensions.insert(ext, at: 0)
        save()
        compileBlockers()
        reinstall()
        ext.warnings = pkg.warnings
        return ext
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard let i = extensions.firstIndex(where: { $0.id == id }) else { return }
        extensions[i].enabled = on
        save(); compileBlockers(); reinstall()
    }

    func remove(_ id: String) {
        extensions.removeAll { $0.id == id }
        try? fm.removeItem(at: dir(id))
        save(); compileBlockers(); reinstall()
        ContentBlocking.shared.removeList("ext-" + id)
    }

    // MARK: 过滤规则订阅

    @discardableResult
    func addFilter(title: String, text: String, source: String) -> FilterSubscription {
        let conv = FilterListConverter.convert(text)
        let id = "f" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        try? conv.json.write(to: dir(id).appendingPathExtension("json"), atomically: true, encoding: .utf8)
        var sub = FilterSubscription(id: id, title: title.isEmpty ? "过滤规则" : title, source: source,
                                     ruleCount: conv.count, skipped: conv.skipped)
        filters.insert(sub, at: 0)
        save(); compileBlockers()
        return sub
    }

    func filterJSON(_ id: String) -> String? {
        try? String(contentsOf: dir(id).appendingPathExtension("json"), encoding: .utf8)
    }

    func setFilterEnabled(_ id: String, _ on: Bool) {
        guard let i = filters.firstIndex(where: { $0.id == id }) else { return }
        filters[i].enabled = on
        save(); compileBlockers()
    }

    func removeFilter(_ id: String) {
        filters.removeAll { $0.id == id }
        try? fm.removeItem(at: dir(id).appendingPathExtension("json"))
        save(); compileBlockers()
        ContentBlocking.shared.removeList("filter-" + id)
    }

    // MARK: 内容拦截编译

    func compileBlockers() {
        var jobs: [(String, String)] = []
        for e in extensions where e.enabled {
            if let j = e.blockerJSON, !j.isEmpty { jobs.append(("ext-" + e.id, j)) }
        }
        for f in filters where f.enabled {
            if let j = filterJSON(f.id), !j.isEmpty { jobs.append(("filter-" + f.id, j)) }
        }
        if let mal = Hardening.shared.malwareBlockerJSON { jobs.append(("security-malware", mal)) }
        if !blocked.isEmpty {
            let rules = blocked.map { ["trigger": ["url-filter": $0.urlFilter], "action": ["type": "block"]] as [String: Any] }
            if let d = try? JSONSerialization.data(withJSONObject: rules), let j = String(data: d, encoding: .utf8) {
                jobs.append(("blocked", j))
            }
        }
        ContentBlocking.shared.compile(jobs) { [weak self] in
            self?.contentBlockingVersion += 1
            self?.web?.refreshContentBlocking()
        }
    }

    private func reinstall() {
        web?.reinstallExtensionScripts()
        contentBlockingVersion += 1
    }
}

// MARK: - 内容拦截规则管理（WKContentRuleList）

final class ContentBlocking: NSObject {
    static let shared = ContentBlocking()
    private(set) var lists: [String: WKContentRuleList] = [:]
    private let store = WKContentRuleListStore.default()

    /// 编译一批规则（identifier, json），完成后回调
    func compile(_ jobs: [(String, String)], done: @escaping () -> Void) {
        let group = DispatchGroup()
        var result: [String: WKContentRuleList] = [:]
        let lock = NSLock()
        for (id, json) in jobs {
            group.enter()
            store?.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) { list, err in
                if let list { lock.lock(); result[id] = list; lock.unlock() }
                if let err { NSLog("内容拦截编译失败 %@: %@", id, err.localizedDescription) }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.lists = result
            done()
        }
    }

    func removeList(_ id: String) {
        lists[id] = nil
        store?.removeContentRuleList(forIdentifier: id) { _ in }
    }

    var all: [WKContentRuleList] { Array(lists.values) }

    func apply(to ucc: WKUserContentController) {
        ucc.removeAllContentRuleLists()
        for l in all { ucc.add(l) }
    }
}

import Foundation

/// 一个网址对应的显示配置
struct SiteConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String
    /// 需要显示的元素（CSS 选择器）
    var selectors: [String]
    /// true = 同一域名下所有页面都用这套配置；false = 只匹配以该网址开头的页面
    var matchWholeSite: Bool = true
    /// 需要隐藏（去掉）的元素（CSS 选择器）
    var hiddenSelectors: [String] = []

    init(id: UUID = UUID(), name: String, url: String, selectors: [String],
         matchWholeSite: Bool = true, hiddenSelectors: [String] = []) {
        self.id = id
        self.name = name
        self.url = url
        self.selectors = selectors
        self.matchWholeSite = matchWholeSite
        self.hiddenSelectors = hiddenSelectors
    }

    // 兼容旧版本保存的配置（没有 hiddenSelectors 字段）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        selectors = try c.decodeIfPresent([String].self, forKey: .selectors) ?? []
        matchWholeSite = try c.decodeIfPresent(Bool.self, forKey: .matchWholeSite) ?? true
        hiddenSelectors = try c.decodeIfPresent([String].self, forKey: .hiddenSelectors) ?? []
    }
}

final class ConfigStore: ObservableObject {
    private let configsKey = "ev.configs"
    private let homeKey = "ev.homeURL"

    @Published var configs: [SiteConfig] {
        didSet { saveConfigs() }
    }

    /// 启动网址（在网址列表里标星的那个）
    @Published var homeURL: String {
        didSet { UserDefaults.standard.set(homeURL, forKey: homeKey) }
    }

    /// true = 启动时打开上次浏览的网址；false = 打开启动网址
    @Published var openLastOnLaunch: Bool {
        didSet { UserDefaults.standard.set(openLastOnLaunch, forKey: "ev.openLast") }
    }

    /// 上次浏览的网址
    var lastURL: String {
        get { UserDefaults.standard.string(forKey: "ev.lastURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "ev.lastURL") }
    }

    /// 启动时应该打开的网址
    var launchURL: String {
        if openLastOnLaunch, !lastURL.isEmpty { return lastURL }
        if !homeURL.isEmpty { return homeURL }
        return configs.first?.url ?? ""
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: configsKey),
           let list = try? JSONDecoder().decode([SiteConfig].self, from: data) {
            configs = list
        } else {
            configs = []
        }
        homeURL = UserDefaults.standard.string(forKey: homeKey) ?? ""
        openLastOnLaunch = UserDefaults.standard.bool(forKey: "ev.openLast")

        // 旧版本只有一个网址：自动放进网址列表
        if !homeURL.isEmpty, let u = URL(string: homeURL), configIndex(for: u) == nil {
            configs.append(SiteConfig(name: u.host ?? homeURL, url: homeURL, selectors: []))
            saveConfigs()   // init 里不会触发 didSet，手动保存
        }
    }

    // MARK: - 网址列表

    /// 添加一个网址；已存在同样的网址则返回已有的
    @discardableResult
    func addSite(name: String, url: String) -> SiteConfig? {
        let fixed = ConfigStore.fixURL(url)
        guard !fixed.isEmpty, let u = URL(string: fixed) else { return nil }
        let norm = ConfigStore.normalizedURLString(fixed)
        if let existing = configs.first(where: { ConfigStore.normalizedURLString($0.url) == norm }) {
            return existing
        }
        let n = name.trimmed.isEmpty ? (u.host ?? fixed) : name.trimmed
        // 同一个域名下已经有整站配置时，新网址只匹配自己（避免两份配置抢同一个页面）
        let sameHost = configs.contains {
            $0.matchWholeSite &&
            ConfigStore.normalizedHost(URL(string: ConfigStore.fixURL($0.url))?.host) == ConfigStore.normalizedHost(u.host)
        }
        let cfg = SiteConfig(name: n, url: fixed, selectors: [], matchWholeSite: !sameHost)
        configs.append(cfg)
        if homeURL.isEmpty { homeURL = fixed }
        return cfg
    }

    func isHome(_ c: SiteConfig) -> Bool {
        !homeURL.isEmpty && ConfigStore.normalizedURLString(c.url) == ConfigStore.normalizedURLString(homeURL)
    }

    private func saveConfigs() {
        if let data = try? JSONEncoder().encode(configs) {
            UserDefaults.standard.set(data, forKey: configsKey)
        }
    }

    // MARK: - 匹配

    static func normalizedHost(_ host: String?) -> String {
        guard var h = host?.lowercased() else { return "" }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    static func normalizedURLString(_ s: String) -> String {
        var t = s.trimmed.lowercased()
        for p in ["https://", "http://"] where t.hasPrefix(p) { t.removeFirst(p.count) }
        if t.hasPrefix("www.") { t.removeFirst(4) }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    /// 找到当前网址对应的配置：优先“网址前缀”匹配（越长越优先），其次整站匹配
    func configIndex(for url: URL) -> Int? {
        let current = ConfigStore.normalizedURLString(url.absoluteString)
        let host = ConfigStore.normalizedHost(url.host)

        let full = url.absoluteString
        let fullNoScheme = ConfigStore.stripScheme(full)
        var best: (index: Int, score: Int)?
        for (i, c) in configs.enumerated() {
            let raw = c.url.trimmed
            guard !raw.isEmpty else { continue }
            var score = -1
            if let rx = ConfigStore.patternRegex(raw) {
                // 通配符 * 或 /正则/：优先级最高；通配符忽略 http/https
                let target = (raw.hasPrefix("/") && raw.hasSuffix("/")) ? full : fullNoScheme
                if rx.firstMatch(in: target, range: NSRange(target.startIndex..., in: target)) != nil {
                    score = 2000 + raw.count
                }
            } else {
                let cu = ConfigStore.normalizedURLString(c.url)
                guard !cu.isEmpty else { continue }
                if current.hasPrefix(cu) {
                    score = 1000 + cu.count
                } else if c.matchWholeSite,
                          let ch = URL(string: ConfigStore.fixURL(c.url))?.host,
                          ConfigStore.normalizedHost(ch) == host {
                    score = 1
                }
            }
            if score >= 0, score > (best?.score ?? -1) {
                best = (i, score)
            }
        }
        return best?.index
    }

    func config(for url: URL) -> SiteConfig? {
        configIndex(for: url).map { configs[$0] }
    }

    /// 去掉协议和开头 www.，方便忽略 http/https 差异地匹配
    static func stripScheme(_ s: String) -> String {
        var t = s
        for p in ["https://", "http://"] where t.lowercased().hasPrefix(p) { t.removeFirst(p.count) }
        if t.lowercased().hasPrefix("www.") { t.removeFirst(4) }
        return t
    }

    /// 如果配置的 url 是通配符（含 *）或 /正则/ 形式，返回对应的正则；否则返回 nil（按普通网址前缀匹配）。
    /// 通配符忽略 http/https 和 www. 的差异。
    static func patternRegex(_ raw: String) -> NSRegularExpression? {
        let s = raw.trimmed
        // /正则/ —— 原样交给用户（对完整网址匹配）
        if s.count > 2, s.hasPrefix("/"), s.hasSuffix("/") {
            return try? NSRegularExpression(pattern: String(s.dropFirst().dropLast()), options: [.caseInsensitive])
        }
        // 含有通配符 * —— 去掉协议后构造，忽略 http/https
        if s.contains("*") {
            var out = "^"
            for ch in stripScheme(s) {
                if ch == "*" { out += ".*" }
                else if "\\^$.|?+()[]{}".contains(ch) { out += "\\" + String(ch) }
                else { out.append(ch) }
            }
            return try? NSRegularExpression(pattern: out, options: [.caseInsensitive])
        }
        return nil
    }

    /// 某条配置是否匹配当前网址（用于合并所有命中的配置）
    func matches(_ c: SiteConfig, url: URL, current: String, host: String, full: String, fullNoScheme: String) -> Bool {
        let raw = c.url.trimmed
        guard !raw.isEmpty else { return false }
        if let rx = ConfigStore.patternRegex(raw) {
            if raw.hasPrefix("/") && raw.hasSuffix("/") {
                return rx.firstMatch(in: full, range: NSRange(full.startIndex..., in: full)) != nil
            }
            return rx.firstMatch(in: fullNoScheme, range: NSRange(fullNoScheme.startIndex..., in: fullNoScheme)) != nil
        }
        let cu = ConfigStore.normalizedURLString(c.url)
        if cu.isEmpty { return false }
        if current.hasPrefix(cu) { return true }
        if c.matchWholeSite, let ch = URL(string: ConfigStore.fixURL(c.url))?.host,
           ConfigStore.normalizedHost(ch) == host { return true }
        return false
    }

    /// 当前网址命中的所有配置（通配符/正则在前）
    func matchingConfigs(for url: URL) -> [SiteConfig] {
        let current = ConfigStore.normalizedURLString(url.absoluteString)
        let host = ConfigStore.normalizedHost(url.host)
        let full = url.absoluteString
        let fullNoScheme = ConfigStore.stripScheme(full)
        return configs.filter { matches($0, url: url, current: current, host: host, full: full, fullNoScheme: fullNoScheme) }
    }

    /// 在当前网址的配置中添加选择器（没有配置则自动新建）
    /// - hidden: false = 加入“只显示”列表；true = 加入“隐藏”列表
    /// - Returns: 实际新加入的选择器
    @discardableResult
    func addSelectors(_ list: [String], hidden: Bool, for url: URL) -> [String] {
        let sels = list.map { $0.trimmed }.filter { !$0.isEmpty }
        guard !sels.isEmpty else { return [] }
        let i: Int
        if let found = configIndex(for: url) {
            i = found
        } else {
            let host = url.host ?? url.absoluteString
            configs.append(SiteConfig(name: host,
                                      url: "\(url.scheme ?? "https")://\(host)",
                                      selectors: []))
            i = configs.count - 1
        }
        var cfg = configs[i]
        var added: [String] = []
        for sel in sels {
            if hidden {
                if !cfg.hiddenSelectors.contains(sel) { cfg.hiddenSelectors.append(sel); added.append(sel) }
            } else {
                if !cfg.selectors.contains(sel) { cfg.selectors.append(sel); added.append(sel) }
            }
        }
        configs[i] = cfg   // 一次性写回，只触发一次保存/刷新
        return added
    }

    func removeSelectors(_ list: [String], hidden: Bool, for url: URL) {
        guard let i = configIndex(for: url) else { return }
        if hidden {
            configs[i].hiddenSelectors.removeAll { list.contains($0) }
        } else {
            configs[i].selectors.removeAll { list.contains($0) }
        }
    }

    // MARK: - 导入导出

    func exportJSON() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        guard let data = try? enc.encode(configs) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    @discardableResult
    func importJSON(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let list = try? JSONDecoder().decode([SiteConfig].self, from: data) else { return false }
        for var c in list {
            if let i = configs.firstIndex(where: { $0.id == c.id }) {
                configs[i] = c
            } else {
                c.id = UUID()
                configs.append(c)
            }
        }
        return true
    }

    /// 地址栏输入 → 网址；不像网址的内容当关键词用百度搜索
    static func resolveInput(_ input: String) -> URL? {
        let t = input.trimmed
        guard !t.isEmpty else { return nil }
        let lower = t.lowercased()

        // 已带协议
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let u = URL(string: t) { return u }
            if let enc = t.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let u = URL(string: enc) { return u }
        }

        // 像网址：没有空格，并且有点号（example.com）、是 localhost、或是 IP:端口
        let looksLikeURL: Bool = {
            if t.contains(" ") { return false }
            let hostPart = lower.split(separator: "/", maxSplits: 1).first.map(String.init) ?? lower
            let host = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
            if host == "localhost" { return true }
            guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return false }
            // 最后一段要是字母域名后缀或数字（IP）
            let tld = host.split(separator: ".").last.map(String.init) ?? ""
            return tld.count >= 2 || Int(tld) != nil
        }()

        if looksLikeURL {
            let s = "https://" + t
            if let u = URL(string: s) { return u }
            if let enc = s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
               let u = URL(string: enc) { return u }
        }

        // 搜索（设置里选的搜索引擎）
        return BrowserPrefs.searchEngine.url(for: t)
    }

    /// 用户没写 http:// 时自动补全
    static func fixURL(_ s: String) -> String {
        let t = s.trimmed
        if t.isEmpty { return t }
        if t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://") { return t }
        return "https://" + t
    }
}

/// 网页里被点中的元素信息
struct PickedElement: Identifiable {
    let id = UUID()
    var tag: String
    var selector: String
    var classSelector: String
    /// 点到的是播放器时，整个播放器外层的选择器
    var playerSelector: String
    var playerDesc: String
    var text: String
    var href: String
    var media: [MediaItem]
    var images: [String]
    var links: [LinkItem]

    struct MediaItem: Hashable {
        var kind: String   // video / audio / iframe（嵌入的播放页）
        var url: String
    }

    struct LinkItem: Hashable {
        var title: String
        var url: String
    }

    /// 把多选的多个元素合并成一份提取结果（去重）
    init(merging items: [PickedElement]) {
        func uniq<T: Hashable>(_ a: [T]) -> [T] {
            var seen = Set<T>()
            return a.filter { seen.insert($0).inserted }
        }
        tag = "多选 \(items.count) 个"
        selector = items.map(\.selector).joined(separator: ", ")
        classSelector = ""
        playerSelector = ""
        playerDesc = ""
        text = items.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        href = ""
        media = uniq(items.flatMap(\.media))
        images = uniq(items.flatMap(\.images))
        links = uniq(items.flatMap(\.links))
    }

    init?(dict: [String: Any]) {
        guard let sel = dict["selector"] as? String else { return nil }
        tag = dict["tag"] as? String ?? ""
        selector = sel
        classSelector = dict["classSelector"] as? String ?? ""
        playerSelector = dict["playerSelector"] as? String ?? ""
        playerDesc = dict["playerDesc"] as? String ?? ""
        text = dict["text"] as? String ?? ""
        href = dict["href"] as? String ?? ""
        images = dict["images"] as? [String] ?? []
        media = (dict["media"] as? [[String: Any]] ?? []).compactMap {
            guard let u = $0["url"] as? String, !u.isEmpty else { return nil }
            return MediaItem(kind: $0["kind"] as? String ?? "video", url: u)
        }
        links = (dict["links"] as? [[String: Any]] ?? []).compactMap {
            guard let u = $0["url"] as? String, !u.isEmpty else { return nil }
            return LinkItem(title: $0["title"] as? String ?? "", url: u)
        }
    }
}

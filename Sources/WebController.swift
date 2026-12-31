import Foundation
import UIKit
import WebKit
import Combine

enum InteractionMode: String, CaseIterable, Identifiable {
    case browse, pick, extract
    var id: String { rawValue }
    var title: String {
        switch self {
        case .browse: return "浏览"
        case .pick: return "选元素"
        case .extract: return "提取"
        }
    }
}

/// 避免 WKUserContentController 强引用导致内存泄漏
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}

final class WebController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let store: ConfigStore
    let translator = PageTranslator()
    let capture = CaptureStore()
    private let extScheme = ExtensionSchemeHandler()
    /// 请求把所有弹出的面板（抓包、设置等）关掉，回到浏览器。由 ContentView 设置
    var requestShowBrowser: (() -> Void)?
    let scripts = ScriptStore()
    let bookmarks = BookmarkStore()
    let history = HistoryStore()
    let downloads = DownloadStore()
    let ai = AIAgent()

    /// 所有标签页（窗口）
    @Published private(set) var tabs: [BrowserTab] = []
    @Published private(set) var currentIndex = 0
    var currentTab: BrowserTab { tabs[min(max(currentIndex, 0), tabs.count - 1)] }
    /// 当前标签页的网页
    var webView: WKWebView { currentTab.webView }
    /// 无痕标签页共用的临时数据（关掉 App 就没了）
    private var _privateStore: WKWebsiteDataStore?
    /// 无痕数据（第一次用到时才创建，创建后套上 SSH 代理设置）
    private var privateDataStore: WKWebsiteDataStore {
        if let s = _privateStore { return s }
        let s = WKWebsiteDataStore.nonPersistent()
        _privateStore = s
        MainActor.assumeIsolated { SSHManager.shared.applyBrowserProxy() }
        return s
    }
    var privateStoreIfCreated: WKWebsiteDataStore? { _privateStore }

    /// 屏幕底部的小提示（脚本 GM_notification 等）
    @Published var toast: String?
    /// 长按图片
    @Published var imagePress: ImagePress?
    /// 让地址栏获得焦点（新建空白标签页时）
    @Published var focusAddressToken = 0
    @Published var pageZoom: CGFloat = 1
    private var scriptsSub: AnyCancellable?
    private var downloadsSub: AnyCancellable?
    /// 正在打开的页面请求（用于抓包时补全请求方法/请求头）
    private var pendingNav: [String: (method: String, headers: [String: String], main: Bool)] = [:]

    @Published var mode: InteractionMode = .browse { didSet { pushState() } }
    @Published var filterOn: Bool = true { didSet { pushState() } }
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var pageTitle = ""
    @Published var currentURL: URL?
    @Published var matchCount = 0
    @Published var hiddenCount = 0
    @Published var canGoBack = false
    @Published var canGoForward = false

    /// 多选：连续点多个元素，最后一起处理
    @Published var multiSelect = false { didSet { pushState() } }
    @Published var selectedCount = 0

    /// 撤销记录（本次打开 App 期间）
    private var undoStack: [(selectors: [String], hidden: Bool)] = []
    @Published var canUndo = false

    /// 点选模式下选中的元素
    @Published var pickedForAdd: PickedElement?
    /// 提取模式下选中的元素
    @Published var pickedForExtract: PickedElement?

    private var observers: [NSKeyValueObservation] = []
    private var storeSub: AnyCancellable?
    private var trSub: AnyCancellable?

    init(store: ConfigStore) {
        self.store = store
        super.init()

        translator.web = self
        ai.web = self
        MainActor.assumeIsolated {
            SSHManager.shared.web = self
            SSHManager.shared.applyBrowserProxy()
            ExtensionStore.shared.web = self
            Hardening.shared.web = self
            ExtensionStore.shared.compileBlockers()
        }
        tabs = [makeTab(isPrivate: false)]
        bindCurrent()

        // 脚本有改动：所有标签页重新注入（刷新页面后生效）
        scriptsSub = scripts.$scripts
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reinstallAllTabs() }
        capture.onRecordingChanged = { [weak self] on in self?.captureToggled(on) }
        // 翻译状态变化时也刷新主界面（弹提示用）
        trSub = translator.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        downloadsSub = downloads.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        downloads.onEvent = { [weak self] msg in self?.showToast(msg) }

        // 配置被修改（设置页里编辑）时立即刷新当前页面的显示
        storeSub = store.$configs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.pushState() }
    }

    // MARK: - 标签页

    private func makeWebView(isPrivate: Bool) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.websiteDataStore = isPrivate ? privateDataStore : .default()   // 普通标签页保留登录状态/Cookie
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        // 让网站把它当成 Safari，否则有些站会提示“请在浏览器/App 中播放”
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"
        let ucc = config.userContentController
        ucc.add(WeakScriptHandler(self), name: "ev")
        ucc.add(WeakScriptHandler(self), name: "evcap")
        ucc.add(WeakScriptHandler(self), name: "evgm")
        ucc.add(WeakScriptHandler(self), name: "evext")
        // 扩展资源 kzext://
        config.setURLSchemeHandler(extScheme, forURLScheme: ExtensionSchemeHandler.scheme)
        // 安全防护开关
        MainActor.assumeIsolated { Hardening.shared.configure(config.preferences) }
        // 内容拦截规则（广告/恶意域名/扩展规则）
        MainActor.assumeIsolated { ContentBlocking.shared.apply(to: ucc) }

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.allowsBackForwardNavigationGestures = true
        wv.allowsLinkPreview = true          // 长按链接弹出菜单
        if #available(iOS 16.0, *) { wv.isFindInteractionEnabled = true }
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        wv.navigationDelegate = self
        wv.uiDelegate = self
        // 下拉刷新
        let rc = UIRefreshControl()
        rc.addTarget(self, action: #selector(handleRefresh(_:)), for: .valueChanged)
        wv.scrollView.refreshControl = rc
        return wv
    }

    private func makeTab(isPrivate: Bool) -> BrowserTab {
        let t = BrowserTab(webView: makeWebView(isPrivate: isPrivate), isPrivate: isPrivate)
        installScripts(for: nil, in: t.webView)
        return t
    }

    @objc private func handleRefresh(_ sender: UIRefreshControl) {
        guard let tab = tabs.first(where: { $0.webView.scrollView.refreshControl === sender }) else {
            sender.endRefreshing(); return
        }
        if let u = tab.webView.url { installScripts(for: u, in: tab.webView) }
        tab.webView.reload()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { sender.endRefreshing() }
    }

    func tab(for wv: WKWebView) -> BrowserTab? { tabs.first { $0.webView === wv } }

    /// 新建标签页
    @discardableResult
    func newTab(url: String? = nil, background: Bool = false, isPrivate: Bool? = nil) -> BrowserTab {
        let t = makeTab(isPrivate: isPrivate ?? false)
        let insertAt = min(currentIndex + 1, tabs.count)
        tabs.insert(t, at: insertAt)
        let hasScheme = url.map { $0.hasPrefix("data:") || $0.hasPrefix("about:") || $0.hasPrefix("blob:") } ?? false
        if let u = url, let fixed = URL(string: hasScheme ? u : ConfigStore.fixURL(u)) {
            installScripts(for: fixed, in: t.webView)
            t.webView.load(URLRequest(url: fixed))
        }
        if background {
            if insertAt <= currentIndex { currentIndex += 1 }
            showToast("已在新标签页打开")
        } else {
            select(insertAt)
            if url == nil { focusAddressToken += 1 }
        }
        saveTabs()
        return t
    }

    /// 新建标签页并加载一个带自定义请求头的请求（首个请求会带上这些头）
    @discardableResult
    func newTab(request: URLRequest, background: Bool = false) -> BrowserTab {
        let t = makeTab(isPrivate: false)
        let insertAt = min(currentIndex + 1, tabs.count)
        tabs.insert(t, at: insertAt)
        if let u = request.url { installScripts(for: u, in: t.webView) }
        t.webView.load(request)
        if background {
            if insertAt <= currentIndex { currentIndex += 1 }
            showToast("已在新标签页打开")
        } else {
            select(insertAt)
        }
        saveTabs()
        return t
    }

    /// 用一条请求的请求头（尤其是 Cookie）打开网页：把 Cookie 写进浏览器，免登录打开
    func openAuthenticated(url urlString: String, headers: [HeaderField], background: Bool = false) {
        guard let url = URL(string: urlString.trimmed), let host = url.host,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            showToast("网址不对，无法打开")
            return
        }
        let secure = url.scheme?.lowercased() == "https"
        // 1) 解析 Cookie 请求头，写进普通标签页用的 Cookie 仓库
        var cookies: [HTTPCookie] = []
        for h in headers where h.name.lowercased() == "cookie" {
            for pair in h.value.components(separatedBy: ";") {
                let kv = pair.trimmingCharacters(in: .whitespaces)
                guard let eq = kv.firstIndex(of: "="), eq != kv.startIndex else { continue }
                let name = String(kv[..<eq]).trimmingCharacters(in: .whitespaces)
                let value = String(kv[kv.index(after: eq)...])
                guard !name.isEmpty else { continue }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: name, .value: value, .domain: host, .path: "/",
                    .expires: Date(timeIntervalSinceNow: 60 * 60 * 24 * 30),
                ]
                if secure { props[.secure] = "TRUE" }
                if let c = HTTPCookie(properties: props) { cookies.append(c) }
                // 很多站的登录 Cookie 存在父域（.example.com），同时也写一份到父域
                if let parent = Self.parentDomain(host) {
                    props[.domain] = "." + parent
                    if let c2 = HTTPCookie(properties: props) { cookies.append(c2) }
                }
            }
        }
        // 2) 其他请求头（Authorization、Referer、User-Agent 等）附在首个请求上
        var req = URLRequest(url: url)
        let skip: Set<String> = ["cookie", "host", "content-length", "connection", "accept-encoding",
                                 "transfer-encoding", "keep-alive", "proxy-connection", "upgrade", "te"]
        for h in headers {
            let n = h.name.trimmingCharacters(in: .whitespaces)
            if n.isEmpty || n.hasPrefix(":") || skip.contains(n.lowercased()) { continue }
            req.setValue(h.value, forHTTPHeaderField: n)
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let group = DispatchGroup()
        for c in cookies { group.enter(); store.setCookie(c) { group.leave() } }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            if !background { self.requestShowBrowser?() }
            self.newTab(request: req, background: background)
            if !cookies.isEmpty { self.showToast("已带上 \(cookies.count / (Self.parentDomain(host) != nil ? 2 : 1)) 个 Cookie 打开") }
        }
    }

    /// 取父域：www.a.example.com → a.example.com（供 Cookie 用）；只有两段或是 IP 时返回 nil
    static func parentDomain(_ host: String) -> String? {
        if host.contains(":") || Int(host.replacingOccurrences(of: ".", with: "")) != nil { return nil }
        let parts = host.split(separator: ".")
        guard parts.count >= 3 else { return nil }
        return parts.dropFirst().joined(separator: ".")
    }

    func select(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index != currentIndex { takeSnapshot(of: currentTab) }
        currentIndex = index
        bindCurrent()
        saveTabs()
    }

    func select(id: UUID) {
        if let i = tabs.firstIndex(where: { $0.id == id }) { select(i) }
    }

    func closeTab(id: UUID) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let t = tabs[i]
        t.webView.stopLoading()
        t.webView.removeFromSuperview()
        tabs.remove(at: i)
        if tabs.isEmpty {
            tabs = [makeTab(isPrivate: false)]
            currentIndex = 0
            bindCurrent()
        } else if i < currentIndex {
            currentIndex -= 1
        } else if i == currentIndex {
            currentIndex = min(i, tabs.count - 1)
            bindCurrent()
        }
        saveTabs()
    }

    func closeAllTabs(privateOnly: Bool = false) {
        for t in tabs where !privateOnly || t.isPrivate { t.webView.stopLoading(); t.webView.removeFromSuperview() }
        tabs.removeAll { !privateOnly || $0.isPrivate }
        if tabs.isEmpty { tabs = [makeTab(isPrivate: false)] }
        currentIndex = min(currentIndex, tabs.count - 1)
        bindCurrent()
        saveTabs()
    }

    func takeSnapshot(of tab: BrowserTab, done: (() -> Void)? = nil) {
        guard tab.webView.window != nil, tab.webView.bounds.width > 0 else { done?(); return }
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = 300
        tab.webView.takeSnapshot(with: cfg) { img, _ in
            if let img = img { tab.snapshot = img }
            done?()
        }
    }

    /// 把界面状态切到当前标签页
    private func bindCurrent() {
        observers.forEach { $0.invalidate() }
        observers = []
        let wv = webView
        observers.append(wv.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async { if w === self?.webView { self?.progress = w.estimatedProgress } }
        })
        observers.append(wv.observe(\.title, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async {
                guard let self = self, w === self.webView else { return }
                self.pageTitle = w.title ?? ""
                if let u = w.url, !self.currentTab.isPrivate { self.history.updateTitle(url: u, title: self.pageTitle) }
            }
        })
        observers.append(wv.observe(\.url, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async {
                guard let self = self, w === self.webView else { return }
                self.currentURL = w.url
                self.pushState()
            }
        })
        observers.append(wv.observe(\.canGoBack, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async { if w === self?.webView { self?.canGoBack = w.canGoBack } }
        })
        observers.append(wv.observe(\.canGoForward, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async { if w === self?.webView { self?.canGoForward = w.canGoForward } }
        })
        observers.append(wv.observe(\.isLoading, options: [.new]) { [weak self] w, _ in
            DispatchQueue.main.async { if w === self?.webView { self?.isLoading = w.isLoading } }
        })
        progress = wv.estimatedProgress
        pageTitle = wv.title ?? ""
        currentURL = wv.url
        canGoBack = wv.canGoBack
        canGoForward = wv.canGoForward
        isLoading = wv.isLoading
        pageZoom = wv.pageZoom
        matchCount = 0
        hiddenCount = 0
        selectedCount = 0
        translator.tabSwitched()
        if let p = currentTab.pendingURL {
            currentTab.pendingURL = nil
            load(p)
        } else {
            pushState()
        }
    }

    // MARK: 保存/恢复标签页

    private func saveTabs() {
        let list = tabs.filter { !$0.isPrivate && !$0.displayURL.isEmpty }
        let urls = list.map { $0.displayURL }
        let cur = list.firstIndex { $0.id == currentTab.id } ?? 0
        UserDefaults.standard.set(urls, forKey: "ev.tabs")
        UserDefaults.standard.set(cur, forKey: "ev.tabIndex")
    }

    /// 启动时恢复上次的标签页；返回 false 表示没有可恢复的
    func restoreTabs() -> Bool {
        let urls = (UserDefaults.standard.stringArray(forKey: "ev.tabs") ?? []).filter { !$0.isEmpty }
        guard !urls.isEmpty else { return false }
        let cur = min(max(UserDefaults.standard.integer(forKey: "ev.tabIndex"), 0), urls.count - 1)
        var list: [BrowserTab] = []
        for u in urls {
            let t = makeTab(isPrivate: false)
            t.pendingURL = u
            list.append(t)
        }
        tabs = list
        currentIndex = cur
        bindCurrent()
        return true
    }

    private func reinstallAllTabs() {
        for t in tabs { installScripts(for: t.webView.url, in: t.webView) }
    }

    // MARK: - 加载

    func load(_ string: String) {
        let fixed = ConfigStore.fixURL(string)
        guard let url = URL(string: fixed) else { return }
        installScripts(for: url, in: webView)
        webView.load(URLRequest(url: url))
    }

    func reload() {
        if let u = webView.url { installScripts(for: u, in: webView) }
        webView.reload()
    }

    func goBack() { webView.goBack() }

    func goForward() { webView.goForward() }

    func go(to item: WKBackForwardListItem) {
        installScripts(for: item.url, in: webView)
        webView.go(to: item)
    }

    // MARK: 浏览器功能

    func toggleDesktop() {
        let t = currentTab
        t.desktop.toggle()
        t.webView.customUserAgent = t.desktop ? BrowserPrefs.desktopUserAgent : nil
        reload()
        showToast(t.desktop ? "已切换到桌面版网站" : "已切换到移动版网站")
        objectWillChange.send()
    }

    func setZoom(_ z: CGFloat) {
        let v = min(max(z, 0.5), 3)
        webView.pageZoom = v
        pageZoom = v
    }

    func findInPage() {
        if #available(iOS 16.0, *) {
            webView.findInteraction?.presentFindNavigator(showingReplace: false)
        } else {
            showToast("页内查找需要 iOS 16 或更新的系统")
        }
    }

    /// 嗅探当前页面里的所有图片/视频/音频（扫 DOM + 合并抓包到的媒体请求）
    func sniffMedia(_ completion: @escaping ([SniffedMedia]) -> Void) {
        webView.evaluateJavaScript(SnifferJS.scan) { [weak self] res, _ in
            var list: [SniffedMedia] = []
            var seen = Set<String>()
            func add(_ url: String, _ kind: String, from: String, w: Int = 0, h: Int = 0, note: String = "") {
                let u = url.trimmingCharacters(in: .whitespaces)
                guard u.count > 4, !u.hasPrefix("data:"), seen.insert(kind + "|" + u).inserted else { return }
                list.append(SniffedMedia(url: u, kind: kind, from: from, width: w, height: h, note: note))
            }
            if let s = res as? String, let d = s.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
                for o in arr {
                    let url = o["url"] as? String ?? ""
                    let kind = o["kind"] as? String ?? "image"
                    add(url, kind, from: "页面",
                        w: (o["w"] as? NSNumber)?.intValue ?? 0, h: (o["h"] as? NSNumber)?.intValue ?? 0,
                        note: (url.hasPrefix("blob:") ? "blob 为页面内部地址，无法直接下载；真正的源通常在下面「来自网络」里" : ""))
                }
            }
            // 合并抓包里的媒体请求（m3u8/mp4/图片等，blob 视频的真正来源一般在这里）
            if let self {
                for it in self.capture.items where it.url.hasPrefix("http") {
                    let low = it.url.lowercased()
                    let isVideo = it.type == .media || low.contains(".m3u8") || low.contains(".mp4") || low.contains(".m4s")
                        || low.contains(".ts") || low.contains(".flv") || low.contains(".webm")
                    let isAudio = low.contains(".mp3") || low.contains(".m4a") || low.contains(".aac") || low.contains(".wav") || low.contains(".ogg")
                    let isImage = it.type == .image
                    if isVideo { add(it.url, "video", from: "网络") }
                    else if isAudio { add(it.url, "audio", from: "网络") }
                    else if isImage { add(it.url, "image", from: "网络") }
                }
            }
            // m3u8/mp4 排前面，其次视频、图片
            list.sort { a, b in a.rank != b.rank ? a.rank < b.rank : a.from > b.from }
            DispatchQueue.main.async { completion(list) }
        }
    }

    func downloadURL(_ u: URL) {
        webView.startDownload(using: URLRequest(url: u)) { [weak self] d in
            self?.downloads.attach(d)
        }
    }

    // MARK: - 配置推送

    private func selectors(for url: URL?) -> [String] {
        guard let url = url else { return [] }
        // 合并所有命中的配置（含通配符/正则）的「只显示」选择器
        var out: [String] = []
        for c in store.matchingConfigs(for: url) where !c.selectors.isEmpty {
            for s in c.selectors where !out.contains(s) { out.append(s) }
        }
        return out
    }

    private func hiddenSelectors(for url: URL?) -> [String] {
        guard let url = url else { return [] }
        // 合并所有命中的配置（含通配符/正则）的「隐藏」选择器
        var out: [String] = []
        for c in store.matchingConfigs(for: url) where !c.hiddenSelectors.isEmpty {
            for s in c.hiddenSelectors where !out.contains(s) { out.append(s) }
        }
        return out
    }

    /// 页面开始加载前就写入配置，避免先闪出整页再隐藏
    private func installScripts(for url: URL?, in wv: WKWebView? = nil) {
        let target = wv ?? webView
        let ucc = target.configuration.userContentController
        ucc.removeAllUserScripts()
        let cfg = InjectedJS.configScript(selectors: selectors(for: url), hidden: hiddenSelectors(for: url),
                                          mode: mode.rawValue, filter: filterOn, multi: multiSelect)
        ucc.addUserScript(WKUserScript(source: cfg, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: InjectedJS.core, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // 长按图片
        ucc.addUserScript(WKUserScript(source: LongPressJS.source, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        // 抓包脚本：所有框架（包括 iframe），必须在网页自己的脚本之前运行
        ucc.addUserScript(WKUserScript(source: CaptureJS.config(on: capture.recording),
                                       injectionTime: .atDocumentStart, forMainFrameOnly: false))
        ucc.addUserScript(WKUserScript(source: CaptureJS.core, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // 安全防护：最先注入，禁用漏洞利用常用能力
        if let hard = Hardening.shared.injectedJS {
            ucc.addUserScript(WKUserScript(source: hard, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        // 谷歌扩展的内容脚本
        for (ext, sc) in ExtensionStore.shared.enabledScripts {
            let time: WKUserScriptInjectionTime = sc.runAt == "document_start" ? .atDocumentStart : .atDocumentEnd
            ucc.addUserScript(WKUserScript(source: ExtensionRuntime.wrapper(ext: ext, script: sc),
                                           injectionTime: time, forMainFrameOnly: !sc.allFrames))
        }
        // 用户脚本（每个脚本自己检查网址是否匹配）
        for sc in scripts.scripts where sc.enabled {
            let time: WKUserScriptInjectionTime = sc.runAt == .start ? .atDocumentStart : .atDocumentEnd
            ucc.addUserScript(WKUserScript(source: scripts.wrapperSource(sc), injectionTime: time,
                                           forMainFrameOnly: !sc.allFrames))
        }
    }

    /// 扩展/防护开关变化后，所有标签页重新注入脚本（刷新页面后生效）
    func reinstallExtensionScripts() {
        for t in tabs {
            if let u = t.webView.url { installScripts(for: u, in: t.webView) }
            else { installScripts(for: nil, in: t.webView) }
        }
    }

    /// 内容拦截规则编译完成后，重新套到所有标签页
    func refreshContentBlocking() {
        for t in tabs { ContentBlocking.shared.apply(to: t.webView.configuration.userContentController) }
    }

    // MARK: - 运行 JS

    /// 在当前页面运行一段函数体（可以 await，用 return 返回结果）
    func callJS(_ body: String, args: [String: Any] = [:]) async -> (value: Any?, error: String?) {
        await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                self.webView.callAsyncJavaScript(body, arguments: args, in: nil, in: .page) { result in
                    switch result {
                    case .success(let v): cont.resume(returning: (v, nil))
                    case .failure(let e): cont.resume(returning: (nil, WebController.jsErrorText(e)))
                    }
                }
            }
        }
    }

    static func jsErrorText(_ e: Error) -> String {
        let ns = e as NSError
        var msg = ns.userInfo["WKJavaScriptExceptionMessage"] as? String ?? ns.localizedDescription
        if let line = ns.userInfo["WKJavaScriptExceptionLineNumber"] as? Int { msg += "（第 \(line) 行）" }
        return msg
    }

    /// 控制台 / AI 运行任意 JS：先当表达式试（document.title 这种直接出结果），不行再当语句运行
    func runJS(_ code: String) async -> (ok: Bool, text: String) {
        let serialize = """
        if (__v === undefined) return '(undefined)';
        if (__v === null) return 'null';
        if (typeof __v === 'string') return __v;
        if (typeof Element !== 'undefined' && __v instanceof Element) return __v.outerHTML.slice(0, 20000);
        if (typeof NodeList !== 'undefined' && (__v instanceof NodeList || __v instanceof HTMLCollection))
          return Array.from(__v).map(function (e) { return e.outerHTML ? e.outerHTML.slice(0, 500) : String(e); }).join('\\n');
        try { var __s = JSON.stringify(__v, null, 2); return __s === undefined ? String(__v) : __s; } catch (e) { return String(__v); }
        """
        let asExpr = "const __v = await (async () => (\n\(code)\n))();\n" + serialize
        let r1 = await callJS(asExpr)
        if r1.error == nil { return (true, WebController.stringify(r1.value)) }
        if let e = r1.error, !e.contains("SyntaxError") && !e.contains("Unexpected") && !e.contains("Parse error") {
            return (false, e)
        }
        let asBody = "const __v = await (async () => {\n\(code)\n})();\n" + serialize
        let r2 = await callJS(asBody)
        if let e = r2.error { return (false, e) }
        return (true, WebController.stringify(r2.value))
    }

    static func stringify(_ v: Any?) -> String {
        guard let v = v, !(v is NSNull) else { return "null" }
        if let s = v as? String { return s }
        if JSONSerialization.isValidJSONObject(v),
           let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted]),
           let s = String(data: d, encoding: .utf8) { return s }
        return "\(v)"
    }

    /// 立即在当前页面运行某个脚本（不管 run-at）
    func runScriptNow(_ sc: UserScript) async -> String? {
        let r = await callJS(scripts.wrapperSource(sc, runNow: true) + "\nreturn true;")
        return r.error
    }

    func showToast(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if self?.toast == s { self?.toast = nil }
        }
    }

    // MARK: - GM_* 接口（来自用户脚本）

    private func handleGM(_ message: WKScriptMessage) {
        guard let d = message.body as? [String: Any], let op = d["op"] as? String else { return }
        switch op {
        case "setValue":
            if let id = d["id"] as? String, let k = d["key"] as? String {
                scripts.setValue(scriptID: id, key: k, json: d["value"] as? String ?? "null")
            }
        case "deleteValue":
            if let id = d["id"] as? String, let k = d["key"] as? String {
                scripts.setValue(scriptID: id, key: k, json: nil)
            }
        case "xhr":
            guard let cb = d["cb"] as? String, let url = d["url"] as? String else { return }
            let frame = message.frameInfo
            let sourceView = message.webView ?? webView
            let method = d["method"] as? String ?? "GET"
            let headers = (d["headers"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
            let body = d["data"] as? String
            let timeout = (d["timeout"] as? Double ?? 0) / 1000
            let anonymous = d["anonymous"] as? Bool ?? false
            let store = anonymous ? nil : sourceView.configuration.websiteDataStore.httpCookieStore
            let referer = sourceView.url?.absoluteString
            Task {
                let r = await NativeHTTP.request(url, method: method, headers: headers, body: body,
                                                 timeout: timeout, cookieStore: store, referer: referer)
                var obj: [String: Any] = ["status": r.status, "statusText": r.statusText, "text": r.text,
                                          "headers": r.headerText, "url": r.finalURL]
                if let e = r.error { obj["error"] = e }
                guard let data = try? JSONSerialization.data(withJSONObject: obj),
                      let json = String(data: data, encoding: .utf8) else { return }
                let js = "window.__evGMcb && window.__evGMcb(\(ScriptStore.jsString(cb)), \(json));"
                DispatchQueue.main.async {
                    sourceView.evaluateJavaScript(js, in: frame, in: .page, completionHandler: nil)
                }
            }
        case "open":
            if let u = d["url"] as? String { newTab(url: u, background: true, isPrivate: currentTab.isPrivate) }
        case "clipboard":
            UIPasteboard.general.string = d["text"] as? String ?? ""
            showToast("脚本已复制到剪贴板")
        case "notify":
            showToast(d["text"] as? String ?? "")
        case "error":
            if let id = d["id"] as? String, let u = UUID(uuidString: id) {
                scripts.lastErrors[u] = d["message"] as? String ?? "出错"
            }
        default:
            break
        }
    }

    // MARK: - 抓包

    private func captureToggled(_ on: Bool) {
        // 之后加载的页面/iframe 用新状态
        reinstallAllTabs()
        // 已打开的页面立即生效
        for t in tabs {
            t.webView.evaluateJavaScript("window.__evCap && window.__evCap.setOn && window.__evCap.setOn(\(on ? "true" : "false"));",
                                         completionHandler: nil)
        }
        if on, let u = webView.url, ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
            capture.addDocument(url: u, method: "GET", reqHeaders: [:], response: nil, isMainFrame: true,
                                note: "当前页面在开始抓包前已经打开，没有请求头/响应头。重新加载页面可以抓到完整信息。")
            attachDOM(for: u)
        }
    }

    private func attachDOM(for url: URL, in wv: WKWebView? = nil) {
        (wv ?? webView).evaluateJavaScript("document.documentElement ? document.documentElement.outerHTML : ''") { [weak self] r, _ in
            guard let html = r as? String, !html.isEmpty else { return }
            let clipped = html.count > 1_048_576 ? String(html.prefix(1_048_576)) + "\n…（已截断）" : html
            DispatchQueue.main.async { self?.capture.attachDocumentBody(url: url, html: clipped) }
        }
    }

    /// 把当前配置/模式推送给已打开的页面
    func pushState() {
        let js = InjectedJS.setCall(selectors: selectors(for: webView.url), hidden: hiddenSelectors(for: webView.url),
                                    mode: mode.rawValue, filter: filterOn, multi: multiSelect)
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func selectParent() {
        webView.evaluateJavaScript("window.__ev && window.__ev.parent();", completionHandler: nil)
    }

    func clearHighlight() {
        webView.evaluateJavaScript("window.__ev && window.__ev.unhighlight();", completionHandler: nil)
    }

    /// hidden: false = 只显示；true = 隐藏（去掉）
    func addSelectors(_ list: [String], hidden: Bool) {
        guard let url = webView.url else { return }
        let added = store.addSelectors(list, hidden: hidden, for: url)
        if !added.isEmpty {
            undoStack.append((added, hidden))
            canUndo = true
        }
        clearHighlight()
    }

    func addSelector(_ sel: String, hidden: Bool = false) {
        addSelectors([sel], hidden: hidden)
    }

    func undoLastSelector() {
        guard let url = webView.url, let last = undoStack.popLast() else { return }
        store.removeSelectors(last.selectors, hidden: last.hidden, for: url)
        canUndo = !undoStack.isEmpty
    }

    // MARK: - 多选

    func clearSelection() {
        webView.evaluateJavaScript("window.__ev && window.__ev.clearSelection();", completionHandler: nil)
    }

    /// 取出所有多选的元素
    func collectSelected(_ done: @escaping ([PickedElement]) -> Void) {
        webView.evaluateJavaScript("window.__ev ? window.__ev.collect() : '[]'") { result, _ in
            var items: [PickedElement] = []
            if let str = result as? String,
               let data = str.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                items = arr.compactMap { PickedElement(dict: $0) }
            }
            DispatchQueue.main.async { done(items) }
        }
    }

    /// 把多选的元素加入“只显示”或“隐藏”列表；播放器自动用整个播放器
    func applySelected(hidden: Bool) {
        collectSelected { [weak self] items in
            guard let self = self, !items.isEmpty else { return }
            let sels = items.map { (!hidden && !$0.playerSelector.isEmpty) ? $0.playerSelector : $0.selector }
            self.addSelectors(sels, hidden: hidden)
            self.clearSelection()
        }
    }

    /// 合并提取多选的元素
    func extractSelected() {
        collectSelected { [weak self] items in
            guard let self = self, !items.isEmpty else { return }
            self.pickedForExtract = items.count == 1 ? items[0] : PickedElement(merging: items)
        }
    }

    var currentConfig: SiteConfig? {
        guard let u = webView.url else { return nil }
        return store.config(for: u)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "evgm" {
            handleGM(message)
            return
        }
        if message.name == "evcap" {
            if let dict = message.body as? [String: Any] {
                capture.handle(dict, isMainFrame: message.frameInfo.isMainFrame)
            }
            return
        }
        if message.name == "evext" {
            guard let d = message.body as? [String: Any], d["op"] as? String == "set",
                  let id = d["id"] as? String, let key = d["key"] as? String else { return }
            ExtensionRuntime.setStorage(id, key: key, json: d["value"] as? String)
            return
        }
        guard let dict = message.body as? [String: Any], let type = dict["type"] as? String else { return }
        // 后台标签页的界面消息不处理
        if let mv = message.webView, mv !== webView { return }
        switch type {
        case "imgpress":
            guard let src = dict["src"] as? String, !src.isEmpty else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            imagePress = ImagePress(src: src, alt: dict["alt"] as? String ?? "", link: dict["link"] as? String ?? "")
        case "applied":
            matchCount = dict["count"] as? Int ?? 0
            hiddenCount = dict["hiddenCount"] as? Int ?? 0
        case "trNew":
            translator.pageHasNewText()
        case "selection":
            selectedCount = dict["count"] as? Int ?? 0
        case "picked":
            guard let el = PickedElement(dict: dict) else { return }
            if mode == .pick {
                pickedForAdd = el
            } else if mode == .extract {
                pickedForExtract = el
            }
        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        let navTab = self.tab(for: webView)
        preferences.preferredContentMode = (navTab?.desktop ?? false) ? .desktop : .mobile
        if let url = navigationAction.request.url {
            let scheme = url.scheme?.lowercased() ?? ""
            if !["http", "https", "about", "data", "blob", "file"].contains(scheme) {
                // tel:, mailto:, App 跳转等交给系统
                UIApplication.shared.open(url)
                decisionHandler(.cancel, preferences)
                return
            }
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download, preferences)
                return
            }
            let isMain = navigationAction.targetFrame?.isMainFrame ?? true
            // 所有点击的链接都在新标签页打开
            if BrowserPrefs.openAllInNewTab, webView === self.webView, isMain,
               navigationAction.navigationType == .linkActivated,
               ["http", "https"].contains(scheme), url.absoluteString != webView.url?.absoluteString {
                decisionHandler(.cancel, preferences)
                _ = newTab(url: url.absoluteString, background: false)
                return
            }
            if isMain {
                installScripts(for: url, in: webView)
                if webView === self.webView, capture.clearOnNavigate && navigationAction.navigationType != .other { capture.clear() }
            }
            if capture.recording, ["http", "https"].contains(scheme) {
                let req = navigationAction.request
                pendingNav[url.absoluteString] = (req.httpMethod ?? "GET", req.allHTTPHeaderFields ?? [:], isMain)
            }
        }
        decisionHandler(.allow, preferences)
    }

    /// 页面/iframe 的响应（抓包记录“文档”类型；不能显示的文件改成下载）
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if capture.recording, let url = navigationResponse.response.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            let p = pendingNav.removeValue(forKey: url.absoluteString)
            capture.addDocument(url: url,
                                method: p?.method ?? "GET",
                                reqHeaders: p?.headers ?? [:],
                                response: navigationResponse.response as? HTTPURLResponse,
                                isMainFrame: navigationResponse.isForMainFrame)
        }
        if pendingNav.count > 200 { pendingNav.removeAll() }
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if navigationResponse.isForMainFrame && (!navigationResponse.canShowMIMEType || disposition.hasPrefix("attachment")) {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        downloads.attach(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        downloads.attach(download)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoading = true
        translator.pageWillChange()
        matchCount = 0
        hiddenCount = 0
        selectedCount = 0
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.scrollView.refreshControl?.endRefreshing()
        let doneTab = self.tab(for: webView)
        if let u = webView.url, doneTab?.isPrivate == false {
            history.record(url: u, title: webView.title ?? "")
        }
        if capture.recording, let u = webView.url { attachDOM(for: u, in: webView) }
        saveTabs()
        guard webView === self.webView else { return }
        isLoading = false
        translator.pageDidLoad()
        if let u = webView.url, ["http", "https"].contains(u.scheme?.lowercased() ?? ""), doneTab?.isPrivate == false {
            store.lastURL = u.absoluteString
        }
        pushState()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        webView.scrollView.refreshControl?.endRefreshing()
        if webView === self.webView { isLoading = false }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        webView.scrollView.refreshControl?.endRefreshing()
        if webView === self.webView { isLoading = false }
        let ns = error as NSError
        // 取消、被新的跳转打断、交给下载处理的都不提示
        if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && [102, 204].contains(ns.code)) { return }
        guard webView === self.webView else { return }
        if TLSTrust.isTLSError(error), let url = TLSTrust.failingURL(error) ?? webView.url, let host = url.host,
           !TLSTrust.isAllowed(host) {
            askCertificate(url: url, host: host, error: error, in: webView)
        } else {
            showToast("打不开：" + TLSTrust.describe(error))
        }
    }

    /// 证书无效时和 Safari 一样提示，可以「仍然访问」
    private func askCertificate(url: URL, host: String, error: Error, in webView: WKWebView) {
        guard let top = UIHelpers.topViewController() else { return }
        let a = UIAlertController(
            title: "此连接不是私密连接",
            message: "\(host) 的 HTTPS 证书无效或握手失败（\(TLSTrust.describe(error))）。\n\n如果这是你自己的测试服务器、内网设备，或者正在用 Burp / Charles 抓包，可以选择仍然访问；否则可能有人在冒充这个网站。",
            preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "返回", style: .cancel))
        a.addAction(UIAlertAction(title: "仍然访问 \(host)", style: .destructive) { [weak self, weak webView] _ in
            TLSTrust.addException(host)
            guard let webView else { return }
            self?.installScripts(for: url, in: webView)
            webView.load(URLRequest(url: url))
        })
        top.present(a, animated: true)
    }

    /// 服务器证书校验：默认交给系统；用户选过「仍然访问」的网站或设置里打开了忽略证书错误时放行
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let r = TLSTrust.evaluate(challenge)
        completionHandler(r.0, r.1)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    // MARK: - WKUIDelegate

    /// target="_blank" / window.open：在新标签页打开（设置里可改成当前页）
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            let priv = self.tab(for: webView)?.isPrivate ?? false
            if BrowserPrefs.blankLinksInNewTab {
                newTab(url: url.absoluteString, background: false, isPrivate: priv)
            } else {
                installScripts(for: url, in: webView)
                webView.load(URLRequest(url: url))
            }
        }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let t = self.tab(for: webView) { closeTab(id: t.id) }
    }

    /// 长按链接的菜单
    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard mode == .browse, let url = elementInfo.linkURL else {
            completionHandler(nil)
            return
        }
        let priv = self.tab(for: webView)?.isPrivate ?? false
        let config = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self = self else { return nil }
            var open: [UIAction] = [
                UIAction(title: "在新标签页打开", image: UIImage(systemName: "plus.square.on.square")) { _ in
                    self.newTab(url: url.absoluteString, background: false, isPrivate: priv)
                },
                UIAction(title: "在后台标签页打开", image: UIImage(systemName: "square.on.square")) { _ in
                    self.newTab(url: url.absoluteString, background: true, isPrivate: priv)
                },
                UIAction(title: "在当前页打开", image: UIImage(systemName: "arrow.up.right.square")) { _ in
                    self.installScripts(for: url, in: webView)
                    webView.load(URLRequest(url: url))
                },
            ]
            if !priv {
                open.append(UIAction(title: "在无痕标签页打开", image: UIImage(systemName: "eye.slash")) { _ in
                    self.newTab(url: url.absoluteString, background: false, isPrivate: true)
                })
            }
            let other: [UIAction] = [
                UIAction(title: "复制链接", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.url = url
                    self.showToast("已复制链接")
                },
                UIAction(title: "加入收藏夹", image: UIImage(systemName: "star")) { _ in
                    let b = Bookmark(title: url.host ?? url.absoluteString, url: url.absoluteString,
                                     folder: self.bookmarks.folders.first ?? BookmarkStore.defaultFolder)
                    if self.bookmarks.find(url: url) == nil { self.bookmarks.upsert(b) }
                    self.showToast("已加入收藏夹")
                },
                UIAction(title: "下载链接文件", image: UIImage(systemName: "arrow.down.circle")) { _ in
                    self.downloadURL(url)
                },
                UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    UIHelpers.share([url])
                },
                UIAction(title: "用 Safari 打开", image: UIImage(systemName: "safari")) { _ in
                    UIApplication.shared.open(url)
                },
            ]
            return UIMenu(title: url.absoluteString, children: [
                UIMenu(title: "", options: .displayInline, children: open),
                UIMenu(title: "", options: .displayInline, children: other),
            ])
        }
        completionHandler(config)
    }

    // 网页弹窗（alert / confirm / prompt）
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard webView === self.webView, let top = UIHelpers.topViewController() else { completionHandler(); return }
        let a = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        top.present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard webView === self.webView, let top = UIHelpers.topViewController() else { completionHandler(false); return }
        let a = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler(true) })
        top.present(a, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard webView === self.webView, let top = UIHelpers.topViewController() else { completionHandler(nil); return }
        let a = UIAlertController(title: frame.request.url?.host, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler(a.textFields?.first?.text ?? "") })
        top.present(a, animated: true)
    }
}

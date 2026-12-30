import Foundation
import UIKit
import WebKit
import Combine

// MARK: - 标签页（窗口）

final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    let webView: WKWebView
    let isPrivate: Bool
    @Published var title = ""
    @Published var url: URL?
    /// 恢复的标签页：第一次切换到它时才加载，省流量和内存
    var pendingURL: String?
    var snapshot: UIImage?
    /// 请求桌面版网站
    var desktop = false
    private var observers: [NSKeyValueObservation] = []

    init(webView: WKWebView, isPrivate: Bool) {
        self.webView = webView
        self.isPrivate = isPrivate
        super.init()
        observers.append(webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async { self?.title = wv.title ?? "" }
        })
        observers.append(webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            DispatchQueue.main.async { self?.url = wv.url }
        })
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let h = url?.host { return h }
        if let p = pendingURL { return URL(string: p)?.host ?? p }
        return isPrivate ? "无痕标签页" : "新标签页"
    }

    var displayURL: String { url?.absoluteString ?? pendingURL ?? "" }
}

// MARK: - 搜索引擎 / 浏览器偏好

enum SearchEngine: String, CaseIterable, Identifiable {
    case baidu, bing, google, sogou, duckduckgo
    var id: String { rawValue }
    var name: String {
        switch self {
        case .baidu: return "百度"
        case .bing: return "必应"
        case .google: return "Google"
        case .sogou: return "搜狗"
        case .duckduckgo: return "DuckDuckGo"
        }
    }

    func url(for q: String) -> URL? {
        var c: URLComponents
        switch self {
        case .baidu: c = URLComponents(string: "https://www.baidu.com/s")!; c.queryItems = [URLQueryItem(name: "wd", value: q)]
        case .bing: c = URLComponents(string: "https://www.bing.com/search")!; c.queryItems = [URLQueryItem(name: "q", value: q)]
        case .google: c = URLComponents(string: "https://www.google.com/search")!; c.queryItems = [URLQueryItem(name: "q", value: q)]
        case .sogou: c = URLComponents(string: "https://www.sogou.com/web")!; c.queryItems = [URLQueryItem(name: "query", value: q)]
        case .duckduckgo: c = URLComponents(string: "https://duckduckgo.com/")!; c.queryItems = [URLQueryItem(name: "q", value: q)]
        }
        return c.url
    }
}

enum BrowserPrefs {
    static var searchEngine: SearchEngine {
        get { SearchEngine(rawValue: UserDefaults.standard.string(forKey: "ev.searchEngine") ?? "") ?? .baidu }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "ev.searchEngine") }
    }

    /// 网页要求在新窗口打开的链接（target=_blank）：true 新标签页，false 当前页
    static var blankLinksInNewTab: Bool {
        get { UserDefaults.standard.object(forKey: "ev.blankNewTab") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ev.blankNewTab") }
    }

    /// 所有点击的链接都在新标签页打开
    static var openAllInNewTab: Bool {
        get { UserDefaults.standard.bool(forKey: "ev.openAllNewTab") }
        set { UserDefaults.standard.set(newValue, forKey: "ev.openAllNewTab") }
    }

    /// 用内置网页播放器（不走系统 AVKit）
    static var webPlayer: Bool {
        get { UserDefaults.standard.object(forKey: "ev.webPlayer") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "ev.webPlayer") }
    }

    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
}

// MARK: - 历史记录

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var url: String
    var title: String
    var date: Date

    var host: String { URL(string: url)?.host ?? url }
}

final class HistoryStore: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = []   // 最新的在最前面
    private let fileURL: URL
    private var saveWork: DispatchWorkItem?
    private let maxEntries = 100000

    init() {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        fileURL = dir.appendingPathComponent("history.json")
        if let d = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([HistoryEntry].self, from: d) {
            entries = list
        }
    }

    /// 记录一次访问；同一网址 30 分钟内重复访问只更新时间和标题
    func record(url: URL, title: String) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        let u = url.absoluteString
        if let i = entries.firstIndex(where: { $0.url == u }), Date().timeIntervalSince(entries[i].date) < 1800 {
            var e = entries.remove(at: i)
            e.date = Date()
            if !title.isEmpty { e.title = title }
            entries.insert(e, at: 0)
        } else {
            entries.insert(HistoryEntry(url: u, title: title, date: Date()), at: 0)
        }
        if entries.count > maxEntries { entries.removeLast(entries.count - maxEntries) }
        scheduleSave()
    }

    /// 网页标题加载出来后补上
    func updateTitle(url: URL, title: String) {
        guard !title.isEmpty, let i = entries.firstIndex(where: { $0.url == url.absoluteString }),
              Date().timeIntervalSince(entries[i].date) < 1800, entries[i].title != title else { return }
        entries[i].title = title
        scheduleSave()
    }

    func delete(_ id: UUID) {
        entries.removeAll { $0.id == id }
        scheduleSave()
    }

    /// 清除某个时间之后的记录（nil = 全部）
    func clear(since: Date?) {
        if let s = since { entries.removeAll { $0.date >= s } } else { entries.removeAll() }
        scheduleSave()
    }

    func search(_ q: String, limit: Int = 50) -> [HistoryEntry] {
        let t = q.trimmed
        guard !t.isEmpty else { return Array(entries.prefix(limit)) }
        var out: [HistoryEntry] = []
        var seen = Set<String>()
        for e in entries where e.title.localizedCaseInsensitiveContains(t) || e.url.localizedCaseInsensitiveContains(t) {
            if seen.insert(e.url).inserted { out.append(e) }
            if out.count >= limit { break }
        }
        return out
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = entries
        let url = fileURL
        let w = DispatchWorkItem {
            if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) }
        }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1, execute: w)
    }
}

// MARK: - 下载

final class DownloadItem: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    @Published var filename: String
    @Published var sourceURL: String
    @Published var progress: Double = 0
    @Published var state: State = .downloading
    @Published var fileURL: URL?
    @Published var bytes: Int64 = 0
    let date = Date()
    var download: WKDownload?
    var progressObs: NSKeyValueObservation?

    enum State: Equatable { case downloading, finished, failed(String), cancelled }

    init(filename: String, sourceURL: String) {
        self.filename = filename
        self.sourceURL = sourceURL
    }
}

final class DownloadStore: NSObject, ObservableObject, WKDownloadDelegate {
    @Published private(set) var items: [DownloadItem] = []
    var onEvent: ((String) -> Void)?

    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("下载", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    override init() {
        super.init()
        // 之前下载好的文件
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: DownloadStore.folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) {
            let sorted = files.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            items = sorted.map { f in
                let it = DownloadItem(filename: f.lastPathComponent, sourceURL: "")
                it.fileURL = f
                it.state = .finished
                it.progress = 1
                it.bytes = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                return it
            }
        }
    }

    var activeCount: Int { items.filter { $0.state == .downloading }.count }

    func attach(_ download: WKDownload) {
        download.delegate = self
        let it = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "下载",
                              sourceURL: download.originalRequest?.url?.absoluteString ?? "")
        it.download = download
        it.progressObs = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak it] p, _ in
            DispatchQueue.main.async {
                it?.progress = p.fractionCompleted
                it?.bytes = p.completedUnitCount
            }
        }
        items.insert(it, at: 0)
        onEvent?("开始下载")
    }

    private func item(for d: WKDownload) -> DownloadItem? { items.first { $0.download === d } }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let name = suggestedFilename.isEmpty ? (response.url?.lastPathComponent ?? "下载") : suggestedFilename
        let dest = DownloadStore.uniqueURL(for: name)
        DispatchQueue.main.async {
            self.item(for: download)?.filename = dest.lastPathComponent
            self.item(for: download)?.fileURL = dest
        }
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        DispatchQueue.main.async {
            guard let it = self.item(for: download) else { return }
            it.state = .finished
            it.progress = 1
            it.download = nil
            if let f = it.fileURL { it.bytes = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            self.objectWillChange.send()
            self.onEvent?("下载完成：\(it.filename)")
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        DispatchQueue.main.async {
            guard let it = self.item(for: download) else { return }
            if (error as NSError).code == NSURLErrorCancelled { it.state = .cancelled }
            else { it.state = .failed(error.localizedDescription) }
            it.download = nil
            self.objectWillChange.send()
            self.onEvent?("下载失败：\(it.filename)")
        }
    }

    func cancel(_ it: DownloadItem) {
        it.download?.cancel { _ in }
        it.state = .cancelled
    }

    func delete(_ it: DownloadItem) {
        if it.state == .downloading { it.download?.cancel { _ in } }
        if let f = it.fileURL { try? FileManager.default.removeItem(at: f) }
        items.removeAll { $0.id == it.id }
    }

    static func uniqueURL(for name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "_")
        var url = folder.appendingPathComponent(safe)
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            n += 1
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
        }
        return url
    }
}

// MARK: - 长按图片（链接由系统菜单处理）

struct ImagePress: Identifiable {
    let id = UUID()
    let src: String
    let alt: String
    let link: String
}

enum LongPressJS {
    /// 在所有框架运行：长按图片时通知 App（链接交给系统的长按菜单）
    static let source = #"""
(function () {
  if (window.__evLP) return;
  window.__evLP = true;
  var st = document.createElement('style');
  st.textContent = 'img:not(a img){-webkit-touch-callout:none !important;}';
  (document.head || document.documentElement).appendChild(st);
  var timer = null, sx = 0, sy = 0;
  function cancel() { if (timer) { clearTimeout(timer); timer = null; } }
  function imgAt(t) {
    var el = t && t.nodeType === 1 ? t : (t && t.parentElement);
    if (!el) return null;
    if (el.tagName === 'IMG') return el;
    var img = el.closest && el.closest('picture') ? el.closest('picture').querySelector('img') : null;
    return img;
  }
  document.addEventListener('touchstart', function (e) {
    cancel();
    if (e.touches.length !== 1) return;
    if (window.__ev && window.__ev.mode && window.__ev.mode !== 'browse') return;
    var img = imgAt(e.target);
    if (!img || img.closest('a[href]')) return;
    sx = e.touches[0].clientX; sy = e.touches[0].clientY;
    timer = setTimeout(function () {
      timer = null;
      var src = img.currentSrc || img.src || img.getAttribute('data-src') || '';
      if (!src) return;
      try { src = new URL(src, location.href).href; } catch (x) {}
      try { window.webkit.messageHandlers.ev.postMessage({ type: 'imgpress', src: src, alt: img.alt || '', link: '' }); } catch (x) {}
    }, 550);
  }, { passive: true, capture: true });
  document.addEventListener('touchmove', function (e) {
    if (!timer) return;
    var t = e.touches[0];
    if (Math.abs(t.clientX - sx) > 10 || Math.abs(t.clientY - sy) > 10) cancel();
  }, { passive: true, capture: true });
  document.addEventListener('touchend', cancel, { passive: true, capture: true });
  document.addEventListener('touchcancel', cancel, { passive: true, capture: true });
})();
"""#
}

// MARK: - 小工具

enum UIHelpers {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController, !p.isBeingDismissed { vc = p }
        return vc
    }

    static func share(_ items: [Any]) {
        guard let top = topViewController() else { return }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 60, width: 1, height: 1)
        }
        top.present(vc, animated: true)
    }

    /// 下载图片（带网页 Cookie 和 Referer）
    static func loadImage(_ src: String, webView: WKWebView?) async -> UIImage? {
        if src.hasPrefix("data:"), let comma = src.firstIndex(of: ","),
           let d = Data(base64Encoded: String(src[src.index(after: comma)...])) {
            return UIImage(data: d)
        }
        guard let u = URL(string: src) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 30)
        req.setValue(NativeHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        if let r = await MainActor.run(body: { webView?.url?.absoluteString }) { req.setValue(r, forHTTPHeaderField: "Referer") }
        let store = await MainActor.run(body: { webView?.configuration.websiteDataStore.httpCookieStore })
        let jar = await NativeHTTP.cookies(for: u, store: store)
        for (k, v) in HTTPCookie.requestHeaderFields(with: jar) { req.setValue(v, forHTTPHeaderField: k) }
        guard let res = try? await SSHManager.urlSession.data(for: req, delegate: TLSTrust.Delegate()) else { return nil }
        return UIImage(data: res.0)
    }
}

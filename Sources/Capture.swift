import Foundation
import Combine
import PacketImport

// MARK: - 类型

enum CaptureType: String, CaseIterable, Identifiable, Codable {
    case document, xhr, script, css, image, media, font, websocket, other
    var id: String { rawValue }

    var title: String {
        switch self {
        case .document: return "文档"
        case .xhr: return "XHR/Fetch"
        case .script: return "JS"
        case .css: return "CSS"
        case .image: return "图片"
        case .media: return "媒体"
        case .font: return "字体"
        case .websocket: return "WebSocket"
        case .other: return "其他"
        }
    }

    var icon: String {
        switch self {
        case .document: return "doc.richtext"
        case .xhr: return "arrow.left.arrow.right"
        case .script: return "curlybraces"
        case .css: return "paintbrush"
        case .image: return "photo"
        case .media: return "play.rectangle"
        case .font: return "textformat"
        case .websocket: return "bolt.horizontal"
        case .other: return "questionmark.square"
        }
    }

    /// 根据来源、网址后缀、MIME 判断类型
    static func classify(initiator: String?, url: String, mime: String, fallback: CaptureType) -> CaptureType {
        let m = mime.lowercased()
        let path = (URL(string: url)?.path ?? url).lowercased()
        let ext = (path as NSString).pathExtension

        if m.hasPrefix("video/") || m.hasPrefix("audio/") || m.contains("mpegurl") || m.contains("dash+xml")
            || ["mp4", "m4v", "mov", "webm", "m3u8", "ts", "m4s", "mpd", "mp3", "m4a", "aac", "wav", "flac", "ogg", "opus"].contains(ext) {
            return .media
        }
        if m.hasPrefix("image/") || ["png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "bmp", "avif", "heic"].contains(ext) {
            return .image
        }
        if m.contains("font") || ["woff", "woff2", "ttf", "otf", "eot"].contains(ext) { return .font }

        switch initiator ?? "" {
        case "img", "image", "input": return .image
        case "video", "audio", "track": return .media
        case "script": return .script
        case "css": return ext == "css" ? .css : (fallback == .other ? .image : fallback) // css 里引用的多是图片/字体
        case "iframe", "frame", "navigation": return .document
        default: break
        }
        if m.contains("javascript") || ext == "js" || ext == "mjs" { return .script }
        if m.contains("text/css") || ext == "css" { return .css }
        if initiator == "link" { return .other }
        return fallback
    }
}

struct HeaderField: Hashable {
    var name: String
    var value: String
}

struct WSMessage: Identifiable, Hashable {
    let id = UUID()
    var dir: String     // in / out / close / error
    var data: String
    var time: Date
}

struct CaptureItem: Identifiable {
    let id: String
    var seq: Int
    var type: CaptureType
    var method: String
    var url: String
    var status: Int = 0
    var statusText: String = ""
    var mime: String = ""
    var reqHeaders: [HeaderField] = []
    var resHeaders: [HeaderField] = []
    var reqBody: String?
    var resBody: String?
    var size: Int?
    var duration: Int?          // 毫秒
    var start: Date
    var frame: String = "main"
    var error: String?
    var note: String?
    var ws: [WSMessage] = []
    var finished = false

    var host: String { URL(string: url)?.host ?? "" }

    var shortPath: String {
        guard let u = URL(string: url) else { return url }
        var p = u.path.isEmpty ? "/" : u.path
        if let q = u.query, !q.isEmpty { p += "?" + q }
        return p
    }

    var mediaURL: URL? {
        type == .media ? URL(string: url) : nil
    }
}

struct SearchHit {
    var field: String
    var snippet: String
}

// MARK: - 抓包数据

final class CaptureStore: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var items: [CaptureItem] = []

    @Published var query = "" { didSet { scheduleSearch() } }
    @Published var typeFilter: Set<CaptureType> {
        didSet { UserDefaults.standard.set(typeFilter.map(\.rawValue), forKey: "ev.capTypes") }
    }
    /// true = 搜索所有数据包（不管类型勾选）；false = 只在勾选的类型里搜
    @Published var searchAllTypes = true
    @Published var newestFirst = true
    @Published var clearOnNavigate = false

    @Published private(set) var hits: [String: SearchHit] = [:]
    @Published private(set) var searching = false
    /// 从「文件」App / 分享打开的数据包，等抓包窗口来处理
    @Published var pendingImport: [(String, Result<ImportResult, Error>)]?

    /// 开始/停止时通知网页
    var onRecordingChanged: ((Bool) -> Void)?

    private var buffer: [CaptureItem] = []
    private var index: [String: Int] = [:]
    private var seq = 0
    private var flushPending = false
    private var searchGen = 0
    private let maxItems = 20000

    init() {
        if let saved = UserDefaults.standard.array(forKey: "ev.capTypes") as? [String] {
            let s = Set(saved.compactMap(CaptureType.init(rawValue:)))
            typeFilter = s.isEmpty ? Set(CaptureType.allCases) : s
        } else {
            typeFilter = Set(CaptureType.allCases)
        }
    }

    // MARK: 控制

    func setRecording(_ on: Bool) {
        guard on != recording else { return }
        recording = on
        onRecordingChanged?(on)
    }

    func clear() {
        buffer.removeAll()
        index.removeAll()
        items = []
        hits = [:]
    }

    // MARK: 查询（给界面用）

    var visible: [CaptureItem] {
        let q = query.trimmed
        var list: [CaptureItem]
        if q.isEmpty {
            list = items.filter { typeFilter.contains($0.type) }
        } else {
            list = items.filter { item in
                guard hits[item.id] != nil else { return false }
                return searchAllTypes || typeFilter.contains(item.type)
            }
        }
        if newestFirst { list.reverse() }
        return list
    }

    func count(of type: CaptureType) -> Int {
        items.reduce(0) { $0 + ($1.type == type ? 1 : 0) }
    }

    func item(_ id: String) -> CaptureItem? {
        guard let i = index[id], i < buffer.count else { return items.first { $0.id == id } }
        return buffer[i]
    }

    // MARK: 接收网页消息

    func handle(_ d: [String: Any], isMainFrame: Bool) {
        guard let k = d["k"] as? String, let id = d["id"] as? String else { return }
        switch k {
        case "req":
            guard recording else { return }
            let t = d["type"] as? String ?? "xhr"
            let type: CaptureType = t == "websocket" ? .websocket : (t == "beacon" ? .other : .xhr)
            var item = CaptureItem(id: id, seq: nextSeq(), type: type,
                                   method: (d["method"] as? String ?? "GET").uppercased(),
                                   url: d["url"] as? String ?? "",
                                   start: date(d["t"]))
            item.reqHeaders = headers(d["reqHeaders"])
            item.reqBody = d["reqBody"] as? String
            item.frame = d["frame"] as? String ?? (isMainFrame ? "main" : "iframe")
            if t == "beacon" {
                item.note = "sendBeacon（不返回响应）"
                item.finished = true
            }
            append(item)

        case "res":
            update(id) { item in
                if let s = d["status"] as? Int { item.status = s }
                if let s = d["statusText"] as? String { item.statusText = s }
                if let h = d["resHeaders"] { item.resHeaders = self.headers(h) }
                if let m = d["mime"] as? String { item.mime = m }
                if let u = d["url"] as? String, !u.isEmpty { item.url = u }
                if let b = d["body"] as? String { item.resBody = b }
                if let s = d["size"] as? Int { item.size = s }
                if let t = d["dur"] as? Int { item.duration = t }
                if let e = d["error"] as? String { item.error = e }
                if item.type == .xhr {
                    let c = CaptureType.classify(initiator: nil, url: item.url, mime: item.mime, fallback: .xhr)
                    if c == .media || c == .image { item.type = c }
                }
                if item.type != .websocket { item.finished = true }
            }

        case "err":
            update(id) { item in
                item.error = d["error"] as? String ?? "请求失败"
                if let t = d["dur"] as? Int { item.duration = t }
                item.finished = true
            }

        case "ws":
            let msg = WSMessage(dir: d["dir"] as? String ?? "in", data: d["data"] as? String ?? "", time: date(d["t"]))
            if index[id] == nil {
                // 连接在开始抓包前就建立了
                guard recording else { return }
                var item = CaptureItem(id: id, seq: nextSeq(), type: .websocket, method: "WS",
                                       url: d["url"] as? String ?? "", start: msg.time)
                item.frame = d["frame"] as? String ?? "main"
                item.note = "连接建立于开始抓包之前"
                append(item)
            }
            update(id) { item in
                if item.ws.count < 5000 { item.ws.append(msg) }
                if msg.dir == "close" { item.finished = true }
            }

        case "res-only":
            guard recording else { return }
            let url = d["url"] as? String ?? ""
            let initiator = d["initiator"] as? String
            var item = CaptureItem(id: id, seq: nextSeq(),
                                   type: CaptureType.classify(initiator: initiator, url: url, mime: "", fallback: .other),
                                   method: "GET", url: url, start: date(d["t"]))
            item.status = d["status"] as? Int ?? 0
            let size = d["size"] as? Int ?? 0
            item.size = size > 0 ? size : nil
            item.duration = d["dur"] as? Int
            item.frame = d["frame"] as? String ?? "main"
            item.finished = true
            item.note = "由浏览器资源记录获得（来源：\(initiator ?? "未知")），无法读取请求头和内容"
            append(item)

        default:
            break
        }
    }

    /// 页面跳转（文档）请求
    func addDocument(url: URL, method: String, reqHeaders: [String: String],
                     response: HTTPURLResponse?, isMainFrame: Bool, note: String? = nil) {
        guard recording else { return }
        var item = CaptureItem(id: "doc-\(UUID().uuidString)", seq: nextSeq(), type: .document,
                               method: method, url: url.absoluteString, start: Date())
        item.reqHeaders = reqHeaders.map { HeaderField(name: $0.key, value: $0.value) }.sorted { $0.name < $1.name }
        if let r = response {
            item.status = r.statusCode
            item.statusText = HTTPURLResponse.localizedString(forStatusCode: r.statusCode)
            item.resHeaders = r.allHeaderFields.map { HeaderField(name: "\($0.key)", value: "\($0.value)") }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            item.mime = r.mimeType ?? ""
            if r.expectedContentLength > 0 { item.size = Int(r.expectedContentLength) }
            if item.mime.hasPrefix("video/") || item.mime.hasPrefix("audio/") { item.type = .media }
        }
        item.frame = isMainFrame ? "main" : "iframe"
        item.finished = response != nil
        item.note = note
        append(item)
    }

    /// 把页面 DOM 附到最近一条同网址的文档记录上
    func attachDocumentBody(url: URL, html: String) {
        let u = url.absoluteString
        guard let i = buffer.lastIndex(where: { $0.type == .document && $0.url == u }) else { return }
        update(buffer[i].id) { item in
            item.resBody = html
            item.finished = true
            if item.note == nil { item.note = "响应内容为页面加载完成后的 DOM（WKWebView 无法读取原始 HTML）" }
        }
    }

    // MARK: 导入 / 重放（不管是否在抓包都加进来）

    @discardableResult
    func addItems(_ list: [CaptureItem]) -> Int {
        for var it in list {
            it.seq = nextSeq()
            append(it)
        }
        return list.count
    }

    func addItem(_ item: CaptureItem) { addItems([item]) }

    // MARK: 内部

    private func nextSeq() -> Int { seq += 1; return seq }

    private func date(_ v: Any?) -> Date {
        if let n = v as? NSNumber, n.doubleValue > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: n.doubleValue / 1000)
        }
        return Date()
    }

    private func headers(_ v: Any?) -> [HeaderField] {
        guard let d = v as? [String: Any] else { return [] }
        return d.map { HeaderField(name: $0.key, value: "\($0.value)") }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    private func append(_ item: CaptureItem) {
        if buffer.count >= maxItems {
            buffer.removeFirst(2000)
            index = Dictionary(uniqueKeysWithValues: buffer.enumerated().map { ($1.id, $0) })
        }
        index[item.id] = buffer.count
        buffer.append(item)
        scheduleFlush()
    }

    private func update(_ id: String, _ change: (inout CaptureItem) -> Void) {
        guard let i = index[id], i < buffer.count else { return }
        change(&buffer[i])
        scheduleFlush()
    }

    /// 按需加载响应内容（重新请求一次，带上登录 Cookie）后填进去
    func fillBody(_ id: String, response r: NativeResponse) {
        update(id) { item in
            if item.status == 0 { item.status = r.status; item.statusText = r.statusText }
            if item.resHeaders.isEmpty {
                item.resHeaders = r.headers.map { HeaderField(name: $0.key, value: $0.value) }.sorted { $0.name < $1.name }
            }
            if item.mime.isEmpty { item.mime = (r.headers["content-type"] ?? "").split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "" }
            item.resBody = r.error != nil ? "[加载失败：\(r.error!)]" : (r.text.isEmpty ? "[响应没有内容或不是文本]" : r.text)
            item.note = [item.note, "内容为事后重新请求获取"].compactMap { $0 }.joined(separator: "；")
        }
        items = buffer
    }

    /// 合并刷新，避免每个请求都刷新界面
    private func scheduleFlush() {
        guard !flushPending else { return }
        flushPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            self.flushPending = false
            self.items = self.buffer
            if !self.query.trimmed.isEmpty { self.scheduleSearch(delay: 0.2) }
        }
    }

    // MARK: 搜索（在后台对所有数据包的全部内容搜索）

    private func scheduleSearch(delay: Double = 0.25) {
        searchGen += 1
        let gen = searchGen
        let q = query.trimmed
        guard !q.isEmpty else {
            hits = [:]
            searching = false
            return
        }
        searching = true
        // 停止输入一小会儿再搜，避免每输一个字都搜一遍
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, gen == self.searchGen else { return }
            let snapshot = self.buffer
            DispatchQueue.global(qos: .userInitiated).async {
                var result: [String: SearchHit] = [:]
                for item in snapshot {
                    if let h = CaptureStore.match(item, q) { result[item.id] = h }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, gen == self.searchGen else { return }
                    self.hits = result
                    self.searching = false
                }
            }
        }
    }

    static func headersText(_ h: [HeaderField]) -> String {
        h.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }

    static func match(_ item: CaptureItem, _ q: String) -> SearchHit? {
        let fields: [(String, String?)] = [
            ("网址", item.url),
            ("方法", item.method),
            ("状态", item.status > 0 ? "\(item.status) \(item.statusText)" : nil),
            ("类型", item.mime),
            ("请求头", headersText(item.reqHeaders)),
            ("请求体", item.reqBody),
            ("响应头", headersText(item.resHeaders)),
            ("响应", item.resBody),
            ("WebSocket", item.ws.isEmpty ? nil : item.ws.map(\.data).joined(separator: "\n")),
            ("错误", item.error),
        ]
        for (name, value) in fields {
            guard let v = value, !v.isEmpty,
                  let r = v.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let lower = v.index(r.lowerBound, offsetBy: -30, limitedBy: v.startIndex) ?? v.startIndex
            let upper = v.index(r.upperBound, offsetBy: 50, limitedBy: v.endIndex) ?? v.endIndex
            var snip = String(v[lower..<upper]).replacingOccurrences(of: "\n", with: " ")
            if lower > v.startIndex { snip = "…" + snip }
            if upper < v.endIndex { snip += "…" }
            return SearchHit(field: name, snippet: snip)
        }
        return nil
    }

    // MARK: 导出

    func curl(_ item: CaptureItem) -> String {
        func esc(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var parts = ["curl"]
        if item.method != "GET" && item.method != "WS" { parts.append("-X \(item.method)") }
        parts.append(esc(item.url))
        for h in item.reqHeaders { parts.append("-H " + esc("\(h.name): \(h.value)")) }
        if let b = item.reqBody, !b.isEmpty, !b.hasPrefix("[") { parts.append("--data-raw " + esc(b)) }
        return parts.joined(separator: " \\\n  ")
    }

    /// 导出 HAR 文件（可用电脑上的 Charles / Chrome 开发者工具打开）
    func exportHAR(_ list: [CaptureItem]) -> URL? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func hdrs(_ h: [HeaderField]) -> [[String: String]] { h.map { ["name": $0.name, "value": $0.value] } }
        let entries: [[String: Any]] = list.sorted { $0.seq < $1.seq }.map { it -> [String: Any] in
            var req: [String: Any] = [
                "method": it.method, "url": it.url, "httpVersion": "HTTP/1.1",
                "headers": hdrs(it.reqHeaders), "cookies": [] as [Any], "headersSize": -1, "bodySize": it.reqBody?.utf8.count ?? 0,
                "queryString": (URLComponents(string: it.url)?.queryItems ?? []).map { q -> [String: String] in ["name": q.name, "value": q.value ?? ""] },
            ]
            if let b = it.reqBody {
                let ct = it.reqHeaders.first { $0.name.lowercased() == "content-type" }?.value ?? "text/plain"
                if b.hasPrefix("[二进制数据 "), let d = CaptureItem.bytes(b) {
                    req["postData"] = ["mimeType": ct, "text": d.base64EncodedString(), "encoding": "base64"] as [String: String]
                } else {
                    req["postData"] = ["mimeType": ct, "text": b] as [String: String]
                }
            }
            var content: [String: Any] = ["size": it.size ?? (it.resBody?.utf8.count ?? 0), "mimeType": it.mime, "text": it.resBody ?? ""]
            if let b = it.resBody, b.hasPrefix("[二进制数据 "), let d = CaptureItem.bytes(b) {
                content["text"] = d.base64EncodedString()
                content["encoding"] = "base64"
                content["size"] = d.count
            }
            let res: [String: Any] = [
                "status": it.status, "statusText": it.statusText, "httpVersion": "HTTP/1.1",
                "headers": hdrs(it.resHeaders), "cookies": [] as [Any], "redirectURL": "", "headersSize": -1,
                "bodySize": it.size ?? -1,
                "content": content,
            ]
            var e: [String: Any] = [
                "startedDateTime": iso.string(from: it.start),
                "time": it.duration ?? 0,
                "request": req, "response": res, "cache": [:] as [String: Any],
                "timings": ["send": 0, "wait": it.duration ?? 0, "receive": 0] as [String: Any],
                "_resourceType": it.type.rawValue,
            ]
            if !it.ws.isEmpty {
                e["_webSocketMessages"] = it.ws.map { m -> [String: Any] in
                    ["type": m.dir == "out" ? "send" : "receive", "time": m.time.timeIntervalSince1970, "opcode": 1, "data": m.data]
                }
            }
            return e
        }
        let log: [String: Any] = ["version": "1.2", "creator": ["name": "K专用", "version": "1.0"], "entries": entries]
        let har: [String: Any] = ["log": log]
        guard let data = try? JSONSerialization.data(withJSONObject: har, options: [.prettyPrinted]) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("抓包-\(f.string(from: Date())).har")
        do { try data.write(to: url); return url } catch { return nil }
    }
}

import Foundation
import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers
import PacketImport

// MARK: - 导入的数据包 → 抓包记录

extension CaptureItem {
    static func from(_ p: ImportedPacket, source: String) -> CaptureItem {
        var item = CaptureItem(id: "imp-\(UUID().uuidString)", seq: 0, type: .other,
                               method: p.method.isEmpty ? "GET" : p.method, url: p.url, start: p.start ?? Date())
        item.status = p.status
        item.statusText = p.statusText.isEmpty && p.status > 0 ? HTTPURLResponse.localizedString(forStatusCode: p.status) : p.statusText
        item.reqHeaders = p.reqHeaders.map { HeaderField(name: $0.name, value: $0.value) }
        item.resHeaders = p.resHeaders.map { HeaderField(name: $0.name, value: $0.value) }
        let ct = p.mime.isEmpty ? (p.header("content-type", response: true) ?? "") : p.mime
        item.mime = ct.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        item.reqBody = BodyText.string(p.reqBody, contentType: p.header("content-type"))
        item.resBody = BodyText.string(p.resBody, contentType: ct)
        item.size = p.resWireSize ?? p.resBody?.count
        item.duration = p.duration
        item.error = p.error
        item.frame = "import"
        item.finished = true
        item.ws = p.ws.map { WSMessage(dir: $0.dir, data: $0.data, time: $0.time ?? item.start) }
        item.type = type(for: p, mime: item.mime)
        var notes = ["导入自 \(source)"]
        if let c = p.client, let s = p.server { notes.append("\(c) → \(s)") }
        else if let s = p.server { notes.append("服务器 \(s)") }
        if let n = p.note, !n.isEmpty { notes.append(n) }
        item.note = notes.joined(separator: "；")
        return item
    }

    static func type(for p: ImportedPacket, mime: String) -> CaptureType {
        switch p.resourceType ?? "" {
        case "document": return .document
        case "xhr", "fetch", "eventsource", "preflight", "ping": return .xhr
        case "script": return .script
        case "stylesheet": return .css
        case "image": return .image
        case "media": return .media
        case "font": return .font
        case "websocket": return .websocket
        case "other", "manifest", "texttrack", "beacon": return .other
        default: break
        }
        if !p.ws.isEmpty || p.url.hasPrefix("ws://") || p.url.hasPrefix("wss://") { return .websocket }
        let accept = p.header("accept")?.lowercased() ?? ""
        let fallback: CaptureType = mime.contains("html") || (accept.hasPrefix("text/html") && p.method == "GET") ? .document : .xhr
        return CaptureType.classify(initiator: nil, url: p.url, mime: mime, fallback: fallback)
    }

    /// 请求体原始字节（导入的二进制内容以 base64 保存）
    var requestBodyData: Data? { CaptureItem.bytes(reqBody) }

    static func bytes(_ s: String?) -> Data? {
        guard let s, !s.isEmpty else { return nil }
        if s.hasPrefix("[二进制数据 "), let nl = s.firstIndex(of: "\n") {
            return Data(base64Encoded: String(s[s.index(after: nl)...]))
        }
        return Data(s.utf8)
    }
}

/// 后台解析文件
enum CaptureFileImport {
    static let contentTypes: [UTType] = {
        var t: [UTType] = [.json, .xml, .plainText, .zip, .data, .item]
        for e in ["har", "pcap", "pcapng", "cap", "chlsj", "saz"] {
            if let u = UTType(filenameExtension: e) { t.insert(u, at: 0) }
        }
        return t
    }()

    static func load(urls: [URL]) async -> [(String, Result<ImportResult, Error>)] {
        await Task.detached(priority: .userInitiated) {
            urls.map { url -> (String, Result<ImportResult, Error>) in
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                do {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    return (name, .success(try PacketImporter.importData(data, filename: name)))
                } catch {
                    return (name, .failure(error))
                }
            }
        }.value
    }

    static func load(text: String) async -> Result<ImportResult, Error> {
        await Task.detached(priority: .userInitiated) {
            Result { try PacketImporter.importText(text) }
        }.value
    }

    static func isPacketFile(_ url: URL) -> Bool {
        ["har", "pcap", "pcapng", "cap", "chlsj", "saz"].contains(url.pathExtension.lowercased())
    }
}

// MARK: - 重放

final class CaptureReplayer: NSObject, URLSessionTaskDelegate {
    struct Result {
        var response: HTTPURLResponse?
        var data: Data
        var error: Error?
        var ms: Int
    }

    private var follow = true
    private var ignoreCert = false

    static let skipHeaders: Set<String> = ["host", "content-length", "connection", "accept-encoding", "transfer-encoding",
                                            "keep-alive", "proxy-connection", "upgrade", "te", "expect"]

    static func send(method: String, url: String, headers: [HeaderField], body: Data?, followRedirects: Bool,
                     ignoreCert: Bool = false, timeout: Double = 60) async -> Result {
        guard let u = URL(string: url.trimmed), u.scheme != nil else {
            return Result(response: nil, data: Data(), error: NSError(domain: "replay", code: 1, userInfo: [NSLocalizedDescriptionKey: "网址不对"]), ms: 0)
        }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.httpMethod = method.trimmed.uppercased().isEmpty ? "GET" : method.trimmed.uppercased()
        for h in headers {
            let n = h.name.trimmed
            if n.isEmpty || n.hasPrefix(":") || skipHeaders.contains(n.lowercased()) { continue }
            req.addValue(h.value, forHTTPHeaderField: n)
        }
        if let body, !body.isEmpty, req.httpMethod != "GET" && req.httpMethod != "HEAD" { req.httpBody = body }
        req.httpShouldHandleCookies = false

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        // 允许只支持旧 TLS 的服务器
        cfg.tlsMinimumSupportedProtocolVersion = .TLSv10
        // 浏览器走 SSH 隧道时，重放也走隧道
        if let p = SSHProxySession.get()?.configuration.proxyConfigurations { cfg.proxyConfigurations = p }
        let me = CaptureReplayer()
        me.follow = followRedirects
        me.ignoreCert = ignoreCert
        let session = URLSession(configuration: cfg, delegate: me, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let t0 = Date()
        do {
            let (data, res) = try await session.data(for: req)
            return Result(response: res as? HTTPURLResponse, data: data, error: nil, ms: Int(Date().timeIntervalSince(t0) * 1000))
        } catch {
            return Result(response: nil, data: Data(), error: error, ms: Int(Date().timeIntervalSince(t0) * 1000))
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let r = TLSTrust.evaluate(challenge, force: ignoreCert)
        completionHandler(r.0, r.1)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(follow ? request : nil)
    }

    /// 把重放结果变成一条抓包记录
    static func item(method: String, url: String, headers: [HeaderField], body: Data?, result r: Result, from: CaptureItem?) -> CaptureItem {
        var item = CaptureItem(id: "rep-\(UUID().uuidString)", seq: 0, type: from?.type ?? .xhr, method: method.uppercased(),
                               url: r.response?.url?.absoluteString ?? url, start: Date())
        item.reqHeaders = headers.filter { !$0.name.trimmed.isEmpty }
        item.reqBody = BodyText.string(body, contentType: headers.first { $0.name.lowercased() == "content-type" }?.value)
        if let res = r.response {
            item.status = res.statusCode
            item.statusText = HTTPURLResponse.localizedString(forStatusCode: res.statusCode)
            item.resHeaders = res.allHeaderFields.map { HeaderField(name: "\($0.key)", value: "\($0.value)") }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            item.mime = res.mimeType ?? ""
            item.resBody = BodyText.string(r.data, contentType: res.value(forHTTPHeaderField: "Content-Type") ?? res.mimeType)
            item.size = r.data.count
        }
        item.error = r.error.map { TLSTrust.describe($0) }
        item.duration = r.ms
        item.frame = "replay"
        item.finished = true
        item.note = from.map { "重放自 #\($0.seq)" } ?? "手动发送的请求"
        if item.type == .websocket || item.type == .document && !item.mime.contains("html") { item.type = .xhr }
        return item
    }
}

// MARK: - 编辑后重放

struct ReplayEditorView: View {
    @ObservedObject var capture: CaptureStore
    var source: CaptureItem?
    @Environment(\.dismiss) private var dismiss

    @State private var method = "GET"
    @State private var url = ""
    @State private var headersText = ""
    @State private var bodyText = ""
    @State private var follow = false
    @State private var ignoreCert = false
    @State private var lastTLSError = false
    @State private var openAfterSend = false
    @State private var sending = false
    @State private var result: CaptureItem?
    @State private var full: FullText?
    @State private var loaded = false

    var body: some View {
        NavigationView {
            Form {
                Section("请求") {
                    HStack {
                        TextField("方法", text: $method)
                            .textInputAutocapitalization(.characters)
                            .disableAutocorrection(true)
                            .frame(width: 86)
                        Menu {
                            ForEach(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"], id: \.self) { m in
                                Button(m) { method = m }
                            }
                        } label: { Image(systemName: "chevron.down.circle") }
                        Divider()
                        TextField("https://…", text: $url, axis: .vertical)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                    }
                    Toggle("跟随跳转（3xx）", isOn: $follow)
                    Toggle("忽略证书错误（自签名 / 抓包证书）", isOn: $ignoreCert)
                    Toggle("发送后在浏览器打开此网页（带上 Cookie，免登录）", isOn: $openAfterSend)
                }
                Section {
                    TextEditor(text: $headersText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 120)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                } header: {
                    Text("请求头（每行一个 名称: 值）")
                } footer: {
                    Text("Host、Content-Length、Connection、Accept-Encoding 等由系统自动设置，写了也会忽略。")
                }
                Section("请求体") {
                    TextEditor(text: $bodyText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 90)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                if let r = result {
                    Section("响应") {
                        HStack {
                            Text(r.status > 0 ? "\(r.status) \(r.statusText)" : (r.error ?? "失败"))
                                .foregroundColor(r.status >= 200 && r.status < 400 ? .green : .red)
                            Spacer()
                            if let d = r.duration { Text("\(d) ms").foregroundColor(.secondary) }
                            if let s = r.size { Text(formatBytes(s)).foregroundColor(.secondary) }
                        }
                        .font(.subheadline)
                        if !r.resHeaders.isEmpty {
                            Button("响应头（\(r.resHeaders.count)）") {
                                full = FullText(title: "响应头", text: CaptureStore.headersText(r.resHeaders))
                            }
                        }
                        if let b = r.resBody {
                            Text(String(b.prefix(2000)))
                                .font(.system(.caption2, design: .monospaced))
                                .lineLimit(20)
                                .textSelection(.enabled)
                            Button("查看完整响应（\(b.count) 字符）") { full = FullText(title: "响应内容", text: b) }
                        }
                        Button {
                            openInBrowser()
                        } label: { Label("在浏览器打开此网页（免登录）", systemImage: "safari") }
                        if lastTLSError && !ignoreCert {
                            Button {
                                ignoreCert = true
                                send()
                            } label: { Label("忽略证书错误，再发一次", systemImage: "exclamationmark.shield") }
                        }
                        Text("已加到抓包列表").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("编辑后重放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView() } else {
                        Button("发送") { send() }.disabled(url.trimmed.isEmpty)
                    }
                }
            }
            .sheet(item: $full) { f in FullTextView(title: f.title, text: f.text, query: "") }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                if let s = source {
                    ignoreCert = TLSTrust.isAllowed(URL(string: s.url)?.host ?? "")
                    method = s.method == "WS" ? "GET" : s.method
                    url = s.url
                    headersText = CaptureStore.headersText(s.reqHeaders)
                    if let b = s.reqBody, !b.hasPrefix("[二进制数据 ") { bodyText = b }
                    // 带 Cookie 的 GET 请求（一般是页面）默认发送后打开
                    if method == "GET", s.reqHeaders.contains(where: { $0.name.lowercased() == "cookie" }) {
                        openAfterSend = true
                    }
                }
            }
        }
    }

    private var binaryBody: Data? {
        guard let b = source?.reqBody, b.hasPrefix("[二进制数据 "), bodyText.isEmpty else { return nil }
        return source?.requestBodyData
    }

    private func currentHeaders() -> [HeaderField] {
        headersText.components(separatedBy: "\n").compactMap { line in
            if line.hasPrefix(":") { return nil }
            guard let c = line.firstIndex(of: ":"), c != line.startIndex else { return nil }
            return HeaderField(name: String(line[..<c]).trimmed, value: String(line[line.index(after: c)...]).trimmed)
        }
    }

    private func openInBrowser() {
        SSHManager.shared.web?.openAuthenticated(url: url, headers: currentHeaders())
    }

    private func send() {
        let headers: [HeaderField] = headersText.components(separatedBy: .newlines).compactMap { line in
            // HTTP/2 的 :authority 之类以冒号开头，跳过
            if line.hasPrefix(":") { return nil }
            guard let c = line.firstIndex(of: ":"), c != line.startIndex else { return nil }
            return HeaderField(name: String(line[..<c]).trimmed, value: String(line[line.index(after: c)...]).trimmed)
        }
        let body = binaryBody ?? (bodyText.isEmpty ? nil : Data(bodyText.utf8))
        sending = true
        let m = method, u = url, f = follow, src = source, ic = ignoreCert
        Task {
            let r = await CaptureReplayer.send(method: m, url: u, headers: headers, body: body, followRedirects: f, ignoreCert: ic)
            let item = CaptureReplayer.item(method: m, url: u, headers: headers, body: body, result: r, from: src)
            await MainActor.run {
                capture.addItem(item)
                result = item
                lastTLSError = r.error.map(TLSTrust.isTLSError) ?? false
                sending = false
                if openAfterSend, r.error == nil { openInBrowser(); dismiss() }
            }
        }
    }
}

// MARK: - 导入结果提示

struct ImportSummary: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

extension CaptureStore {
    /// 导入多个结果，返回提示文字
    func applyImports(_ results: [(String, Result<ImportResult, Error>)], replace: Bool) -> ImportSummary {
        if replace && results.contains(where: { if case .success = $0.1 { return true } else { return false } }) { clear() }
        var lines: [String] = []
        var total = 0
        for (name, r) in results {
            switch r {
            case .success(let res):
                let items = res.packets.map { CaptureItem.from($0, source: "\(name)（\(res.format)）") }
                let n = addItems(items)
                total += n
                lines.append("✓ \(name)：\(res.format)，\(n) 条")
                for w in res.warnings { lines.append("   · " + w) }
            case .failure(let e):
                lines.append("✗ \(name)：\(e.localizedDescription)")
            }
        }
        return ImportSummary(title: total > 0 ? "导入了 \(total) 条数据包" : "没有导入", message: lines.joined(separator: "\n"))
    }
}

// MARK: - 二进制抓取（显示图片等）

enum BinaryFetch {
    static func load(_ urlString: String, referer: String? = nil) async -> Data? {
        guard let url = URL(string: urlString), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue(NativeHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        let jar = await NativeHTTP.cookies(for: url, store: WKWebsiteDataStore.default().httpCookieStore)
        if !jar.isEmpty {
            for (k, v) in HTTPCookie.requestHeaderFields(with: jar) { req.setValue(v, forHTTPHeaderField: k) }
        }
        do {
            let (d, _) = try await SSHManager.urlSession.data(for: req, delegate: TLSTrust.Delegate())
            return d
        } catch { return nil }
    }
}

// MARK: - 抓包里的图片预览

struct CaptureImageView: View {
    let urlString: String
    let base64Body: String?
    var referer: String?
    @State private var img: UIImage?
    @State private var failed = false
    @State private var bytes: Int = 0

    var body: some View {
        VStack(spacing: 6) {
            if let img {
                Image(uiImage: img)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: 380)
                    .background(checker)
                    .cornerRadius(8)
                Text("\(Int(img.size.width))×\(Int(img.size.height))" + (bytes > 0 ? "  ·  \(formatBytes(bytes))" : ""))
                    .font(.caption2).foregroundColor(.secondary)
            } else if failed {
                Label("无法显示这张图片", systemImage: "photo").foregroundColor(.secondary).font(.footnote)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 20)
            }
        }
        .task { await load() }
    }

    private var checker: some View {
        Color(.secondarySystemBackground)
    }

    private func load() async {
        if img != nil { return }
        if let b = base64Body, let d = CaptureItem.bytes(b), let i = UIImage(data: d) {
            await MainActor.run { img = i; bytes = d.count }
            return
        }
        let data = await BinaryFetch.load(urlString, referer: referer)
        await MainActor.run {
            if let data, let i = UIImage(data: data) { img = i; bytes = data.count }
            else { failed = true }
        }
    }
}

// MARK: - 抓包列表里的图片缩略图

enum ThumbCache {
    static let cache = NSCache<NSString, UIImage>()
    static let failed = NSCache<NSString, NSNumber>()
}

struct CaptureThumb: View {
    let item: CaptureItem
    @State private var img: UIImage?
    @State private var tried = false

    var body: some View {
        ZStack {
            if let img {
                Image(uiImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: item.type.icon).font(.system(size: 14)).foregroundColor(.accentColor)
            }
        }
        .frame(width: 40, height: 40)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task { await load() }
    }

    private func load() async {
        if img != nil || tried { return }
        tried = true
        let key = item.url as NSString
        if let c = ThumbCache.cache.object(forKey: key) { img = c; return }
        if ThumbCache.failed.object(forKey: key) != nil { return }
        var data: Data?
        if let b = item.resBody, let d = CaptureItem.bytes(b) { data = d }
        if data == nil {
            data = await BinaryFetch.load(item.url, referer: item.reqHeaders.first { $0.name.lowercased() == "referer" }?.value)
        }
        guard let data, let full = UIImage(data: data) else {
            ThumbCache.failed.setObject(1, forKey: key); return
        }
        let thumb = full.downscaled(to: 120) ?? full
        ThumbCache.cache.setObject(thumb, forKey: key)
        await MainActor.run { img = thumb }
    }
}

extension UIImage {
    func downscaled(to maxPx: CGFloat) -> UIImage? {
        let m = max(size.width, size.height)
        guard m > maxPx else { return self }
        let scale = maxPx / m
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: fmt).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

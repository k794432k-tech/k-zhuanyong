import PacketImport
import WebKit
import SwiftUI
import UIKit

/// 顶部的抓包按钮（单独观察抓包数据，避免整个主界面频繁刷新）
struct CaptureButton: View {
    @ObservedObject var capture: CaptureStore
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if capture.recording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(capture.recording ? "抓包中" : "抓包")
                    .font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .foregroundColor(capture.recording ? Color.red : Color.accentColor)
            .background(
                Capsule().fill((capture.recording ? Color.red : Color.accentColor).opacity(0.12))
            )
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(capture.recording ? "抓包中" : "抓包")
    }
}

// MARK: - 抓包窗口

struct CaptureView: View {
    @ObservedObject var capture: CaptureStore
    var onOpenURL: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var shareURL: URL?
    @State private var toast: String?
    @State private var importing = false
    @State private var loadingImport = false
    @State private var waiting: [(String, Result<ImportResult, Error>)] = []
    @State private var askMode = false
    @State private var summary: ImportSummary?
    @State private var newRequest = false
    @State private var showBlocked = false

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                controlBar
                typeChips
                Divider()
                listView
            }
            .navigationTitle("抓包")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $capture.query,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索所有数据包（网址/头/内容）")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { moreMenu }
            }
            .overlay(alignment: .bottom) { toastView }
            .overlay {
                if loadingImport {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在解析数据包…").font(.footnote)
                    }
                    .padding(22)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $importing, allowedContentTypes: CaptureFileImport.contentTypes,
                      allowsMultipleSelection: true) { r in
            guard case .success(let urls) = r, !urls.isEmpty else { return }
            loadingImport = true
            Task {
                let res = await CaptureFileImport.load(urls: urls)
                loadingImport = false
                receive(res)
            }
        }
        .onReceive(capture.$pendingImport) { p in
            guard let p else { return }
            capture.pendingImport = nil
            receive(p)
        }
        .confirmationDialog("列表里已经有 \(capture.items.count) 条数据包", isPresented: $askMode, titleVisibility: .visible) {
            Button("追加到列表") { finishImport(replace: false) }
            Button("清空后导入", role: .destructive) { finishImport(replace: true) }
            Button("取消", role: .cancel) { waiting = [] }
        }
        .alert(item: $summary) { s in
            Alert(title: Text(s.title), message: Text(s.message), dismissButton: .default(Text("好")))
        }
        .sheet(isPresented: $newRequest) {
            ReplayEditorView(capture: capture, source: nil)
        }
        .sheet(isPresented: $showBlocked) {
            NavigationView { BlockedRulesView() }
        }
        .sheet(item: Binding(
            get: { shareURL.map { ShareFile(url: $0) } },
            set: { if $0 == nil { shareURL = nil } }
        )) { f in
            ShareSheet(items: [f.url])
        }
    }

    // 开始/停止 + 统计
    private var controlBar: some View {
        HStack(spacing: 10) {
            Button {
                capture.setRecording(!capture.recording)
            } label: {
                Label(capture.recording ? "停止" : "开始抓包",
                      systemImage: capture.recording ? "stop.circle.fill" : "record.circle")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(capture.recording ? Color.red : Color.accentColor)
            .controlSize(.small)

            if capture.recording {
                Text("抓包中…").font(.caption).foregroundColor(.red)
            }
            Spacer()
            if !capture.query.trimmed.isEmpty {
                if capture.searching {
                    ProgressView().scaleEffect(0.7)
                }
                Text("找到 \(capture.visible.count) 条")
                    .font(.caption).foregroundColor(.secondary)
            } else {
                Text("\(capture.visible.count) / \(capture.items.count) 条")
                    .font(.caption).foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // 类型勾选
    private var typeChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let allOn = capture.typeFilter.count == CaptureType.allCases.count
                chip(title: "全部", icon: "square.grid.2x2", count: capture.items.count, on: allOn) {
                    capture.typeFilter = allOn ? [] : Set(CaptureType.allCases)
                }
                ForEach(CaptureType.allCases) { t in
                    chip(title: t.title, icon: t.icon, count: capture.count(of: t),
                         on: capture.typeFilter.contains(t)) {
                        if capture.typeFilter.contains(t) {
                            capture.typeFilter.remove(t)
                        } else {
                            capture.typeFilter.insert(t)
                        }
                    }
                    .contextMenu {
                        Button("只看\(t.title)") { capture.typeFilter = [t] }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func chip(title: String, icon: String, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                Text(title).font(.caption.weight(.medium))
                if count > 0 {
                    Text("\(count)").font(.caption2).monospacedDigit().opacity(0.75)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .foregroundColor(on ? .white : .primary)
            .background(Capsule().fill(on ? Color.accentColor : Color(.secondarySystemBackground)))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var listView: some View {
        let list = capture.visible
        if list.isEmpty {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: capture.query.trimmed.isEmpty ? "antenna.radiowaves.left.and.right" : "magnifyingglass")
                    .font(.system(size: 40))
                    .foregroundColor(.secondary)
                Text(emptyText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 30)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            List(list) { item in
                NavigationLink(destination: CaptureDetailView(capture: capture, id: item.id, onOpenURL: { u in
                    onOpenURL(u)
                    dismiss()
                }, onClose: { dismiss() })) {
                    CaptureRow(item: item, hit: capture.hits[item.id], query: capture.query.trimmed)
                }
                .contextMenu {
                    Button { copy(item.url) } label: { Label("复制网址", systemImage: "link") }
                    Button { copy(capture.curl(item)) } label: { Label("复制为 cURL", systemImage: "terminal") }
                    if let b = item.resBody { Button { copy(b) } label: { Label("复制响应内容", systemImage: "doc.on.doc") } }
                    if item.url.lowercased().hasPrefix("http") {
                        Divider()
                        Button(role: .destructive) { block(item, scope: "url") } label: { Label("屏蔽这个地址", systemImage: "hand.raised") }
                        Button(role: .destructive) { block(item, scope: "domain") } label: { Label("屏蔽整个域名", systemImage: "hand.raised.fill") }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private func importClipboard() {
        guard let text = UIPasteboard.general.string, !text.trimmed.isEmpty else {
            summary = ImportSummary(title: "剪贴板是空的", message: "先复制 HAR 内容、cURL 命令或原始 HTTP 报文")
            return
        }
        loadingImport = true
        Task {
            let r = await CaptureFileImport.load(text: text)
            loadingImport = false
            receive([("剪贴板", r)])
        }
    }

    private func receive(_ res: [(String, Result<ImportResult, Error>)]) {
        waiting = res
        let anyOK = res.contains { if case .success = $0.1 { return true } else { return false } }
        if anyOK && !capture.items.isEmpty {
            askMode = true
        } else {
            finishImport(replace: false)
        }
    }

    private func finishImport(replace: Bool) {
        let s = capture.applyImports(waiting, replace: replace)
        waiting = []
        if !capture.query.isEmpty { capture.query = "" }
        summary = s
    }

    private var emptyText: String {
        if !capture.query.trimmed.isEmpty {
            return capture.searching ? "搜索中…" : "没有找到包含「\(capture.query.trimmed)」的数据包"
        }
        if capture.items.isEmpty {
            return capture.recording ? "正在抓包，去网页上操作一下就会出现请求" : "点「开始抓包」，然后回到网页操作。\n抓包时可以关掉这个窗口，抓到的数据会保留。\n\n也可以点右上角 ⋯ →「导入数据包文件」，导入 HAR、pcap、Charles、Burp、Fiddler 等抓包工具保存的数据包。"
        }
        return "当前勾选的类型没有数据"
    }

    private var moreMenu: some View {
        Menu {
            Section {
                Toggle(isOn: $capture.searchAllTypes) {
                    Label("搜索时忽略类型勾选", systemImage: "magnifyingglass")
                }
                Toggle(isOn: $capture.newestFirst) {
                    Label("最新的在最上面", systemImage: "arrow.up.arrow.down")
                }
                Toggle(isOn: $capture.clearOnNavigate) {
                    Label("打开新页面时清空", systemImage: "arrow.clockwise")
                }
            }
            Section {
                Button { importing = true } label: { Label("导入数据包文件…", systemImage: "square.and.arrow.down") }
                Button { importClipboard() } label: { Label("从剪贴板导入（HAR / cURL / 原始报文）", systemImage: "doc.on.clipboard") }
                Button { newRequest = true } label: { Label("新建请求（手动发送）", systemImage: "paperplane") }
                Button { showBlocked = true } label: {
                    Label("已屏蔽的请求\(ExtensionStore.shared.blocked.isEmpty ? "" : "（\(ExtensionStore.shared.blocked.count)）")", systemImage: "hand.raised")
                }
            }
            Section {
                Button {
                    copy(capture.visible.map(\.url).joined(separator: "\n"))
                } label: { Label("复制列表里的所有网址", systemImage: "link") }
                Button {
                    if let u = capture.exportHAR(capture.visible) { shareURL = u }
                } label: { Label("导出列表为 HAR 文件", systemImage: "square.and.arrow.up") }
                .disabled(capture.visible.isEmpty)
            }
            Section {
                Button(role: .destructive) {
                    capture.clear()
                } label: { Label("清空", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let t = toast {
            Text(t)
                .font(.footnote)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 24)
                .transition(.opacity)
        }
    }

    private func copy(_ s: String) {
        UIPasteboard.general.string = s
        withAnimation { toast = "已复制" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { toast = nil } }
    }

    private func block(_ item: CaptureItem, scope: String) {
        guard let r = ExtensionStore.shared.block(urlString: item.url, scope: scope) else {
            flash("无法屏蔽这个地址"); return
        }
        flash("已屏蔽\(scope == "domain" ? "域名 " : "")\(r.label.count > 40 ? String(r.label.prefix(40)) + "…" : r.label)，刷新后生效")
    }

    private func flash(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withAnimation { toast = nil } }
    }
}

// MARK: - 列表行

struct CaptureRow: View {
    let item: CaptureItem
    let hit: SearchHit?
    let query: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if item.type == .image || item.mime.hasPrefix("image/") {
                CaptureThumb(item: item).padding(.top, 2)
            } else {
                Image(systemName: item.type.icon)
                    .font(.system(size: 15))
                    .foregroundColor(.accentColor)
                    .frame(width: 22)
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.method)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4).fill(methodColor.opacity(0.15)))
                        .foregroundColor(methodColor)
                    Text(statusText)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(statusColor)
                    Text(item.host)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                Text(highlight(item.shortPath))
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(2)
                if let h = hit, h.field != "网址" {
                    (Text(h.field + "：").foregroundColor(.secondary) + Text(highlight(h.snippet)))
                        .font(.caption)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    Text(item.type.title)
                    if !item.mime.isEmpty { Text(shortMime) }
                    if let s = item.size { Text(formatBytes(s)) }
                    if let d = item.duration { Text("\(d) ms") }
                    if !item.ws.isEmpty { Text("\(item.ws.count) 条消息") }
                    if item.frame == "iframe" { Text("iframe") }
                    Spacer(minLength: 0)
                    Text(timeText).monospacedDigit()
                }
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        if item.error != nil && item.status == 0 { return "失败" }
        if item.status == 0 { return item.finished ? "" : "…" }
        return "\(item.status)"
    }

    private var statusColor: Color {
        if item.error != nil && item.status == 0 { return .red }
        switch item.status {
        case 200..<300, 101: return .green
        case 300..<400: return .orange
        case 400...: return .red
        default: return .secondary
        }
    }

    private var methodColor: Color {
        switch item.method {
        case "GET": return .blue
        case "POST": return .orange
        case "PUT", "PATCH": return .purple
        case "DELETE": return .red
        case "WS": return .teal
        default: return .gray
        }
    }

    private var shortMime: String {
        String(item.mime.split(separator: ";").first ?? "")
    }

    private var timeText: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: item.start)
    }

    private func highlight(_ s: String) -> AttributedString {
        highlighted(s, query)
    }
}

// MARK: - 详情

struct CaptureDetailView: View {
    @ObservedObject var capture: CaptureStore
    let id: String
    var onOpenURL: (String) -> Void
    var onClose: () -> Void = {}

    @State private var toast: String?
    @State private var fullText: FullText?
    @State private var playing: PlayableURL?
    @State private var replaying = false
    @State private var loadingBody = false
    @State private var tlsRetry: CaptureItem?

    private func loadBody() {
        guard let item = capture.item(id) else { return }
        loadingBody = true
        let headers = Dictionary(item.reqHeaders.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })
            .filter { !["host", "cookie", "content-length", "accept-encoding", "connection"].contains($0.key.lowercased()) }
        Task {
            let r = await NativeHTTP.request(item.url, method: item.method == "WS" ? "GET" : item.method,
                                             headers: headers, timeout: 30,
                                             cookieStore: WKWebsiteDataStore.default().httpCookieStore,
                                             referer: item.reqHeaders.first { $0.name.lowercased() == "referer" }?.value)
            await MainActor.run {
                capture.fillBody(id, response: r)
                loadingBody = false
            }
        }
    }
    @State private var editing: CaptureItem?

    var body: some View {
        Group {
            if let item = capture.item(id) {
                content(item)
            } else {
                Text("这条记录已被清空").foregroundColor(.secondary)
            }
        }
        .navigationTitle("详情")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
            }
        }
        .sheet(item: $fullText) { f in
            FullTextView(title: f.title, text: f.text, query: capture.query.trimmed)
        }
        .fullScreenCover(item: $playing) { p in
            PlayerContainer(url: p.url, referer: nil)
        }
        .sheet(item: $editing) { it in
            ReplayEditorView(capture: capture, source: it)
        }
        .alert("HTTPS 证书错误", isPresented: Binding(get: { tlsRetry != nil }, set: { if !$0 { tlsRetry = nil } })) {
            Button("忽略证书错误重试") { if let it = tlsRetry { replay(it, ignoreCert: true) }; tlsRetry = nil }
            Button("总是信任这个网站") {
                if let it = tlsRetry, let h = URL(string: it.url)?.host { TLSTrust.addException(h); replay(it) }
                tlsRetry = nil
            }
            Button("取消", role: .cancel) { tlsRetry = nil }
        } message: {
            Text("连接 \(URL(string: tlsRetry?.url ?? "")?.host ?? "") 时 HTTPS 握手失败。通常是证书无效（自签名、过期、域名不符，或 Burp / Charles 等抓包工具的证书）。只在你确认这个服务器可信时才忽略。")
        }
    }

    private func replay(_ item: CaptureItem, ignoreCert: Bool = false) {
        replaying = true
        Task {
            let r = await CaptureReplayer.send(method: item.method, url: item.url, headers: item.reqHeaders,
                                               body: item.requestBodyData, followRedirects: false,
                                               ignoreCert: ignoreCert || TLSTrust.isAllowed(URL(string: item.url)?.host ?? ""))
            let new = CaptureReplayer.item(method: item.method, url: item.url, headers: item.reqHeaders,
                                           body: item.requestBodyData, result: r, from: item)
            await MainActor.run {
                capture.addItem(new)
                replaying = false
                if let e = r.error, TLSTrust.isTLSError(e), !ignoreCert {
                    tlsRetry = item
                    return
                }
                let msg = new.status > 0 ? "重放完成：\(new.status)，\(new.duration ?? 0) ms，已加到列表" : "重放失败：\(new.error ?? "")"
                withAnimation { toast = msg }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { toast = nil } }
            }
        }
    }

    private var q: String { capture.query.trimmed }

    private var isImage: Bool {
        guard let it = capture.item(id) else { return false }
        return it.type == .image || it.mime.hasPrefix("image/") ||
            ["png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "ico"].contains((URL(string: it.url)?.pathExtension ?? "").lowercased())
    }

    @ViewBuilder
    private func responseSection(_ item: CaptureItem) -> some View {
        if isImage && item.mime != "image/svg+xml" {
            Section("响应内容（图片）") {
                CaptureImageView(urlString: item.url, base64Body: item.resBody,
                                 referer: item.reqHeaders.first { $0.name.lowercased() == "referer" }?.value)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            }
        } else if item.type == .media || item.url.lowercased().contains(".m3u8") || item.url.lowercased().contains(".mp4") {
            Section("响应内容（媒体）") {
                Button {
                    if let u = URL(string: item.url) { playing = PlayableURL(url: u) }
                } label: { Label("播放这个视频 / 音频", systemImage: "play.circle.fill") }
            }
        } else if let b = item.resBody, !b.isEmpty {
            bodySection("响应内容", b)
        } else if item.url.lowercased().hasPrefix("http"), item.type != .websocket, item.method != "WS" {
            Section {
                Button { loadBody() } label: {
                    HStack {
                        Label(loadingBody ? "正在加载…" : "加载响应内容", systemImage: "arrow.down.circle")
                        if loadingBody { Spacer(); ProgressView() }
                    }
                }
                .disabled(loadingBody)
            } footer: {
                Text("这条是浏览器直接加载的资源，内容没法在抓包时读到。点一下会带着登录 Cookie 重新请求一次来显示（图片会直接显示出来）。")
            }
        }
    }

    @ViewBuilder
    private func content(_ item: CaptureItem) -> some View {
        List {
            responseSection(item)

            Section("概要") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("网址").font(.caption).foregroundColor(.secondary)
                    Text(highlighted(item.url, q))
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
                row("方法", item.method)
                row("状态", item.status > 0 ? "\(item.status) \(item.statusText)" : (item.error ?? (item.finished ? "—" : "等待响应…")))
                row("类型", item.type.title + (item.mime.isEmpty ? "" : "  ·  \(item.mime)"))
                if let s = item.size { row("大小", formatBytes(s)) }
                if let d = item.duration { row("耗时", "\(d) ms") }
                row("时间", fullTime(item.start))
                row("来源", item.frame == "iframe" ? "iframe 子页面" : item.frame == "import" ? "导入的文件" : item.frame == "replay" ? "重放" : "主页面")
                if let e = item.error, item.status > 0 { row("错误", e) }
                if let n = item.note {
                    Text(n).font(.caption).foregroundColor(.secondary)
                }
            }

            Section("操作") {
                Button { copy(item.url) } label: { Label("复制网址", systemImage: "link") }
                Button { copy(capture.curl(item)) } label: { Label("复制为 cURL", systemImage: "terminal") }
                if item.type != .websocket && item.method != "WS" && item.url.lowercased().hasPrefix("http") {
                    Button { replay(item) } label: {
                        HStack {
                            Label("重放（原样再发一次）", systemImage: "arrow.clockwise")
                            if replaying { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(replaying)
                    Button { editing = item } label: { Label("编辑后重放", systemImage: "square.and.pencil") }
                }
                if (item.type == .document || item.method == "GET") && item.url.lowercased().hasPrefix("http")
                    && item.reqHeaders.contains(where: { $0.name.lowercased() == "cookie" }) {
                    Button {
                        SSHManager.shared.web?.openAuthenticated(url: item.url, headers: item.reqHeaders)
                        onClose()   // 关闭抓包窗口回到浏览器（页面已由 openAuthenticated 打开）
                    } label: { Label("带 Cookie 在浏览器打开（免登录）", systemImage: "person.badge.key") }
                }
                if item.type == .media || item.url.lowercased().contains(".m3u8") || item.url.lowercased().contains(".mp4") {
                    Button {
                        if let u = URL(string: item.url) { playing = PlayableURL(url: u) }
                    } label: { Label("用播放器播放", systemImage: "play.fill") }
                }
                if item.type == .document || item.type == .image || item.type == .media {
                    Button { onOpenURL(item.url) } label: { Label("在 App 中打开", systemImage: "safari") }
                }
                if item.url.lowercased().hasPrefix("http") {
                    Divider()
                    Button(role: .destructive) {
                        _ = ExtensionStore.shared.block(urlString: item.url, scope: "url")
                        toast = "已屏蔽这个地址，刷新后不再加载"
                    } label: { Label("屏蔽这个地址", systemImage: "hand.raised") }
                    Button(role: .destructive) {
                        _ = ExtensionStore.shared.block(urlString: item.url, scope: "domain")
                        toast = "已屏蔽整个域名，刷新后不再加载"
                    } label: { Label("屏蔽整个域名", systemImage: "hand.raised.fill") }
                }
            }

            headerSection("请求头", item.reqHeaders)

            if let b = item.reqBody, !b.isEmpty {
                bodySection("请求体", b)
            }

            headerSection("响应头", item.resHeaders)

            if !item.ws.isEmpty {
                Section("WebSocket 消息（\(item.ws.count)）") {
                    ForEach(Array(item.ws.suffix(300).reversed())) { m in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: wsIcon(m.dir))
                                    .foregroundColor(m.dir == "out" ? .orange : (m.dir == "in" ? .green : .secondary))
                                Text(m.dir == "out" ? "发送" : (m.dir == "in" ? "接收" : "状态"))
                                Spacer()
                                Text(fullTime(m.time)).monospacedDigit()
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                            Text(highlighted(String(m.data.prefix(2000)), q))
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(8)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { fullText = FullText(title: "WebSocket 消息", text: m.data) }
                    }
                    if item.ws.count > 300 {
                        Text("只显示最近 300 条").font(.caption).foregroundColor(.secondary)
                    }
                    Button("查看全部消息") {
                        let all = item.ws.map { m -> String in
                            let arrow: String = m.dir == "out" ? "→" : (m.dir == "in" ? "←" : "•")
                            return "[" + fullTime(m.time) + "] " + arrow + " " + m.data
                        }.joined(separator: "\n\n")
                        fullText = FullText(title: "WebSocket 消息", text: all)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).foregroundColor(.secondary).frame(width: 44, alignment: .leading)
            Text(highlighted(v, q)).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func headerSection(_ title: String, _ h: [HeaderField]) -> some View {
        if !h.isEmpty {
            Section {
                ForEach(h, id: \.self) { f in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(highlighted(f.name, q))
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                        Text(highlighted(f.value, q))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                    .contextMenu { Button("复制") { copy("\(f.name): \(f.value)") } }
                }
                Button("复制全部") { copy(CaptureStore.headersText(h)) }.font(.caption)
            } header: {
                Text("\(title)（\(h.count)）")
            }
        }
    }

    @ViewBuilder
    private func bodySection(_ title: String, _ body: String) -> some View {
        Section {
            Text(highlighted(String(body.prefix(3000)), q))
                .font(.system(.caption, design: .monospaced))
                .lineLimit(30)
                .textSelection(.enabled)
            HStack {
                Button("查看完整内容") { fullText = FullText(title: title, text: body) }
                Spacer()
                Button("复制") { copy(body) }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
        } header: {
            Text("\(title)（\(body.count) 字符）")
        }
    }

    private func wsIcon(_ dir: String) -> String {
        switch dir {
        case "out": return "arrow.up.circle"
        case "in": return "arrow.down.circle"
        default: return "info.circle"
        }
    }

    private func copy(_ s: String) {
        UIPasteboard.general.string = s
        withAnimation { toast = "已复制" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { toast = nil } }
    }
}

// MARK: - 完整内容（大文本用 UITextView，支持高亮、JSON 格式化）

struct FullText: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

struct FullTextView: View {
    let title: String
    let text: String
    let query: String
    @Environment(\.dismiss) private var dismiss
    @State private var pretty = false
    @State private var find = ""

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("在内容中查找", text: $find)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    if let n = matchCount, !activeQuery.isEmpty {
                        Text("\(n) 处").font(.caption).foregroundColor(.secondary)
                    }
                }
                .padding(8)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)
                .padding(10)

                LargeTextView(text: shown, query: activeQuery)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    if prettyJSON != nil {
                        Button(pretty ? "原始" : "格式化") { pretty.toggle() }
                    }
                    Button { UIPasteboard.general.string = shown } label: { Image(systemName: "doc.on.doc") }
                }
            }
            .onAppear { if find.isEmpty { find = query } }
        }
        .navigationViewStyle(.stack)
    }

    private var activeQuery: String { find.trimmed }

    private var shown: String { pretty ? (prettyJSON ?? text) : text }

    private var prettyJSON: String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("{") || t.hasPrefix("["),
              let d = t.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d),
              let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: p, encoding: .utf8) else { return nil }
        return s
    }

    private var matchCount: Int? {
        guard !activeQuery.isEmpty else { return nil }
        return (shown as NSString).ranges(of: activeQuery).count
    }
}

struct LargeTextView: UIViewRepresentable {
    let text: String
    let query: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.alwaysBounceVertical = true
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 30, right: 8)
        tv.backgroundColor = .systemBackground
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        let key = "\(text.count)|\(text.hashValue)|\(query)"
        guard context.coordinator.key != key else { return }
        context.coordinator.key = key

        let font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let attr = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
        var first: NSRange?
        if !query.isEmpty {
            let ranges = (text as NSString).ranges(of: query, limit: 2000)
            for r in ranges {
                attr.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.55), range: r)
            }
            first = ranges.first
        }
        tv.attributedText = attr
        if let r = first {
            DispatchQueue.main.async { tv.scrollRangeToVisible(r) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var key = "" }
}

// MARK: - 工具

extension NSString {
    func ranges(of q: String, limit: Int = 100_000) -> [NSRange] {
        var result: [NSRange] = []
        var search = NSRange(location: 0, length: length)
        while result.count < limit {
            let r = range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: search)
            if r.location == NSNotFound { break }
            result.append(r)
            let next = r.location + max(r.length, 1)
            if next >= length { break }
            search = NSRange(location: next, length: length - next)
        }
        return result
    }
}

/// 把搜索词标黄
func highlighted(_ s: String, _ q: String) -> AttributedString {
    var a = AttributedString(s)
    guard !q.isEmpty else { return a }
    var start = a.startIndex
    var n = 0
    while n < 50, let r = a[start...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
        var c = AttributeContainer()
        c[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color.yellow.opacity(0.6)
        a[r].mergeAttributes(c)
        start = r.upperBound
        n += 1
    }
    return a
}

func formatBytes(_ n: Int) -> String {
    if n < 1024 { return "\(n) B" }
    if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024) }
    return String(format: "%.1f MB", Double(n) / 1024 / 1024)
}

func fullTime(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: d)
}

struct ShareFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

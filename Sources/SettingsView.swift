import SwiftUI
import WebKit

struct SettingsView: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var web: WebController
    @ObservedObject private var ssh = SSHManager.shared
    @ObservedObject private var ext = ExtensionStore.shared
    @ObservedObject private var hard = Hardening.shared
    @State private var ignoreCerts = TLSTrust.allowAll
    @State private var certExceptions = TLSTrust.exceptions
    @Environment(\.dismiss) private var dismiss

    @State private var newName = ""
    @State private var newURL = ""
    @State private var editingID: UUID?
    @State private var alertText: String?
    @State private var lockEnabled = TimePasscode.enabled
    @State private var engine = BrowserPrefs.searchEngine
    @State private var blankNewTab = BrowserPrefs.blankLinksInNewTab
    @State private var openAllNewTab = BrowserPrefs.openAllInNewTab
    @State private var webPlayer = BrowserPrefs.webPlayer
    @State private var confirmClearData = false
    var onOpenCapture: () -> Void = {}
    var onOpenAI: () -> Void = {}
    var onOpenScripts: () -> Void = {}

    private var captureRecording: Bool { web.capture.recording }

    var body: some View {
        NavigationView {
            Form {
                // ---------- 工具 ----------
                Section {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onOpenCapture() }
                    } label: {
                        Label("抓包", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onOpenAI() }
                    } label: {
                        Label("AI 助手", systemImage: "sparkles")
                    }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { onOpenScripts() }
                    } label: {
                        Label("用户脚本 / JS 控制台", systemImage: "curlybraces")
                    }
                    NavigationLink {
                        ExtensionsView()
                    } label: {
                        HStack {
                            Label("扩展与拦截（谷歌插件）", systemImage: "puzzlepiece.extension")
                            Spacer()
                            if !ext.extensions.isEmpty || !ext.filters.isEmpty {
                                Text("\(ext.extensions.count + ext.filters.count) 项").font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    NavigationLink {
                        SecurityView()
                    } label: {
                        HStack {
                            Label("安全防护", systemImage: "lock.shield")
                            Spacer()
                            if hard.lockdown { Text("已开启").font(.caption).foregroundColor(.green) }
                        }
                    }
                    NavigationLink {
                        SSHListView()
                    } label: {
                        HStack {
                            Label("SSH 隧道", systemImage: "point.3.connected.trianglepath.dotted")
                            Spacer()
                            if ssh.connectedCount > 0 {
                                Text("\(ssh.connectedCount) 个已连接" + (ssh.browserProxied ? " · 浏览器走隧道" : ""))
                                    .font(.caption).foregroundColor(.green)
                            }
                        }
                    }
                } header: {
                    Text("工具")
                } footer: {
                    Text(captureRecording ? "抓包进行中（设置按钮上有红点）。" : "AI 可以读取和操作当前网页、写脚本、分析抓包。")
                }

                // ---------- 添加网址 ----------
                Section {
                    TextField("名称（可不填）", text: $newName)
                    TextField("网址，例如 https://example.com", text: $newURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    HStack {
                        Button("添加") { addSite(open: false) }
                            .buttonStyle(.borderless)
                        Spacer()
                        Button("添加并打开") { addSite(open: true) }
                            .buttonStyle(.borderless)
                            .font(.body.weight(.semibold))
                    }
                    .disabled(newURL.trimmed.isEmpty)
                } header: {
                    Text("添加网址")
                }

                // ---------- 网址列表 ----------
                Section {
                    if store.configs.isEmpty {
                        Text("还没有网址，在上面添加").foregroundColor(.secondary)
                    }
                    ForEach($store.configs) { $cfg in
                        siteRow(cfg)
                            .background(
                                NavigationLink(
                                    destination: ConfigEditView(config: $cfg, onOpen: { u in open(u) }),
                                    isActive: Binding(
                                        get: { editingID == cfg.id },
                                        set: { if !$0 { editingID = nil } }
                                    )
                                ) { EmptyView() }
                                .opacity(0)
                            )
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    delete(cfg)
                                } label: { Label("删除", systemImage: "trash") }
                                Button {
                                    editingID = cfg.id
                                } label: { Label("编辑", systemImage: "slider.horizontal.3") }
                                .tint(.blue)
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    store.homeURL = cfg.url
                                } label: { Label("设为启动", systemImage: "star") }
                                .tint(.orange)
                            }
                            .contextMenu {
                                Button { open(cfg.url) } label: { Label("打开", systemImage: "safari") }
                                Button { editingID = cfg.id } label: { Label("编辑显示/隐藏的元素", systemImage: "slider.horizontal.3") }
                                Button { store.homeURL = cfg.url } label: { Label("设为启动网址", systemImage: "star") }
                                Button { UIPasteboard.general.string = cfg.url } label: { Label("复制网址", systemImage: "doc.on.doc") }
                                Button(role: .destructive) { delete(cfg) } label: { Label("删除", systemImage: "trash") }
                            }
                    }
                    .onMove { store.configs.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    HStack {
                        Text("网址列表（\(store.configs.count)）")
                        Spacer()
                        EditButton().font(.caption)
                    }
                } footer: {
                    Text("点一下打开；点 ⓘ 编辑名称和要显示/隐藏的元素；左滑设为启动网址；右滑编辑或删除；长按看更多。")
                }

                // ---------- 启动 ----------
                Section {
                    Toggle("启动时恢复上次的标签页", isOn: $store.openLastOnLaunch)
                    if !store.openLastOnLaunch {
                        HStack {
                            Text("启动网址")
                            Spacer()
                            Text(store.homeURL.isEmpty ? "未设置" : store.homeURL)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                } header: {
                    Text("启动")
                } footer: {
                    Text(store.openLastOnLaunch ? "每次打开 App 恢复上次打开的所有标签页（无痕标签页除外）。" : "在网址列表里左滑某个网址可以设为启动网址（带 ★）。")
                }

                // ---------- 浏览器 ----------
                Section {
                    Picker("搜索引擎", selection: $engine) {
                        ForEach(SearchEngine.allCases) { e in Text(e.name).tag(e) }
                    }
                    .onChange(of: engine) { BrowserPrefs.searchEngine = $0 }
                    Toggle("网页要求新窗口时打开新标签页", isOn: $blankNewTab)
                        .onChange(of: blankNewTab) { BrowserPrefs.blankLinksInNewTab = $0 }
                    Toggle("所有页面都在新标签页打开", isOn: $openAllNewTab)
                        .onChange(of: openAllNewTab) { BrowserPrefs.openAllInNewTab = $0 }
                    Toggle("用内置播放器（不使用系统播放器）", isOn: $webPlayer)
                        .onChange(of: webPlayer) { BrowserPrefs.webPlayer = $0 }
                    NavigationLink {
                        HistoryView(history: web.history, web: web)
                    } label: {
                        HStack {
                            Text("历史记录")
                            Spacer()
                            Text("\(web.history.entries.count)").foregroundColor(.secondary)
                        }
                    }
                    Toggle("忽略所有 HTTPS 证书错误", isOn: $ignoreCerts)
                        .onChange(of: ignoreCerts) { TLSTrust.allowAll = $0 }
                    if !certExceptions.isEmpty {
                        NavigationLink {
                            CertExceptionsView(hosts: $certExceptions)
                        } label: {
                            HStack {
                                Text("已信任的证书例外")
                                Spacer()
                                Text("\(certExceptions.count) 个网站").foregroundColor(.secondary)
                            }
                        }
                    }
                    Button("清除历史记录", role: .destructive) {
                        web.history.clear(since: nil)
                        alertText = "历史记录已清除"
                    }
                    Button("清除 Cookie 和网站数据…", role: .destructive) { confirmClearData = true }
                } header: {
                    Text("浏览器")
                } footer: {
                    Text("关闭「新窗口」开关后，网页里 target=_blank 的链接会在当前页打开。长按链接始终可以选「在新标签页打开」。\n\n「忽略证书错误」用于自签名证书、内网设备、Burp / Charles 抓包等情况，对所有网页、脚本请求、AI 抓取和抓包重放生效；平时建议关闭，遇到证书错误时单独选「仍然访问」即可。")
                }
                .confirmationDialog("清除所有网站的 Cookie、登录状态和缓存？", isPresented: $confirmClearData, titleVisibility: .visible) {
                    Button("只清除缓存", role: .destructive) {
                        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
                        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {}
                        alertText = "缓存已清除"
                    }
                    Button("全部清除（会退出所有网站的登录）", role: .destructive) {
                        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                                                                modifiedSince: .distantPast) {}
                        alertText = "Cookie 和网站数据已清除"
                    }
                }

                // ---------- 当前页面 ----------
                if let url = web.currentURL {
                    Section("当前页面") {
                        Text(url.absoluteString)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                        if let cfg = web.currentConfig {
                            Text("使用：\(cfg.name)（显示 \(cfg.selectors.count) 条，隐藏 \(cfg.hiddenSelectors.count) 条）")
                                .font(.footnote)
                        } else {
                            Text("不在网址列表中，显示整页").font(.footnote)
                        }
                        Button("把当前页面加入网址列表（单独配置）") {
                            let name = web.pageTitle.isEmpty ? (url.host ?? "新网址") : web.pageTitle
                            let norm = ConfigStore.normalizedURLString(url.absoluteString)
                            if store.configs.contains(where: { ConfigStore.normalizedURLString($0.url) == norm }) {
                                alertText = "这个网址已经在列表里了"
                            } else {
                                store.configs.append(SiteConfig(name: name, url: url.absoluteString,
                                                                selectors: [], matchWholeSite: false))
                                alertText = "已加入网址列表"
                            }
                        }
                    }
                }

                // ---------- 安全 ----------
                Section {
                    Toggle("进入密码", isOn: $lockEnabled)
                        .onChange(of: lockEnabled) { TimePasscode.enabled = $0 }
                } header: {
                    Text("安全")
                } footer: {
                    Text("打开 App 或从后台切回时显示计算器，可以正常计算；输入密码（当前时间的时分，如 17:20 输入 1720、03:21 输入 0321）就直接进入。")
                }

                // ---------- 备份 ----------
                Section {
                    Button("导出全部网址和配置到剪贴板") {
                        UIPasteboard.general.string = store.exportJSON()
                        alertText = "已复制到剪贴板"
                    }
                    Button("从剪贴板导入") {
                        let ok = store.importJSON(UIPasteboard.general.string ?? "")
                        alertText = ok ? "导入成功" : "剪贴板内容不是有效的配置"
                    }
                } header: {
                    Text("备份")
                } footer: {
                    Text(versionText)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 16)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert(alertText ?? "", isPresented: Binding(
                get: { alertText != nil },
                set: { if !$0 { alertText = nil } }
            )) {
                Button("好") {}
            }
        }
        .navigationViewStyle(.stack)
    }

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "K专用 版本 \(v)（\(b)）"
    }

    // 一行网址：点击打开，ⓘ 编辑
    private func siteRow(_ cfg: SiteConfig) -> some View {
        let isCurrent = web.currentConfig?.id == cfg.id
        return HStack(spacing: 10) {
            Button {
                open(cfg.url)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: store.isHome(cfg) ? "star.fill" : "globe")
                        .foregroundColor(store.isHome(cfg) ? .orange : .accentColor)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cfg.name.isEmpty ? cfg.url : cfg.name)
                            .foregroundColor(.primary)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .lineLimit(1)
                        Text(cfg.url)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("显示 \(cfg.selectors.count) · 隐藏 \(cfg.hiddenSelectors.count)\(cfg.matchWholeSite ? " · 整站" : "")")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                    if isCurrent {
                        Text("当前").font(.caption2).foregroundColor(.accentColor)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            Button {
                editingID = cfg.id
            } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
        }
    }

    private func addSite(open shouldOpen: Bool) {
        guard let cfg = store.addSite(name: newName, url: newURL) else {
            alertText = "网址格式不对"
            return
        }
        newName = ""
        newURL = ""
        if shouldOpen { open(cfg.url) }
    }

    private func open(_ url: String) {
        web.load(url)
        dismiss()
    }

    private func delete(_ cfg: SiteConfig) {
        store.configs.removeAll { $0.id == cfg.id }
        if store.isHome(cfg) { store.homeURL = store.configs.first?.url ?? "" }
    }
}

struct ConfigEditView: View {
    @Binding var config: SiteConfig
    var onOpen: (String) -> Void


    var body: some View {
        Form {
            Section {
                TextField("名称", text: $config.name)
                TextField("网址 / 匹配规则", text: $config.url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Toggle("整站使用（同域名所有页面）", isOn: $config.matchWholeSite)
                Button("打开这个网址") { onOpen(config.url) }
            } header: {
                Text("基本信息")
            } footer: {
                Text("网址支持三种写法：\n· 普通网址 https://google.com/1234/1/ —— 该网址开头的页面都匹配（或开启「整站使用」匹配整个域名）\n· 通配符 https://google.com/1234/1/* —— * 代表任意字符\n· 正则式 /^https://google\\.com/\\d+/ —— 两边加斜杠\n多条配置都匹配时，写得越具体（越长、带 * 或正则）优先级越高。")
            }

            SelectorListSection(
                title: "只显示的元素",
                footer: "一般不用手写：在主界面切到「选元素」点网页即可自动添加。左滑可删除。",
                placeholder: "手动添加，如 .article 或 #player",
                list: $config.selectors)

            SelectorListSection(
                title: "隐藏（去掉）的元素",
                footer: "这些元素总是被去掉，比如广告、弹窗、悬浮条。可以和上面的“只显示”一起用。",
                placeholder: "手动添加，如 .ad-banner",
                list: $config.hiddenSelectors)
        }
        .navigationTitle(config.name)
        .toolbar { EditButton() }
    }
}

struct SelectorListSection: View {
    let title: String
    let footer: String
    let placeholder: String
    @Binding var list: [String]
    @State private var newSelector = ""

    var body: some View {
        Section {
            ForEach(list.indices, id: \.self) { i in
                TextField("CSS 选择器", text: Binding(
                    get: { i < list.count ? list[i] : "" },
                    set: { if i < list.count { list[i] = $0 } }
                ))
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            }
            .onDelete { list.remove(atOffsets: $0) }
            .onMove { list.move(fromOffsets: $0, toOffset: $1) }

            HStack {
                TextField(placeholder, text: $newSelector)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Button("添加") {
                    let s = newSelector.trimmed
                    guard !s.isEmpty else { return }
                    if !list.contains(s) { list.append(s) }
                    newSelector = ""
                }
                .disabled(newSelector.trimmed.isEmpty)
            }
        } header: {
            Text("\(title)（\(list.count)）")
        } footer: {
            Text(footer)
        }
    }
}


struct CertExceptionsView: View {
    @Binding var hosts: [String]

    var body: some View {
        List {
            Section {
                ForEach(hosts, id: \.self) { h in Text(h).font(.body.monospaced()) }
                    .onDelete { idx in
                        for i in idx { TLSTrust.removeException(hosts[i]) }
                        hosts = TLSTrust.exceptions
                    }
            } footer: {
                Text("这些网站的证书错误会被忽略（选过「仍然访问」或「总是信任这个网站」）。左滑删除。")
            }
            Section {
                Button("全部删除", role: .destructive) {
                    TLSTrust.clearExceptions()
                    hosts = []
                }
            }
        }
        .navigationTitle("证书例外")
    }
}

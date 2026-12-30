import SwiftUI
import WebKit

/// 显示当前标签页的网页（切换标签页时换成对应的 WKWebView）
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .systemBackground
        attach(to: v)
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        if webView.superview !== v {
            v.subviews.forEach { $0.removeFromSuperview() }
            attach(to: v)
        }
    }

    private func attach(to v: UIView) {
        webView.removeFromSuperview()
        webView.frame = v.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        v.addSubview(webView)
    }
}

struct ContentView: View {
    @StateObject private var store: ConfigStore
    @StateObject private var web: WebController

    @State private var showSettings = false
    @State private var showCapture = false
    @State private var showAI = false
    @State private var showScripts = false
    @State private var showSniffer = false
    @State private var showShare = false
    @State private var showElementTools = false
    @State private var showBookmarks = false
    @State private var editingBookmark: Bookmark?
    @State private var showTabs = false
    @State private var showHistory = false
    @State private var showDownloads = false
    @State private var didInitialLoad = false

    init() {
        let s = ConfigStore()
        _store = StateObject(wrappedValue: s)
        _web = StateObject(wrappedValue: WebController(store: s))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if web.isLoading {
                ProgressView(value: web.progress)
                    .progressViewStyle(.linear)
                    .frame(height: 2)
            } else {
                Divider()
            }

            ZStack {
                WebViewContainer(webView: web.webView)
                // 空白标签页：显示收藏和最近访问
                if web.currentURL == nil && !web.isLoading {
                    StartPageView(web: web, bookmarks: web.bookmarks, history: web.history)
                }
            }

            bottomBar
        }
        .onAppear {
            guard !didInitialLoad else { return }
            didInitialLoad = true
            // 开启「启动时打开上次浏览的网址」时恢复上次的所有标签页
            if store.openLastOnLaunch && web.restoreTabs() { return }
            let start = store.launchURL
            if start.isEmpty {
                web.focusAddressToken += 1
            } else {
                web.load(start)
            }
        }
        .modifier(TranslationHost(translator: web.translator))
        .alert(web.translator.message ?? "", isPresented: Binding(
            get: { web.translator.message != nil },
            set: { if !$0 { web.translator.message = nil } }
        )) {
            Button("好") {}
        }
        .sheet(isPresented: $showTabs) {
            TabsView(web: web)
        }
        .sheet(isPresented: $showHistory) {
            HistoryView(history: web.history, web: web)
        }
        .sheet(isPresented: $showDownloads) {
            DownloadsView(downloads: web.downloads)
        }
        .confirmationDialog("图片", isPresented: Binding(
            get: { web.imagePress != nil },
            set: { if !$0 { web.imagePress = nil } }
        ), titleVisibility: .visible, presenting: web.imagePress) { img in
            Button("在新标签页打开图片") { web.newTab(url: img.src, isPrivate: web.currentTab.isPrivate) }
            Button("保存到相册") { saveImage(img.src) }
            Button("复制图片") { copyImage(img.src) }
            Button("复制图片地址") {
                UIPasteboard.general.string = img.src
                web.showToast("已复制图片地址")
            }
            Button("分享图片") {
                Task { @MainActor in
                    if let i = await UIHelpers.loadImage(img.src, webView: web.webView) { UIHelpers.share([i]) }
                    else { web.showToast("图片加载失败") }
                }
            }
            if let u = URL(string: img.src), !img.src.hasPrefix("data:") {
                Button("下载图片文件") { web.downloadURL(u) }
            }
            Button("取消", role: .cancel) {}
        } message: { img in
            Text(img.alt.isEmpty ? img.src : img.alt)
        }
        .sheet(isPresented: $showBookmarks) {
            BookmarksView(bookmarks: web.bookmarks, web: web)
        }
        .sheet(item: $editingBookmark) { b in
            BookmarkEditView(bookmarks: web.bookmarks, bookmark: b)
        }
        .sheet(isPresented: $showShare) {
            if let u = web.currentURL {
                ShareSheet(items: [u])
            }
        }
        .sheet(isPresented: $showAI) {
            AIView(agent: web.ai)
        }
        .sheet(isPresented: $showSniffer) {
            SnifferView(web: web)
        }
        .sheet(isPresented: $showScripts) {
            ScriptsView(scripts: web.scripts, web: web)
        }
        .overlay(alignment: .bottom) {
            if let t = web.toast {
                Text(t)
                    .font(.footnote)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 80)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showCapture) {
            CaptureView(capture: web.capture, onOpenURL: { u in web.newTab(url: u) })
        }
        .onAppear {
            web.requestShowBrowser = {
                showCapture = false; showSettings = false; showAI = false
                showScripts = false; showBookmarks = false; showTabs = false
                showHistory = false; showDownloads = false
            }
        }
        .onOpenURL { url in
            // 从「文件」App 或其他 App 分享过来的抓包文件
            guard url.isFileURL, CaptureFileImport.isPacketFile(url) else { return }
            Task {
                let r = await CaptureFileImport.load(urls: [url])
                web.capture.pendingImport = r
                showCapture = true
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(store: store, web: web,
                         onOpenCapture: { showCapture = true },
                         onOpenAI: { showAI = true },
                         onOpenScripts: { showScripts = true })
        }
        .sheet(item: $web.pickedForExtract, onDismiss: { web.clearHighlight() }) { item in
            ExtractView(item: item,
                        referer: web.currentURL,
                        onOpen: { url in web.load(url) })
        }
        .confirmationDialog(
            "处理这个元素",
            isPresented: Binding(
                get: { web.pickedForAdd != nil },
                set: { if !$0 { web.pickedForAdd = nil } }
            ),
            titleVisibility: .visible,
            presenting: web.pickedForAdd
        ) { el in
            if !el.playerSelector.isEmpty {
                Button("选中整个播放器（推荐）") {
                    web.addSelector(el.playerSelector)
                }
            }
            Button("只显示这一个元素") {
                web.addSelector(el.selector)
            }
            if !el.classSelector.isEmpty {
                Button("显示所有同类元素（\(el.classSelector)）") {
                    web.addSelector(el.classSelector)
                }
            }
            Button("隐藏这个元素（去掉）", role: .destructive) {
                web.addSelector(el.selector, hidden: true)
            }
            if !el.classSelector.isEmpty {
                Button("隐藏所有同类元素（\(el.classSelector)）", role: .destructive) {
                    web.addSelector(el.classSelector, hidden: true)
                }
            }
            Button("选择上一级（更大范围）") {
                web.selectParent()
            }
            Button("取消", role: .cancel) {
                web.clearHighlight()
            }
        } message: { el in
            Text(el.playerSelector.isEmpty
                 ? "<\(el.tag)> \(String(el.text.prefix(60)))\n\(el.selector)"
                 : "检测到播放器 \(el.playerDesc)，建议选“整个播放器”，否则控制栏/画面可能被隐藏")
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        AddressBar(store: store, web: web, translator: web.translator, bookmarks: web.bookmarks,
                   onOpenSettings: { showSettings = true },
                   onBookmark: { bookmarkCurrentPage() })
            .padding(.top, 6)
    }

    // MARK: - 底部栏

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()
            if showElementTools {
                elementPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                Divider()
            }
            browserToolbar
        }
        .background(Color(.systemBackground))
        .animation(.easeOut(duration: 0.2), value: showElementTools)
    }

    // 和浏览器一样的底部工具栏
    private var browserToolbar: some View {
        HStack(spacing: 0) {
            // 后退 / 前进：点一下后退前进，长按列出访问过的页面
            Menu {
                let items = Array(web.webView.backForwardList.backList.reversed().prefix(15))
                ForEach(items.indices, id: \.self) { i in
                    Button(items[i].title?.isEmpty == false ? items[i].title! : (items[i].url.host ?? items[i].url.absoluteString)) {
                        web.go(to: items[i])
                    }
                }
            } label: {
                toolbarIcon("chevron.backward")
            } primaryAction: {
                web.goBack()
            }
            .disabled(!web.canGoBack)
            .accessibilityLabel("后退")

            Menu {
                let items = Array(web.webView.backForwardList.forwardList.prefix(15))
                ForEach(items.indices, id: \.self) { i in
                    Button(items[i].title?.isEmpty == false ? items[i].title! : (items[i].url.host ?? items[i].url.absoluteString)) {
                        web.go(to: items[i])
                    }
                }
            } label: {
                toolbarIcon("chevron.forward")
            } primaryAction: {
                web.goForward()
            }
            .disabled(!web.canGoForward)
            .accessibilityLabel("前进")

            // 收藏夹：点一下打开收藏，长按选历史/下载
            Menu {
                Button { showBookmarks = true } label: { Label("收藏夹", systemImage: "book") }
                Button { showHistory = true } label: { Label("历史记录", systemImage: "clock") }
                Button { showDownloads = true } label: { Label("下载", systemImage: "arrow.down.circle") }
            } label: {
                toolbarIcon("book")
            } primaryAction: {
                showBookmarks = true
            }
            .accessibilityLabel("收藏夹")

            // 标签页（窗口）：点一下看所有标签页，长按新建/关闭
            Menu {
                Button { web.newTab() } label: { Label("新建标签页", systemImage: "plus.square.on.square") }
                Button { web.newTab(isPrivate: true) } label: { Label("新建无痕标签页", systemImage: "eye.slash") }
                Button(role: .destructive) { web.closeTab(id: web.currentTab.id) } label: {
                    Label("关闭这个标签页", systemImage: "xmark")
                }
            } label: {
                ZStack {
                    Image(systemName: "square")
                        .font(.system(size: 22, weight: .regular))
                    Text("\(min(web.tabs.count, 99))")
                        .font(.system(size: 10, weight: .bold))
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            } primaryAction: {
                web.takeSnapshot(of: web.currentTab) { showTabs = true }
            }
            .accessibilityLabel("\(web.tabs.count) 个标签页")

            moreMenu

            // 元素工具：点一下展开/收起
            Button {
                showElementTools.toggle()
                if !showElementTools {
                    web.mode = .browse
                    web.multiSelect = false
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "cursorarrow.rays")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundColor(showElementTools ? .white : .accentColor)
                        .frame(width: 40, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(showElementTools ? Color.accentColor : Color.clear)
                        )
                    // 当前网站有显示/隐藏规则时带个小点
                    if !showElementTools && hasRules {
                        Circle().fill(Color.orange).frame(width: 7, height: 7).offset(x: -3, y: 3)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(showElementTools ? "收起元素工具" : "元素工具")
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }

    /// 「更多」菜单：浏览器常用功能
    private var moreMenu: some View {
        Menu {
            Section {
                Button { showHistory = true } label: { Label("历史记录", systemImage: "clock") }
                Button { showDownloads = true } label: {
                    Label(web.downloads.activeCount > 0 ? "下载（\(web.downloads.activeCount) 个进行中）" : "下载",
                          systemImage: "arrow.down.circle")
                }
                Button {
                    let home = store.homeURL.isEmpty ? (store.configs.first?.url ?? "") : store.homeURL
                    if !home.isEmpty { web.load(home) } else { web.showToast("还没有设置主页（设置 → 网址列表里左滑设为启动）") }
                } label: { Label("主页", systemImage: "house") }
            }
            if let u = web.currentURL {
                Section {
                    Button { UIHelpers.share([u]) } label: { Label("分享", systemImage: "square.and.arrow.up") }
                    Button {
                        UIPasteboard.general.url = u
                        web.showToast("已复制网址")
                    } label: { Label("复制网址", systemImage: "doc.on.doc") }
                    Button { web.findInPage() } label: { Label("页内查找", systemImage: "doc.text.magnifyingglass") }
                    Button { showSniffer = true } label: { Label("嗅探媒体（图片 / 视频）", systemImage: "wand.and.stars.inverse") }
                    Button { web.toggleDesktop() } label: {
                        Label(web.currentTab.desktop ? "请求移动版网站" : "请求桌面版网站",
                              systemImage: web.currentTab.desktop ? "iphone" : "desktopcomputer")
                    }
                    Button { UIApplication.shared.open(u) } label: { Label("用 Safari 打开", systemImage: "safari") }
                }
                Section("文字大小 \(Int((web.pageZoom * 100).rounded()))%") {
                    Button { web.setZoom(web.pageZoom + 0.1) } label: { Label("放大", systemImage: "textformat.size.larger") }
                    Button { web.setZoom(web.pageZoom - 0.1) } label: { Label("缩小", systemImage: "textformat.size.smaller") }
                    if abs(web.pageZoom - 1) > 0.01 {
                        Button { web.setZoom(1) } label: { Label("恢复默认", systemImage: "arrow.counterclockwise") }
                    }
                }
            }
            Section {
                Button { web.newTab(isPrivate: true) } label: { Label("新建无痕标签页", systemImage: "eye.slash") }
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                toolbarIcon("ellipsis.circle")
                if web.downloads.activeCount > 0 {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7).offset(x: -14, y: 9)
                }
            }
        }
        .accessibilityLabel("更多")
    }

    private func toolbarIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19, weight: .regular))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }

    private func saveImage(_ src: String) {
        Task { @MainActor in
            if let i = await UIHelpers.loadImage(src, webView: web.webView) {
                UIImageWriteToSavedPhotosAlbum(i, nil, nil, nil)
                web.showToast("已保存到相册")
            } else {
                web.showToast("图片加载失败")
            }
        }
    }

    private func copyImage(_ src: String) {
        Task { @MainActor in
            if let i = await UIHelpers.loadImage(src, webView: web.webView) {
                UIPasteboard.general.image = i
                web.showToast("已复制图片")
            } else {
                web.showToast("图片加载失败")
            }
        }
    }

    private func toolbarButton(_ icon: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .regular))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    /// ☆：没收藏就添加，已收藏就编辑（可移动文件夹或删除）
    private func bookmarkCurrentPage() {
        guard let u = web.currentURL else { return }
        if let b = web.bookmarks.find(url: u) {
            editingBookmark = b
        } else {
            editingBookmark = Bookmark(title: web.pageTitle, url: u.absoluteString,
                                       folder: web.bookmarks.folders.first ?? BookmarkStore.defaultFolder)
        }
    }

    private var hasRules: Bool {
        guard let c = web.currentConfig else { return false }
        return !c.selectors.isEmpty || !c.hiddenSelectors.isEmpty
    }

    // 元素工具面板（浏览/选元素/提取、显示整页、多选、撤销）
    private var elementPanel: some View {
        VStack(spacing: 6) {
            if web.mode != .browse && web.multiSelect {
                multiActionBar
            }
            HStack(spacing: 10) {
                Picker("模式", selection: $web.mode) {
                    ForEach(InteractionMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                Button {
                    web.filterOn.toggle()
                } label: {
                    Image(systemName: web.filterOn ? "eye.slash.fill" : "eye")
                        .frame(width: 30)
                }
                .accessibilityLabel(web.filterOn ? "显示整页" : "只显示选中元素")

                if web.mode != .browse {
                    Button {
                        web.multiSelect.toggle()
                    } label: {
                        Image(systemName: web.multiSelect ? "checkmark.circle.fill" : "checkmark.circle")
                            .frame(width: 30)
                    }
                    .accessibilityLabel(web.multiSelect ? "关闭多选" : "多选")
                }

                if web.mode == .pick {
                    Button {
                        web.undoLastSelector()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .frame(width: 30)
                    }
                    .disabled(!web.canUndo)
                    .accessibilityLabel("撤销上一次添加")
                }
            }
            .padding(.horizontal, 12)

            Text(statusText)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var titleText: String {
        if let c = web.currentConfig, !c.name.isEmpty { return c.name }
        return web.pageTitle.isEmpty ? "K专用" : web.pageTitle
    }

    // 多选时的操作条
    private var multiActionBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(web.selectedCount) 个")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            Button("清空") { web.clearSelection() }
                .font(.subheadline)
                .disabled(web.selectedCount == 0)
            Spacer()
            if web.mode == .pick {
                Button {
                    web.applySelected(hidden: true)
                } label: {
                    Label("隐藏", systemImage: "eye.slash")
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(web.selectedCount == 0)
                Button {
                    web.applySelected(hidden: false)
                } label: {
                    Label("只显示", systemImage: "eye")
                }
                .buttonStyle(.borderedProminent)
                .disabled(web.selectedCount == 0)
            } else {
                Button {
                    web.extractSelected()
                } label: {
                    Label("提取全部", systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(.borderedProminent)
                .disabled(web.selectedCount == 0)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
    }

    private var statusText: String {
        let n = web.currentConfig?.selectors.count ?? 0
        let h = web.currentConfig?.hiddenSelectors.count ?? 0
        let summary = "显示 \(n) 条 · 隐藏 \(h) 条"
        switch web.mode {
        case .pick:
            if web.multiSelect { return "多选：依次点元素，再点一次取消，然后选「只显示」或「隐藏」" }
            return "点元素选择只显示或隐藏（\(summary)）"
        case .extract:
            if web.multiSelect { return "多选：依次点要提取的元素，然后点「提取全部」" }
            return "点击元素提取文字、链接、图片、音视频"
        case .browse:
            if !web.filterOn { return "正在显示整页（\(summary)）" }
            if n == 0 && h == 0 { return "此网址还没有配置，切到「选元素」开始挑选" }
            var parts: [String] = []
            if n > 0 { parts.append("显示 \(web.matchCount) 个元素") }
            if h > 0 { parts.append("已隐藏 \(web.hiddenCount) 个") }
            return parts.joined(separator: " · ")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.and.hand.point.up.left")
                .font(.system(size: 44))
                .foregroundColor(.secondary)
            Text("先在设置里填写网址")
                .font(.headline)
            Button("打开设置") { showSettings = true }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}


/// 顶部带文字的小按钮
struct PillButton: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .foregroundColor(color)
            .background(Capsule().fill(color.opacity(0.13)))
        }
        .buttonStyle(.borderless)
    }
}

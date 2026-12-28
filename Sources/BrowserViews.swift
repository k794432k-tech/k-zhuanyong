import SwiftUI
import UIKit
import WebKit
import QuickLook

// MARK: - 标签页（窗口）切换

struct TabsView: View {
    @ObservedObject var web: WebController
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCloseAll = false

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationView {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(web.tabs) { tab in
                            TabCard(tab: tab, isCurrent: tab.id == web.currentTab.id,
                                    onSelect: { web.select(id: tab.id); dismiss() },
                                    onClose: { withAnimation { web.closeTab(id: tab.id) } })
                                .id(tab.id)
                        }
                    }
                    .padding(14)
                }
                .onAppear { proxy.scrollTo(web.currentTab.id, anchor: .center) }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("\(web.tabs.count) 个标签页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Menu {
                        Button(role: .destructive) { confirmCloseAll = true } label: {
                            Label("关闭全部标签页", systemImage: "xmark.square")
                        }
                        if web.tabs.contains(where: { $0.isPrivate }) {
                            Button(role: .destructive) { web.closeAllTabs(privateOnly: true) } label: {
                                Label("关闭全部无痕标签页", systemImage: "eye.slash")
                            }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        web.newTab(isPrivate: true)
                        dismiss()
                    } label: { Label("无痕", systemImage: "eye.slash") }
                    Spacer()
                    Button {
                        web.newTab()
                        dismiss()
                    } label: { Image(systemName: "plus").font(.system(size: 20, weight: .semibold)) }
                    Spacer()
                    Button("完成") { dismiss() }.font(.body.weight(.semibold))
                }
            }
            .confirmationDialog("关闭全部 \(web.tabs.count) 个标签页？", isPresented: $confirmCloseAll, titleVisibility: .visible) {
                Button("关闭全部", role: .destructive) { web.closeAllTabs(); dismiss() }
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct TabCard: View {
    @ObservedObject var tab: BrowserTab
    let isCurrent: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                if tab.isPrivate { Image(systemName: "eye.slash.fill").font(.caption2) }
                Text(tab.displayTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundColor(isCurrent ? .white : .primary)
            .padding(.leading, 8)
            .padding(.trailing, 30)   // 给右上角的关闭按钮留位置
            .padding(.vertical, 6)
            .background(isCurrent ? Color.accentColor : (tab.isPrivate ? Color(.systemGray3) : Color(.secondarySystemBackground)))

            ZStack {
                Color(.systemBackground)
                if let img = tab.snapshot {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .clipped()
                } else {
                    VStack(spacing: 6) {
                        Text(String((tab.url?.host ?? tab.displayTitle).replacingOccurrences(of: "www.", with: "").prefix(1)).uppercased())
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .foregroundColor(.secondary)
                        Text(tab.url?.host ?? (tab.pendingURL != nil ? "点开后加载" : "空白页"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .padding(6)
                }
            }
            .frame(height: 190)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isCurrent ? Color.accentColor : Color(.separator), lineWidth: isCurrent ? 3 : 0.5)
        )
        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        // 右上角的关闭按钮：直接点就关掉这个标签
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary, Color(.systemBackground))
                    .padding(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭标签页")
        }
        .contextMenu {
            Button { UIPasteboard.general.string = tab.displayURL } label: { Label("复制网址", systemImage: "doc.on.doc") }
            Button(role: .destructive, action: onClose) { Label("关闭", systemImage: "xmark") }
        }
    }
}

// MARK: - 历史记录

struct HistoryView: View {
    @ObservedObject var history: HistoryStore
    @ObservedObject var web: WebController
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var confirmClear = false

    var body: some View {
        NavigationView {
            List {
                if history.entries.isEmpty {
                    Text("还没有历史记录。无痕标签页不会留下记录。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(groups, id: \.title) { g in
                    Section(g.title) {
                        ForEach(g.items) { e in row(e) }
                            .onDelete { idx in for i in idx { history.delete(g.items[i].id) } }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "搜索历史记录")
            .navigationTitle("历史记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("清除") { confirmClear = true }.disabled(history.entries.isEmpty)
                }
            }
            .confirmationDialog("清除历史记录", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("最近一小时", role: .destructive) { history.clear(since: Date().addingTimeInterval(-3600)) }
                Button("今天", role: .destructive) { history.clear(since: Calendar.current.startOfDay(for: Date())) }
                Button("今天和昨天", role: .destructive) {
                    history.clear(since: Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: Date())))
                }
                Button("全部", role: .destructive) { history.clear(since: nil) }
            }
        }
        .navigationViewStyle(.stack)
    }

    private struct DayGroup { let title: String; let items: [HistoryEntry] }

    private var groups: [DayGroup] {
        let q = query.trimmed
        let list = q.isEmpty ? Array(history.entries.prefix(2000))
            : history.entries.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.url.localizedCaseInsensitiveContains(q) }
        let cal = Calendar.current
        let f = DateFormatter()
        f.dateFormat = "M月d日 EEEE"
        f.locale = Locale(identifier: "zh_CN")
        var out: [DayGroup] = []
        var curTitle = ""
        var cur: [HistoryEntry] = []
        for e in list {
            let t = cal.isDateInToday(e.date) ? "今天" : (cal.isDateInYesterday(e.date) ? "昨天" : f.string(from: e.date))
            if t != curTitle {
                if !cur.isEmpty { out.append(DayGroup(title: curTitle, items: cur)) }
                curTitle = t
                cur = []
            }
            cur.append(e)
        }
        if !cur.isEmpty { out.append(DayGroup(title: curTitle, items: cur)) }
        return out
    }

    private func row(_ e: HistoryEntry) -> some View {
        Button {
            web.load(e.url)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.title.isEmpty ? e.host : e.title).foregroundColor(.primary).lineLimit(1)
                    Text(e.url).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Text(timeText(e.date)).font(.caption2).foregroundColor(.secondary).monospacedDigit()
            }
        }
        .contextMenu {
            Button { web.newTab(url: e.url); dismiss() } label: { Label("在新标签页打开", systemImage: "plus.square.on.square") }
            Button { web.newTab(url: e.url, background: true) } label: { Label("在后台标签页打开", systemImage: "square.on.square") }
            Button { UIPasteboard.general.string = e.url } label: { Label("复制网址", systemImage: "doc.on.doc") }
            Button {
                if let u = URL(string: e.url), web.bookmarks.find(url: u) == nil {
                    web.bookmarks.upsert(Bookmark(title: e.title.isEmpty ? e.host : e.title, url: e.url,
                                                  folder: web.bookmarks.folders.first ?? BookmarkStore.defaultFolder))
                }
            } label: { Label("加入收藏夹", systemImage: "star") }
            Button(role: .destructive) { history.delete(e.id) } label: { Label("删除", systemImage: "trash") }
        }
    }

    private func timeText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
}

// MARK: - 下载

struct DownloadsView: View {
    @ObservedObject var downloads: DownloadStore
    @Environment(\.dismiss) private var dismiss
    @State private var preview: URL?

    var body: some View {
        NavigationView {
            List {
                if downloads.items.isEmpty {
                    Text("还没有下载。网页上无法直接显示的文件（压缩包、安装包、文档等）会自动下载；长按链接也可以选「下载链接文件」。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(downloads.items) { it in
                    DownloadRow(item: it, onOpen: { if let f = it.fileURL { preview = f } },
                                onCancel: { downloads.cancel(it) })
                        .swipeActions {
                            Button(role: .destructive) { downloads.delete(it) } label: { Label("删除", systemImage: "trash") }
                        }
                        .contextMenu {
                            if let f = it.fileURL, it.state == .finished {
                                Button { preview = f } label: { Label("打开", systemImage: "eye") }
                                Button { UIHelpers.share([f]) } label: { Label("分享 / 存储到文件", systemImage: "square.and.arrow.up") }
                            }
                            if !it.sourceURL.isEmpty {
                                Button { UIPasteboard.general.string = it.sourceURL } label: { Label("复制下载地址", systemImage: "link") }
                            }
                            Button(role: .destructive) { downloads.delete(it) } label: { Label("删除", systemImage: "trash") }
                        }
                }
                Section {
                    EmptyView()
                } footer: {
                    Text("下载的文件也可以在「文件」App → 我的 iPhone → K专用 → 下载 里找到。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .sheet(item: Binding(get: { preview.map { ShareFile(url: $0) } }, set: { if $0 == nil { preview = nil } })) { f in
                QuickLookView(url: f.url).ignoresSafeArea()
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct DownloadRow: View {
    @ObservedObject var item: DownloadItem
    let onOpen: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .foregroundColor(.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename).lineLimit(2)
                switch item.state {
                case .downloading:
                    ProgressView(value: item.progress)
                    Text("\(Int(item.progress * 100))%  \(formatBytes(Int(item.bytes)))")
                        .font(.caption2).foregroundColor(.secondary).monospacedDigit()
                case .finished:
                    Text(formatBytes(Int(item.bytes))).font(.caption).foregroundColor(.secondary)
                case .failed(let e):
                    Text("失败：\(e)").font(.caption).foregroundColor(.red).lineLimit(2)
                case .cancelled:
                    Text("已取消").font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            if item.state == .downloading {
                Button(action: onCancel) { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .buttonStyle(.borderless)
                    .foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if item.state == .finished { onOpen() } }
    }

    private var icon: String {
        let ext = (item.filename as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "webp", "heic": return "photo"
        case "mp4", "mov", "m4v", "webm": return "film"
        case "mp3", "m4a", "aac", "wav", "flac": return "music.note"
        case "pdf": return "doc.richtext"
        case "zip", "rar", "7z", "gz", "tar": return "doc.zipper"
        case "ipa", "apk": return "app.badge"
        default: return "doc"
        }
    }
}

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UINavigationController {
        let q = QLPreviewController()
        q.dataSource = context.coordinator
        return UINavigationController(rootViewController: q)
    }

    func updateUIViewController(_ vc: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

// MARK: - 空白标签页（起始页）

struct StartPageView: View {
    @ObservedObject var web: WebController
    @ObservedObject var bookmarks: BookmarkStore
    @ObservedObject var history: HistoryStore

    private let columns = [GridItem(.adaptive(minimum: 72), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if web.currentTab.isPrivate {
                    HStack(spacing: 10) {
                        Image(systemName: "eye.slash.fill").font(.title2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("无痕浏览").font(.headline)
                            Text("不会留下历史记录，登录状态和 Cookie 在关掉 App 后清除。").font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                }

                if !bookmarks.bookmarks.isEmpty {
                    Text("收藏").font(.title3.weight(.bold))
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                        ForEach(bookmarks.bookmarks.prefix(24)) { b in
                            Button { web.load(b.url) } label: { tile(title: b.title.isEmpty ? b.host : b.title, host: b.host) }
                                .buttonStyle(.plain)
                        }
                    }
                }

                let recent = uniqueRecent
                if !recent.isEmpty && !web.currentTab.isPrivate {
                    Text("最近访问").font(.title3.weight(.bold))
                    VStack(spacing: 0) {
                        ForEach(recent) { e in
                            Button { web.load(e.url) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(e.title.isEmpty ? e.host : e.title).foregroundColor(.primary).lineLimit(1)
                                        Text(e.host).font(.caption).foregroundColor(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 9)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 12)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                }

                if bookmarks.bookmarks.isEmpty && (recent.isEmpty || web.currentTab.isPrivate) {
                    VStack(spacing: 10) {
                        Image(systemName: "globe").font(.system(size: 40)).foregroundColor(.secondary)
                        Text("在上面的地址栏输入网址或搜索").foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
                }
            }
            .padding(16)
        }
        .background(Color(.systemBackground))
    }

    private var uniqueRecent: [HistoryEntry] {
        var seen = Set<String>()
        var out: [HistoryEntry] = []
        for e in history.entries where seen.insert(e.host).inserted {
            out.append(e)
            if out.count >= 8 { break }
        }
        return out
    }

    private func tile(title: String, host: String) -> some View {
        VStack(spacing: 6) {
            Text(String(host.replacingOccurrences(of: "www.", with: "").prefix(1)).uppercased())
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundColor(.white)
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: 14).fill(color(for: host)))
            Text(title).font(.caption2).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 80)
    }

    private func color(for s: String) -> Color {
        let palette: [Color] = [.blue, .purple, .orange, .pink, .teal, .indigo, .green, .red]
        let h = s.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        return palette[h % palette.count]
    }
}

// MARK: - 地址栏输入时的建议（收藏 + 历史）

struct AddressSuggestion: Identifiable {
    let id = UUID()
    let title: String
    let url: String
    let isBookmark: Bool
}

struct SuggestionsList: View {
    let items: [AddressSuggestion]
    let onPick: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { s in
                Button { onPick(s.url) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: s.isBookmark ? "star.fill" : "clock")
                            .font(.caption)
                            .foregroundColor(s.isBookmark ? .orange : .secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.subheadline).foregroundColor(.primary).lineLimit(1)
                            Text(s.url).font(.caption2).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 42)
            }
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
        .padding(.horizontal, 12)
    }
}

import SwiftUI
import UIKit

// MARK: - 收藏夹数据

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var url: String
    var folder: String
    var created = Date()

    var host: String { URL(string: url)?.host ?? url }
}

final class BookmarkStore: ObservableObject {
    static let defaultFolder = "收藏"

    @Published var bookmarks: [Bookmark] = [] { didSet { save() } }
    /// 文件夹顺序
    @Published var folders: [String] = [] { didSet { save() } }

    private let key = "ev.bookmarks"
    private let foldersKey = "ev.bookmarkFolders"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([Bookmark].self, from: d) {
            bookmarks = list
        }
        folders = UserDefaults.standard.stringArray(forKey: foldersKey) ?? [BookmarkStore.defaultFolder]
        if folders.isEmpty { folders = [BookmarkStore.defaultFolder] }
        // 书签里出现但文件夹列表里没有的，补上
        for f in bookmarks.map(\.folder) where !folders.contains(f) { folders.append(f) }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(bookmarks) { UserDefaults.standard.set(d, forKey: key) }
        UserDefaults.standard.set(folders, forKey: foldersKey)
    }

    func items(in folder: String) -> [Bookmark] {
        bookmarks.filter { $0.folder == folder }
    }

    func find(url: URL?) -> Bookmark? {
        guard let u = url else { return nil }
        let norm = ConfigStore.normalizedURLString(u.absoluteString)
        return bookmarks.first { ConfigStore.normalizedURLString($0.url) == norm }
    }

    func upsert(_ b: Bookmark) {
        if !folders.contains(b.folder) { folders.append(b.folder) }
        if let i = bookmarks.firstIndex(where: { $0.id == b.id }) {
            bookmarks[i] = b
        } else {
            bookmarks.append(b)
        }
    }

    func delete(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
    }

    func addFolder(_ name: String) {
        let n = name.trimmed
        guard !n.isEmpty, !folders.contains(n) else { return }
        folders.append(n)
    }

    func renameFolder(_ old: String, to new: String) {
        let n = new.trimmed
        guard !n.isEmpty, old != n else { return }
        if let i = folders.firstIndex(of: old) {
            if folders.contains(n) { folders.remove(at: i) } else { folders[i] = n }
        }
        for i in bookmarks.indices where bookmarks[i].folder == old { bookmarks[i].folder = n }
    }

    /// 删除文件夹：里面的书签一起删除
    func deleteFolder(_ name: String) {
        bookmarks.removeAll { $0.folder == name }
        folders.removeAll { $0 == name }
        if folders.isEmpty { folders = [BookmarkStore.defaultFolder] }
    }
}

// MARK: - 收藏夹界面（折叠列表）

struct BookmarksView: View {
    @ObservedObject var bookmarks: BookmarkStore
    @ObservedObject var web: WebController
    @Environment(\.dismiss) private var dismiss

    @State private var expanded: Set<String> = []
    @State private var query = ""
    @State private var editing: Bookmark?
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var renaming: String?
    @State private var deletingFolder: String?

    var body: some View {
        NavigationView {
            List {
                if bookmarks.bookmarks.isEmpty {
                    Text("还没有收藏。打开网页后点地址栏右边的 ☆，或右上角 ＋ 收藏当前网页。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if !query.trimmed.isEmpty {
                    searchResults
                } else {
                    ForEach(bookmarks.folders, id: \.self) { folder in
                        folderGroup(folder)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "搜索收藏的标题或网址")
            .navigationTitle("收藏夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            addCurrent()
                        } label: { Label("收藏当前网页", systemImage: "star") }
                        .disabled(web.currentURL == nil)
                        Button {
                            folderName = ""
                            newFolder = true
                        } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                        Button {
                            editing = Bookmark(title: "", url: "", folder: bookmarks.folders.first ?? BookmarkStore.defaultFolder)
                        } label: { Label("手动添加网址", systemImage: "link.badge.plus") }
                    } label: { Image(systemName: "plus") }
                }
            }
            .sheet(item: $editing) { b in
                BookmarkEditView(bookmarks: bookmarks, bookmark: b)
            }
            .alert("新建文件夹", isPresented: $newFolder) {
                TextField("文件夹名称", text: $folderName)
                Button("创建") {
                    bookmarks.addFolder(folderName)
                    expanded.insert(folderName.trimmed)
                }
                Button("取消", role: .cancel) {}
            }
            .alert("重命名文件夹", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("文件夹名称", text: $folderName)
                Button("确定") {
                    if let old = renaming {
                        let wasOpen = expanded.contains(old)
                        bookmarks.renameFolder(old, to: folderName)
                        if wasOpen { expanded.insert(folderName.trimmed) }
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("删除文件夹「\(deletingFolder ?? "")」和里面的所有收藏？",
                                isPresented: Binding(get: { deletingFolder != nil }, set: { if !$0 { deletingFolder = nil } }),
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let f = deletingFolder { bookmarks.deleteFolder(f) }
                }
            }
            .onAppear {
                // 默认展开当前网页所在的文件夹，没有就展开第一个
                if expanded.isEmpty {
                    if let b = bookmarks.find(url: web.currentURL) { expanded.insert(b.folder) }
                    else if let f = bookmarks.folders.first { expanded.insert(f) }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func folderGroup(_ folder: String) -> some View {
        let list = bookmarks.items(in: folder)
        return Section {
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(folder) },
                set: { if $0 { expanded.insert(folder) } else { expanded.remove(folder) } }
            )) {
                if list.isEmpty {
                    Text("空文件夹").font(.footnote).foregroundColor(.secondary)
                }
                ForEach(list) { b in row(b) }
                    .onDelete { idx in
                        for i in idx { bookmarks.delete(list[i].id) }
                    }
            } label: {
                HStack {
                    Image(systemName: expanded.contains(folder) ? "folder.fill" : "folder")
                        .foregroundColor(.accentColor)
                    Text(folder).font(.body.weight(.semibold))
                    Spacer()
                    Text("\(list.count)").font(.caption).foregroundColor(.secondary)
                }
                .contextMenu {
                    Button {
                        folderName = folder
                        renaming = folder
                    } label: { Label("重命名", systemImage: "pencil") }
                    Button(role: .destructive) {
                        deletingFolder = folder
                    } label: { Label("删除文件夹", systemImage: "trash") }
                }
            }
        }
    }

    private var searchResults: some View {
        let q = query.trimmed
        let list = bookmarks.bookmarks.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.url.localizedCaseInsensitiveContains(q)
        }
        return Section("搜索结果（\(list.count)）") {
            ForEach(list) { b in row(b, showFolder: true) }
        }
    }

    private func row(_ b: Bookmark, showFolder: Bool = false) -> some View {
        let isCurrent = bookmarks.find(url: web.currentURL)?.id == b.id
        return Button {
            web.load(b.url)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .foregroundColor(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(b.title.isEmpty ? b.host : b.title)
                        .foregroundColor(.primary)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .lineLimit(1)
                    Text(showFolder ? "\(b.folder) · \(b.host)" : b.url)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if isCurrent { Text("当前").font(.caption2).foregroundColor(.accentColor) }
            }
        }
        .contextMenu {
            Button { editing = b } label: { Label("编辑 / 移动", systemImage: "pencil") }
            Button { UIPasteboard.general.string = b.url } label: { Label("复制网址", systemImage: "doc.on.doc") }
            Button(role: .destructive) { bookmarks.delete(b.id) } label: { Label("删除", systemImage: "trash") }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { bookmarks.delete(b.id) } label: { Label("删除", systemImage: "trash") }
            Button { editing = b } label: { Label("编辑", systemImage: "pencil") }.tint(.blue)
        }
    }

    private func addCurrent() {
        guard let u = web.currentURL else { return }
        if let existing = bookmarks.find(url: u) {
            editing = existing
        } else {
            editing = Bookmark(title: web.pageTitle, url: u.absoluteString,
                               folder: bookmarks.folders.first ?? BookmarkStore.defaultFolder)
        }
    }
}

// MARK: - 添加 / 编辑书签

struct BookmarkEditView: View {
    @ObservedObject var bookmarks: BookmarkStore
    @State var bookmark: Bookmark
    @Environment(\.dismiss) private var dismiss
    @State private var newFolder = ""

    private var isNew: Bool { !bookmarks.bookmarks.contains { $0.id == bookmark.id } }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("标题", text: $bookmark.title)
                    TextField("网址", text: $bookmark.url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                Section("放在哪个文件夹") {
                    Picker("文件夹", selection: $bookmark.folder) {
                        ForEach(folderOptions, id: \.self) { f in
                            Label(f, systemImage: "folder").tag(f)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    HStack {
                        TextField("新建文件夹", text: $newFolder)
                        Button("添加") {
                            let n = newFolder.trimmed
                            guard !n.isEmpty else { return }
                            bookmarks.addFolder(n)
                            bookmark.folder = n
                            newFolder = ""
                        }
                        .disabled(newFolder.trimmed.isEmpty)
                    }
                }
                if !isNew {
                    Section {
                        Button("删除这个收藏", role: .destructive) {
                            bookmarks.delete(bookmark.id)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "添加收藏" : "编辑收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var b = bookmark
                        b.url = ConfigStore.fixURL(b.url)
                        if b.title.trimmed.isEmpty { b.title = URL(string: b.url)?.host ?? b.url }
                        bookmarks.upsert(b)
                        dismiss()
                    }
                    .disabled(bookmark.url.trimmed.isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var folderOptions: [String] {
        var f = bookmarks.folders
        if !f.contains(bookmark.folder) { f.append(bookmark.folder) }
        return f
    }
}

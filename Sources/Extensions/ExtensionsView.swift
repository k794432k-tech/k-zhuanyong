import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum ExtDownloader {
    static func data(_ urlString: String) async -> (Data?, String?) {
        guard let url = URL(string: urlString.trimmed) else { return (nil, "网址不对") }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue(NativeHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (d, _) = try await SSHManager.urlSession.data(for: req, delegate: TLSTrust.Delegate())
            return (d, nil)
        } catch { return (nil, TLSTrust.describe(error)) }
    }

    /// 从 Chrome 商店链接或 ID 取扩展 ID，并拼出 .crx 下载地址
    static func crxURL(fromStoreInput input: String) -> String? {
        let s = input.trimmed
        var id = ""
        if let r = s.range(of: "/detail/") {
            let rest = s[r.upperBound...]
            let parts = rest.split(separator: "/")
            // .../detail/<slug>/<id> 或 .../detail/<id>
            id = String(parts.last ?? "").split(separator: "?").first.map(String.init) ?? ""
        } else if s.range(of: #"^[a-p]{32}$"#, options: .regularExpression) != nil {
            id = s
        }
        id = id.filter { $0.isLetter || $0.isNumber }
        guard id.count == 32 else { return nil }
        return "https://clients2.google.com/service/update2/crx?response=redirect&acceptformat=crx2,crx3&prodversion=120.0&x=id%3D\(id)%26installsource%3Dondemand%26uc"
    }
}

struct ExtensionsView: View {
    @ObservedObject var store = ExtensionStore.shared
    @State private var importing = false
    @State private var showStore = false
    @State private var storeInput = ""
    @State private var showFilterURL = false
    @State private var filterInput = ""
    @State private var showFilterPaste = false
    @State private var pasteTitle = ""
    @State private var pasteText = ""
    @State private var busy = false
    @State private var message: ImportSummary?

    var body: some View {
        List {
            Section {
                NavigationLink { MarketView() } label: { Label("插件市场（精选推荐）", systemImage: "bag") }
                Button { importing = true } label: { Label("从 .crx / .zip 文件安装", systemImage: "square.and.arrow.down") }
                Button { storeInput = UIPasteboard.general.string ?? ""; showStore = true } label: {
                    Label("从 Chrome 商店链接 / ID 安装", systemImage: "globe")
                }
            } header: {
                Text("安装扩展")
            } footer: {
                Text("只支持「内容脚本」类扩展（暗色模式、页面美化、去广告元素、脚本注入等）。带弹窗、后台 service worker、密码管理器那种用 WebKit 内核跑不了，装进来那部分会被忽略。")
            }

            if !store.extensions.isEmpty {
                Section("已安装的扩展") {
                    ForEach(store.extensions) { ext in
                        NavigationLink { ExtensionDetailView(ext: ext) } label: { extRow(ext) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) { withAnimation { store.remove(ext.id) } } label: { Label("删除", systemImage: "trash") }
                            }
                    }
                }
            }

            Section {
                Button { filterInput = ""; showFilterURL = true } label: { Label("从网址订阅过滤规则", systemImage: "link") }
                Button { pasteTitle = ""; pasteText = UIPasteboard.general.string ?? ""; showFilterPaste = true } label: {
                    Label("粘贴过滤规则", systemImage: "doc.on.clipboard")
                }
                ForEach(store.filters) { f in
                    filterRow(f)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) { withAnimation { store.removeFilter(f.id) } } label: { Label("删除", systemImage: "trash") }
                        }
                }
                if !store.blocked.isEmpty {
                    NavigationLink { BlockedRulesView() } label: {
                        Label("已屏蔽的请求（\(store.blocked.count)）", systemImage: "hand.raised")
                    }
                }
            } header: {
                Text("广告拦截 / 过滤规则")
            } footer: {
                Text("支持 AdBlock Plus / uBlock / EasyList 语法（||域名^、##元素隐藏、$选项、@@例外）。用 iOS 系统的内容拦截实现，对所有网页生效。常用列表：EasyList、EasyList China、AdGuard Base。")
            }
        }
        .navigationTitle("扩展与拦截")
        .overlay { if busy { ProgressView("处理中…").padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
        .fileImporter(isPresented: $importing, allowedContentTypes: crxTypes, allowsMultipleSelection: true) { r in
            guard case .success(let urls) = r else { return }
            installFiles(urls)
        }
        .alert("从 Chrome 商店安装", isPresented: $showStore) {
            TextField("商店链接或 32 位扩展 ID", text: $storeInput)
            Button("取消", role: .cancel) {}
            Button("下载并安装") { installFromStore() }
        } message: {
            Text("粘贴 chromewebstore.google.com/detail/... 的链接，或扩展 ID。会从 Google 下载 .crx。")
        }
        .alert("订阅过滤规则", isPresented: $showFilterURL) {
            TextField("规则列表网址（https://…）", text: $filterInput)
            Button("取消", role: .cancel) {}
            Button("下载并添加") { addFilterFromURL() }
        }
        .sheet(isPresented: $showFilterPaste) {
            NavigationView {
                Form {
                    Section("名称") { TextField("过滤规则", text: $pasteTitle) }
                    Section("规则内容") {
                        TextEditor(text: $pasteText).font(.system(.caption, design: .monospaced)).frame(minHeight: 220)
                            .textInputAutocapitalization(.never).disableAutocorrection(true)
                    }
                }
                .navigationTitle("粘贴过滤规则").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showFilterPaste = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            let sub = store.addFilter(title: pasteTitle, text: pasteText, source: "粘贴")
                            showFilterPaste = false
                            message = ImportSummary(title: "已添加", message: "\(sub.title)：\(sub.ruleCount) 条规则" + (sub.skipped > 0 ? "，\(sub.skipped) 条不支持" : ""))
                        }.disabled(pasteText.trimmed.isEmpty)
                    }
                }
            }
        }
        .alert(item: $message) { m in Alert(title: Text(m.title), message: Text(m.message), dismissButton: .default(Text("好"))) }
    }

    private var crxTypes: [UTType] {
        var t: [UTType] = [.zip, .data, .item]
        if let crx = UTType(filenameExtension: "crx") { t.insert(crx, at: 0) }
        return t
    }

    private func extRow(_ ext: InstalledExtension) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { ext.enabled }, set: { store.setEnabled(ext.id, $0) })).labelsHidden()
            VStack(alignment: .leading, spacing: 3) {
                Text(ext.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("\(ext.kind) · v\(ext.version)" + (ext.scripts.isEmpty ? "" : " · \(ext.scripts.count) 个脚本")
                     + (ext.blockerRuleCount > 0 ? " · \(ext.blockerRuleCount) 条拦截" : ""))
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                if !ext.warnings.isEmpty {
                    Text("⚠︎ \(ext.warnings.count) 项未支持").font(.caption2).foregroundColor(.orange)
                }
            }
        }
    }

    private func filterRow(_ f: FilterSubscription) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { f.enabled }, set: { store.setFilterEnabled(f.id, $0) })).labelsHidden()
            VStack(alignment: .leading, spacing: 3) {
                Text(f.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("\(f.ruleCount) 条规则" + (f.skipped > 0 ? " · \(f.skipped) 条不支持" : "") + " · " + f.source)
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }
    }

    private func installFiles(_ urls: [URL]) {
        busy = true
        Task {
            var ok = 0, lines: [String] = []
            for url in urls {
                let acc = url.startAccessingSecurityScopedResource()
                defer { if acc { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let ext = try store.install(crxOrZip: data, source: url.lastPathComponent)
                    ok += 1
                    lines.append("✓ \(ext.name) v\(ext.version)")
                    for w in ext.warnings { lines.append("   · " + w) }
                } catch {
                    lines.append("✗ \(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            await MainActor.run {
                busy = false
                message = ImportSummary(title: ok > 0 ? "安装了 \(ok) 个扩展" : "安装失败", message: lines.joined(separator: "\n"))
            }
        }
    }

    private func installFromStore() {
        guard let crx = ExtDownloader.crxURL(fromStoreInput: storeInput) else {
            message = ImportSummary(title: "无法识别", message: "没认出扩展 ID。请粘贴商店链接或 32 位 ID。")
            return
        }
        busy = true
        Task {
            let (data, err) = await ExtDownloader.data(crx)
            await MainActor.run {
                busy = false
                guard let data else {
                    message = ImportSummary(title: "下载失败", message: err ?? "无法下载 .crx")
                    return
                }
                do {
                    let ext = try store.install(crxOrZip: data, source: "Chrome 商店")
                    message = ImportSummary(title: "已安装 \(ext.name)", message: (["v\(ext.version)"] + ext.warnings).joined(separator: "\n"))
                } catch {
                    message = ImportSummary(title: "安装失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func addFilterFromURL() {
        let src = filterInput.trimmed
        guard !src.isEmpty else { return }
        busy = true
        Task {
            let (data, err) = await ExtDownloader.data(src)
            await MainActor.run {
                busy = false
                guard let data, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    message = ImportSummary(title: "下载失败", message: err ?? "无法下载规则")
                    return
                }
                let title = String(src.split(separator: "/").last ?? "过滤规则")
                let sub = store.addFilter(title: title, text: text, source: src)
                message = ImportSummary(title: "已添加 \(sub.title)", message: "\(sub.ruleCount) 条规则" + (sub.skipped > 0 ? "，\(sub.skipped) 条不支持" : ""))
            }
        }
    }
}

struct ExtensionDetailView: View {
    let ext: InstalledExtension

    var body: some View {
        List {
            Section("信息") {
                LabeledContent("名称", value: ext.name)
                LabeledContent("版本", value: ext.version)
                LabeledContent("类型", value: ext.kind)
                LabeledContent("Manifest", value: "V\(ext.manifestVersion)")
                if !ext.desc.isEmpty { Text(ext.desc).font(.footnote).foregroundColor(.secondary) }
                LabeledContent("来源", value: ext.source)
            }
            if !ext.warnings.isEmpty {
                Section("未支持的部分") {
                    ForEach(ext.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle").font(.footnote).foregroundColor(.orange)
                    }
                }
            }
            if !ext.scripts.isEmpty {
                Section("内容脚本（\(ext.scripts.count)）") {
                    ForEach(Array(ext.scripts.enumerated()), id: \.offset) { _, s in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(s.matches.isEmpty ? "所有网站" : s.matches.joined(separator: "、"))
                                .font(.caption.weight(.medium)).lineLimit(2)
                            Text("\(s.runAt) · \(s.allFrames ? "所有框架" : "仅主框架") · \(s.code.count) 字符" + (s.css.isEmpty ? "" : " · 含 CSS"))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
            }
            if ext.blockerRuleCount > 0 {
                Section { LabeledContent("内置拦截规则", value: "\(ext.blockerRuleCount) 条") }
            }
        }
        .navigationTitle(ext.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct BlockedRulesView: View {
    @ObservedObject var store = ExtensionStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                if store.blocked.isEmpty {
                    Text("还没有屏蔽任何请求。在抓包列表里长按某条请求，或在详情里选「屏蔽这个地址 / 整个域名」。")
                        .foregroundColor(.secondary)
                }
                ForEach(store.blocked) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.label).font(.footnote.monospaced()).lineLimit(2)
                        Text(r.scope == "domain" ? "整个域名" : "按地址").font(.caption2).foregroundColor(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) { withAnimation { store.unblock(r.id) } } label: { Label("取消屏蔽", systemImage: "trash") }
                    }
                }
            } footer: {
                Text("被屏蔽的请求以后加载网页时都不会再发出（用 iOS 内容拦截实现）。左滑可以取消屏蔽，改动刷新页面后生效。")
            }
        }
        .navigationTitle("已屏蔽的请求")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
}

// MARK: - 插件市场（精选）

struct MarketItem: Identifiable {
    let id = UUID()
    let name: String
    let desc: String
    let kind: String      // "filter" 或 "ext"
    let payload: String   // filter: 规则网址；ext: Chrome 商店 ID
    var note: String = ""
}

enum Market {
    static let filters: [MarketItem] = [
        MarketItem(name: "EasyList", desc: "最常用的国际广告过滤规则，拦截绝大多数网页广告", kind: "filter", payload: "https://easylist.to/easylist/easylist.txt"),
        MarketItem(name: "EasyList China", desc: "中文网站广告规则，配合 EasyList 一起用", kind: "filter", payload: "https://easylist-downloads.adblockplus.org/easylistchina.txt"),
        MarketItem(name: "EasyPrivacy", desc: "拦截跟踪、统计、埋点脚本", kind: "filter", payload: "https://easylist.to/easylist/easyprivacy.txt"),
        MarketItem(name: "AdGuard 中文规则", desc: "AdGuard 的中文广告过滤", kind: "filter", payload: "https://filters.adtidy.org/extension/ublock/filters/224.txt"),
        MarketItem(name: "AdGuard 基础规则", desc: "AdGuard 通用广告过滤（替代 EasyList）", kind: "filter", payload: "https://filters.adtidy.org/extension/ublock/filters/2.txt"),
        MarketItem(name: "Fanboy 烦扰元素", desc: "拦截 Cookie 提示、订阅弹窗、社交按钮等烦人元素", kind: "filter", payload: "https://easylist.to/easylist/fanboy-annoyance.txt"),
        MarketItem(name: "Peter Lowe 广告/跟踪", desc: "广告和跟踪服务器域名列表", kind: "filter", payload: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=0&mimetype=plaintext"),
        MarketItem(name: "CJX's Annoyance", desc: "中文网站去烦扰补充规则", kind: "filter", payload: "https://raw.githubusercontent.com/cjx82630/cjxlist/master/cjx-annoyance.txt"),
    ]
    static let extensions: [MarketItem] = [
        MarketItem(name: "Dark Reader", desc: "给所有网站加暗色模式。内容脚本类，装进来基本可用", kind: "ext", payload: "eimadpbcbfnmbkopoojfekhnkhdbieeh"),
        MarketItem(name: "Stylus", desc: "给网站套用户自定义 CSS 样式", kind: "ext", payload: "clngdbkpkpeebahjckkjfobafhncgmne", note: "依赖后台存储，可能部分可用"),
    ]
}

struct MarketView: View {
    @ObservedObject var store = ExtensionStore.shared
    @State private var busy = ""
    @State private var message: ImportSummary?

    var body: some View {
        List {
            Section {
                ForEach(Market.filters) { item in marketRow(item) }
            } header: {
                Text("广告拦截 / 过滤规则（推荐，稳定可用）")
            } footer: {
                Text("点一下就下载并启用。建议组合：EasyList + EasyList China（或 AdGuard 中文）+ EasyPrivacy。")
            }
            Section {
                ForEach(Market.extensions) { item in marketRow(item) }
            } header: {
                Text("内容脚本类扩展")
            } footer: {
                Text("从 Chrome 商店下载 .crx 安装。只有「内容脚本」部分能在本 App 里跑，带后台/弹窗的功能用不了。")
            }
        }
        .navigationTitle("插件市场")
        .navigationBarTitleDisplayMode(.inline)
        .alert(item: $message) { m in Alert(title: Text(m.title), message: Text(m.message), dismissButton: .default(Text("好"))) }
    }

    @ViewBuilder
    private func marketRow(_ item: MarketItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.kind == "filter" ? "shield.lefthalf.filled" : "puzzlepiece.extension")
                .foregroundColor(item.kind == "filter" ? .green : .blue).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.subheadline.weight(.semibold))
                Text(item.desc).font(.caption).foregroundColor(.secondary).lineLimit(2)
                if !item.note.isEmpty { Text(item.note).font(.caption2).foregroundColor(.orange) }
            }
            Spacer(minLength: 4)
            if busy == item.id.uuidString {
                ProgressView()
            } else {
                Button("安装") { install(item) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
    }

    private func install(_ item: MarketItem) {
        busy = item.id.uuidString
        Task {
            if item.kind == "filter" {
                let (data, err) = await ExtDownloader.data(item.payload)
                await MainActor.run {
                    busy = ""
                    guard let data, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                        message = ImportSummary(title: "下载失败", message: err ?? "无法下载规则"); return
                    }
                    let sub = store.addFilter(title: item.name, text: text, source: item.payload)
                    message = ImportSummary(title: "已启用 \(item.name)", message: "\(sub.ruleCount) 条规则" + (sub.skipped > 0 ? "，\(sub.skipped) 条不支持" : ""))
                }
            } else {
                guard let crx = ExtDownloader.crxURL(fromStoreInput: item.payload) else { await MainActor.run { busy = "" }; return }
                let (data, err) = await ExtDownloader.data(crx)
                await MainActor.run {
                    busy = ""
                    guard let data else { message = ImportSummary(title: "下载失败", message: err ?? "无法下载 .crx"); return }
                    do {
                        let ext = try store.install(crxOrZip: data, source: "插件市场")
                        message = ImportSummary(title: "已安装 \(ext.name)", message: (["v\(ext.version)"] + ext.warnings).joined(separator: "\n"))
                    } catch {
                        message = ImportSummary(title: "安装失败", message: error.localizedDescription)
                    }
                }
            }
        }
    }
}

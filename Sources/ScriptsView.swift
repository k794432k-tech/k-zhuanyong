import SwiftUI
import UIKit

// MARK: - 代码编辑框（关闭智能引号/自动更正，否则 JS 会被改坏）

struct CodeEditor: UIViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat = 13

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.keyboardType = .asciiCapable
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .secondarySystemBackground
        tv.layer.cornerRadius = 8
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        tv.delegate = context.coordinator
        tv.text = text
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text { tv.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CodeEditor
        init(_ p: CodeEditor) { parent = p }
        func textViewDidChange(_ tv: UITextView) { parent.text = tv.text }
    }
}

// MARK: - 脚本管理

struct ScriptsView: View {
    @ObservedObject var scripts: ScriptStore
    @ObservedObject var web: WebController
    @Environment(\.dismiss) private var dismiss

    @State private var editing: UserScript?
    @State private var showImportURL = false
    @State private var importURL = ""
    @State private var importing = false
    @State private var message: String?
    @State private var expanded: Set<String> = []
    @State private var didSetupExpanded = false

    private var currentSite: String {
        ScriptStore.siteLabel(web.currentURL?.host ?? "")
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    NavigationLink(destination: JSConsoleView(web: web)) {
                        Label("JS 控制台（在当前页面运行代码）", systemImage: "terminal")
                    }
                }

                if scripts.scripts.isEmpty {
                    Section {
                        Text("还没有脚本。点右上角 ＋ 新建、粘贴或从网址导入（例如 Greasy Fork 上的 .user.js），也可以让 AI 帮你写。一个脚本可以选多个网站。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                // 按网站分组的折叠列表
                ForEach(scripts.grouped()) { group in
                    Section {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expanded.contains(group.site) },
                            set: { if $0 { expanded.insert(group.site) } else { expanded.remove(group.site) } }
                        )) {
                            ForEach(group.scripts) { sc in row(sc) }
                            Button {
                                newScript(for: group.site)
                            } label: {
                                Label("给这个网站新建脚本", systemImage: "plus")
                                    .font(.subheadline)
                            }
                        } label: {
                            siteHeader(group)
                        }
                    }
                }

                Section {
                    EmptyView()
                } footer: {
                    Text("点网站名展开/收起。一个脚本可以选多个网站，会出现在每个网站下面。改动脚本后刷新网页生效。支持 ==UserScript== 头、@match/@include/@exclude、@run-at，以及 GM_addStyle、GM_getValue/GM_setValue、GM_xmlhttpRequest（可跨域）、GM_setClipboard、GM_notification、GM_openInTab 等。")
                }
            }
            .onAppear {
                guard !didSetupExpanded else { return }
                didSetupExpanded = true
                // 默认展开当前网站和“所有网站”
                expanded.insert(currentSite)
                expanded.insert(ScriptStore.allSitesLabel)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("用户脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { addMenu }
            }
            .sheet(item: $editing) { sc in
                ScriptEditorView(scripts: scripts, web: web, script: sc)
            }
            .alert("从网址导入脚本", isPresented: $showImportURL) {
                TextField("https://…/xxx.user.js", text: $importURL)
                Button("导入") { importFromURL() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("例如 Greasy Fork 脚本页面上「安装此脚本」按钮的链接")
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("好") {}
            }
            .overlay {
                if importing { ProgressView("导入中…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func siteHeader(_ group: ScriptGroup) -> some View {
        let site = group.site
        let count = group.scripts.count
        let isCurrent = site == currentSite || (site == ScriptStore.allSitesLabel && web.currentURL != nil)
        let enabled = group.scripts.filter { $0.enabled }.count
        return HStack(spacing: 8) {
            Image(systemName: site == ScriptStore.allSitesLabel ? "globe" : "network")
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(site).font(.body.weight(.semibold)).lineLimit(1)
                if site == currentSite {
                    Text("当前网站").font(.caption2).foregroundColor(.green)
                }
            }
            Spacer()
            Text("\(enabled)/\(count)")
                .font(.caption)
                .foregroundColor(isCurrent ? .green : .secondary)
                .monospacedDigit()
        }
    }

    private func newScript(for site: String) {
        let match = site == ScriptStore.allSitesLabel ? "*://*/*" : ScriptStore.normalizeSite(site)
        let code = """
        // ==UserScript==
        // @name         新脚本
        // @match        \(match)
        // @run-at       document-idle
        // ==/UserScript==

        (function () {
          'use strict';
          // 在这里写代码
        })();
        """
        editing = scripts.makeScript(code: code)
    }

    private func row(_ sc: UserScript) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { scripts.script(sc.id)?.enabled ?? sc.enabled },
                set: { v in
                    if var s = scripts.script(sc.id) { s.enabled = v; scripts.upsert(s) }
                }
            ))
            .labelsHidden()

            VStack(alignment: .leading, spacing: 3) {
                Text(sc.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(sc.matches.isEmpty ? ScriptStore.allSitesLabel : Array(Set(sc.matches.map(ScriptStore.siteLabel))).sorted().joined(separator: "、"))
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                if let e = scripts.lastErrors[sc.id] {
                    Text("出错：" + e).font(.caption2).foregroundColor(.red).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture { editing = sc }
        .contextMenu {
            Button { editing = sc } label: { Label("编辑", systemImage: "pencil") }
            Button {
                Task { @MainActor in
                    if let e = await web.runScriptNow(sc) { message = "运行出错：\(e)" } else { web.showToast("已在当前页面运行") }
                }
            } label: { Label("在当前页面运行一次", systemImage: "play") }
            Button { UIPasteboard.general.string = sc.code } label: { Label("复制代码", systemImage: "doc.on.doc") }
            Button(role: .destructive) { scripts.delete(sc.id) } label: { Label("删除", systemImage: "trash") }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                withAnimation { scripts.delete(sc.id) }
            } label: { Label("删除", systemImage: "trash") }
            Button { editing = sc } label: { Label("编辑", systemImage: "pencil") }.tint(.blue)
        }
    }

    private var addMenu: some View {
        Menu {
            Button {
                newScript(for: web.currentURL == nil ? ScriptStore.allSitesLabel : currentSite)
            } label: { Label("新建脚本（当前网站）", systemImage: "plus") }
            Button {
                let code = UIPasteboard.general.string ?? ""
                guard !code.trimmed.isEmpty else { message = "剪贴板是空的"; return }
                editing = scripts.makeScript(code: code, fallbackName: "粘贴的脚本")
            } label: { Label("从剪贴板粘贴", systemImage: "doc.on.clipboard") }
            Button {
                importURL = ""
                showImportURL = true
            } label: { Label("从网址导入（.user.js）", systemImage: "link") }
        } label: {
            Image(systemName: "plus")
        }
    }

    private func importFromURL() {
        guard let u = ConfigStore.resolveInput(importURL) else { return }
        importing = true
        Task { @MainActor in
            let r = await NativeHTTP.request(u.absoluteString)
            importing = false
            if let e = r.error { message = "下载失败：\(e)"; return }
            guard r.text.contains("==UserScript==") else {
                message = "这个网址不是用户脚本（没有 ==UserScript== 头）。请用 .user.js 结尾的安装链接。"
                return
            }
            var sc = scripts.makeScript(code: r.text, fallbackName: u.lastPathComponent)
            sc.sourceURL = u.absoluteString
            editing = sc
        }
    }
}

// MARK: - 脚本编辑（网站 / 代码 / 设置）

struct ScriptEditorView: View {
    @ObservedObject var scripts: ScriptStore
    @ObservedObject var web: WebController
    @State var script: UserScript
    @Environment(\.dismiss) private var dismiss

    enum Tab: String, CaseIterable { case sites = "网站", code = "代码", settings = "设置" }
    @State private var tab: Tab = .code
    @State private var newSite = ""
    @State private var newExclude = ""
    @State private var result: String?
    @State private var lastCode = ""

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { t in Text(t.rawValue).tag(t) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                switch tab {
                case .sites: sitesPage
                case .code: codePage
                case .settings: settingsPage
                }

                if let r = result {
                    Text(r)
                        .font(.caption)
                        .foregroundColor(r.hasPrefix("✅") ? .green : (r.hasPrefix("⚠️") ? .orange : .red))
                        .padding(.horizontal, 12)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .navigationTitle(script.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        Task { @MainActor in await runNow() }
                    } label: { Image(systemName: "play.fill") }
                    .accessibilityLabel("保存并在当前页面运行")
                    Button("保存") { save(); dismiss() }
                        .font(.body.weight(.semibold))
                }
            }
            .onAppear { lastCode = script.code }
            .onChange(of: tab) { _ in syncFromCode() }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 网站

    private var sitesPage: some View {
        List {
            Section {
                if script.matches.isEmpty {
                    Label("所有网站都会运行", systemImage: "globe")
                        .foregroundColor(.secondary)
                }
                ForEach(script.matches.indices, id: \.self) { i in
                    siteRow(script.matches[i]) { script.matches.remove(at: i) }
                }
                .onDelete { script.matches.remove(atOffsets: $0) }

                HStack {
                    TextField("输入网站，如 bilibili.com", text: $newSite)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .onSubmit { addSite(newSite) }
                    Button("添加") { addSite(newSite) }
                        .disabled(newSite.trimmed.isEmpty)
                }
                if let host = web.currentURL?.host {
                    let rule = ScriptStore.normalizeSite(host)
                    if !script.matches.contains(rule) {
                        Button {
                            addSite(host)
                        } label: {
                            Label("添加当前网站（\(ScriptStore.siteLabel(host))）", systemImage: "plus.circle.fill")
                        }
                    }
                }
            } header: {
                Text("在这些网站运行（\(script.matches.count)）")
            } footer: {
                Text("可以添加任意多个网站。直接写域名（如 bilibili.com）会包含它的所有子域名和页面；也可以写 @match 规则，如 *://m.example.com/video/*。一个都不填表示所有网站。")
            }

            Section {
                ForEach(script.excludes.indices, id: \.self) { i in
                    siteRow(script.excludes[i]) { script.excludes.remove(at: i) }
                }
                .onDelete { script.excludes.remove(atOffsets: $0) }
                HStack {
                    TextField("不在这些网址运行", text: $newExclude)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Button("添加") {
                        let r = ScriptStore.normalizeSite(newExclude)
                        if !r.isEmpty && !script.excludes.contains(r) { script.excludes.append(r) }
                        newExclude = ""
                    }
                    .disabled(newExclude.trimmed.isEmpty)
                }
            } header: {
                Text("排除")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func siteRow(_ rule: String, remove: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(ScriptStore.siteLabel(rule)).font(.subheadline.weight(.medium))
                Text(rule).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            Button(action: remove) {
                Image(systemName: "minus.circle.fill").foregroundColor(.red)
            }
            .buttonStyle(.borderless)
        }
    }

    private func addSite(_ input: String) {
        let r = ScriptStore.normalizeSite(input)
        guard !r.isEmpty else { return }
        if !script.matches.contains(r) { script.matches.append(r) }
        newSite = ""
    }

    // MARK: 代码

    private var codePage: some View {
        VStack(spacing: 6) {
            Button {
                tab = .sites
            } label: {
                HStack {
                    Image(systemName: "network")
                    Text("运行在：" + (script.matches.isEmpty ? ScriptStore.allSitesLabel
                                      : Array(Set(script.matches.map(ScriptStore.siteLabel))).sorted().joined(separator: "、")))
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .font(.caption)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.borderless)
            CodeEditor(text: $script.code)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
        }
    }

    // MARK: 设置

    private var settingsPage: some View {
        Form {
            TextField("名称", text: $script.name)
            Toggle("启用", isOn: $script.enabled)
            Picker("运行时机", selection: $script.runAt) {
                ForEach(ScriptRunAt.allCases) { r in Text(r.title).tag(r) }
            }
            Toggle("也在 iframe 里运行", isOn: $script.allFrames)
            if !script.sourceURL.isEmpty {
                Section("来源") {
                    Text(script.sourceURL).font(.caption).foregroundColor(.secondary).textSelection(.enabled)
                }
            }
        }
    }

    // MARK: 保存

    /// 代码里的 ==UserScript== 头被手动改过：把名称、网站等读回来
    private func syncFromCode() {
        guard script.code != lastCode else { return }
        lastCode = script.code
        guard let m = ScriptStore.parseMeta(script.code) else { return }
        if let n = m.name, !n.isEmpty { script.name = n }
        script.matches = m.matches
        script.excludes = m.excludes
        if let r = m.runAt { script.runAt = r }
        script.allFrames = m.noframes ? false : script.allFrames
    }

    @discardableResult
    private func save() -> UserScript {
        syncFromCode()
        let saved = scripts.upsert(script)   // 保存时会自动把网站/名称写回代码头
        script = saved
        lastCode = saved.code
        return saved
    }

    @MainActor
    private func runNow() async {
        let s = save()
        if let e = await web.runScriptNow(s) {
            result = "❌ " + e
            return
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        if let e = scripts.lastErrors[s.id] {
            result = "❌ " + e
        } else if !ScriptStore.matches(s, url: web.currentURL?.absoluteString ?? "") {
            result = "⚠️ 已保存，但当前网页不在这个脚本的网站里，所以没有运行"
        } else {
            result = "✅ 已保存并在当前页面运行"
        }
    }
}

// MARK: - JS 控制台

struct ConsoleEntry: Identifiable {
    let id = UUID()
    let code: String
    let output: String
    let ok: Bool
}

struct JSConsoleView: View {
    @ObservedObject var web: WebController
    @State private var code = ""
    @State private var entries: [ConsoleEntry] = []
    @State private var running = false

    private let snippets: [(String, String)] = [
        ("标题", "document.title"),
        ("所有链接", "[...document.links].map(a => a.href).join('\\n')"),
        ("所有图片", "[...document.images].map(i => i.currentSrc || i.src).join('\\n')"),
        ("视频地址", "[...document.querySelectorAll('video, video source, audio')].map(v => v.currentSrc || v.src).filter(Boolean).join('\\n')"),
        ("Cookie", "document.cookie"),
        ("localStorage", "JSON.stringify(Object.assign({}, localStorage), null, 2)"),
        ("可编辑页面", "document.designMode = 'on'"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    if entries.isEmpty {
                        Text("在下面输入 JavaScript，点 ▶︎ 在当前网页运行。单个表达式直接显示结果；多行代码用 return 返回结果，可以用 await。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    ForEach(entries) { e in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("› " + e.code)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(4)
                            Text(String(e.output.prefix(20000)))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(e.ok ? .primary : .red)
                                .textSelection(.enabled)
                        }
                        .id(e.id)
                        .contextMenu {
                            Button("复制结果") { UIPasteboard.general.string = e.output }
                            Button("再次编辑") { code = e.code }
                        }
                    }
                }
                .listStyle(.plain)
                .onChange(of: entries.count) { _ in
                    if let last = entries.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(snippets.indices, id: \.self) { i in
                        Button(snippets[i].0) { code = snippets[i].1 }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 10)
            }
            .padding(.vertical, 6)

            HStack(alignment: .bottom, spacing: 8) {
                CodeEditor(text: $code, fontSize: 13)
                    .frame(height: 96)
                Button {
                    run()
                } label: {
                    if running { ProgressView() } else { Image(systemName: "play.circle.fill").font(.system(size: 34)) }
                }
                .disabled(code.trimmed.isEmpty || running)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
        }
        .navigationTitle("JS 控制台")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("清空") { entries = [] }.disabled(entries.isEmpty)
            }
        }
    }

    private func run() {
        let c = code
        running = true
        Task { @MainActor in
            let r = await web.runJS(c)
            entries.append(ConsoleEntry(code: c, output: r.text, ok: r.ok))
            running = false
        }
    }
}

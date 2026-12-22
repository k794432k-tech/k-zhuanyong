import SwiftUI
import UniformTypeIdentifiers
import SSHCore

// MARK: - SSH 隧道列表（设置 → 工具 → SSH 隧道）

struct SSHListView: View {
    @ObservedObject var mgr = SSHManager.shared
    @State private var editing: SSHProfile?
    @State private var creating = false

    var body: some View {
        List {
            Section {
                if mgr.profiles.isEmpty {
                    Text("还没有 SSH 连接，点右上角 ＋ 添加").foregroundColor(.secondary)
                }
                ForEach(mgr.profiles) { p in
                    SSHProfileRow(profile: p, session: mgr.session(p.id))
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                mgr.disconnect(p.id)
                                if mgr.browserProfileID == p.id { mgr.browserProfileID = nil }
                                mgr.profiles.removeAll { $0.id == p.id }
                            } label: { Label("删除", systemImage: "trash") }
                            Button { editing = p } label: { Label("编辑", systemImage: "pencil") }.tint(.blue)
                        }
                        .contextMenu {
                            Button { editing = p } label: { Label("编辑", systemImage: "pencil") }
                            Button {
                                var c = p
                                c.id = UUID()
                                c.name = p.displayName + " 副本"
                                mgr.profiles.append(c)
                            } label: { Label("复制一份", systemImage: "plus.square.on.square") }
                            Button { UIPasteboard.general.string = p.command } label: { Label("复制命令", systemImage: "doc.on.doc") }
                        }
                }
                .onMove { mgr.profiles.move(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("连接")
            } footer: {
                Text("每个连接就是一条完整的 ssh 命令，支持 -L / -R / -D / -J / -p / -i / -o / -N / -t 等常用参数。点开查看状态、日志和终端，左滑编辑或删除。")
            }

            Section {
                Picker("浏览器走隧道", selection: $mgr.browserProfileID) {
                    Text("不走（直连）").tag(UUID?.none)
                    ForEach(mgr.profiles) { p in Text(p.displayName).tag(UUID?.some(p.id)) }
                }
                if mgr.browserProfileID != nil {
                    Toggle("隧道没连上时禁止上网", isOn: $mgr.browserStrict)
                    HStack {
                        Text("状态")
                        Spacer()
                        Text(mgr.browserSocksPort.map { "已走隧道（SOCKS5 127.0.0.1:\($0)）" } ?? "等待连接")
                            .foregroundColor(mgr.browserProxied ? .green : .secondary)
                            .font(.footnote)
                    }
                }
            } header: {
                Text("浏览器")
            } footer: {
                Text("选中的连接连上后，App 里所有网页（包括无痕标签页、脚本请求、AI 抓取）都从服务器那边出去，相当于 ssh -D 再把浏览器代理设成它。打开「禁止上网」后，隧道断开时网页打不开，不会悄悄变成直连。")
            }

            Section {
                NavigationLink { SSHKeysView() } label: {
                    Label("密钥", systemImage: "key")
                }
                NavigationLink { SSHConfigEditView() } label: {
                    Label("SSH 配置（~/.ssh/config）", systemImage: "doc.text")
                }
                NavigationLink { SSHKnownHostsView() } label: {
                    Label("已知主机（known_hosts）", systemImage: "checkmark.shield")
                }
                NavigationLink { SSHPasswordsView() } label: {
                    Label("记住的密码", systemImage: "lock")
                }
            } header: {
                Text("密钥与配置")
            }

            Section {
                NavigationLink { SSHHelpView() } label: { Label("命令写法和例子", systemImage: "questionmark.circle") }
            }
        }
        .navigationTitle("SSH 隧道")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { creating = true } label: { Image(systemName: "plus") }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if !mgr.profiles.isEmpty { EditButton() }
            }
        }
        .sheet(item: $editing) { p in
            NavigationView {
                SSHProfileEditView(profile: p) { new in
                    if let i = mgr.profiles.firstIndex(where: { $0.id == new.id }) { mgr.profiles[i] = new }
                }
            }
        }
        .sheet(isPresented: $creating) {
            NavigationView {
                SSHProfileEditView(profile: SSHProfile(name: "", command: "ssh ")) { new in
                    mgr.profiles.append(new)
                }
            }
        }
    }
}

struct SSHProfileRow: View {
    let profile: SSHProfile
    @ObservedObject var session: SSHSession
    @ObservedObject var mgr = SSHManager.shared

    var body: some View {
        NavigationLink {
            SSHSessionView(profile: profile, session: session)
        } label: {
            HStack(spacing: 10) {
                Circle().fill(session.statusColor).frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(profile.displayName).font(.body.weight(.medium)).lineLimit(1)
                        if mgr.browserProfileID == profile.id {
                            Image(systemName: "globe").font(.caption2).foregroundColor(.blue)
                        }
                        if profile.autoReconnect {
                            Image(systemName: "arrow.triangle.2.circlepath").font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    Text(profile.command).font(.caption.monospaced()).foregroundColor(.secondary).lineLimit(2)
                    if session.state != .idle {
                        Text(session.statusText).font(.caption2).foregroundColor(session.statusColor).lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { session.state.isActive },
                    set: { on in if on { mgr.connect(profile) } else { mgr.disconnect(profile.id) } }
                ))
                .labelsHidden()
            }
        }
    }
}

// MARK: - 编辑连接

struct SSHProfileEditView: View {
    @State var profile: SSHProfile
    var onSave: (SSHProfile) -> Void
    @ObservedObject var mgr = SSHManager.shared
    @Environment(\.dismiss) private var dismiss

    private var parsed: Result<SSHPlan, Error> {
        Result { try SSHPlan.make(command: profile.command, config: mgr.configText) }
    }

    var body: some View {
        Form {
            Section("名称") {
                TextField("可不填，默认用 用户@主机", text: $profile.name)
            }
            Section {
                TextEditor(text: $profile.command)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 110)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Menu {
                    ForEach(SSHExamples.all) { ex in
                        Button(ex.title) { profile.command = ex.command }
                    }
                } label: {
                    Label("用例子填入", systemImage: "text.badge.plus")
                }
            } header: {
                Text("ssh 命令")
            } footer: {
                Text("和电脑上的 ssh 写法一样，开头的 ssh 可写可不写。-i 写密钥名称（在「密钥」里导入或生成，比如 -i ~/.ssh/id_ed25519 会找名为 id_ed25519 的密钥）；没写 -i 会依次试所有密钥，最后再问密码。")
            }

            Section("解析结果") {
                switch parsed {
                case .success(let p):
                    SSHPlanSummary(plan: p)
                case .failure(let e):
                    Text(e.localizedDescription).foregroundColor(.red).font(.footnote)
                }
            }

            Section {
                Toggle("断开后自动重连", isOn: $profile.autoReconnect)
            } footer: {
                Text("网络切换、服务器重启或 App 回到前台时自动重新连接。注意 iOS 在 App 退到后台一会儿后会暂停网络，连接会断开。")
            }
        }
        .navigationTitle(profile.name.isEmpty ? "SSH 连接" : profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    profile.command = profile.command.trimmed
                    onSave(profile)
                    dismiss()
                }
                .disabled(profile.command.trimmed.isEmpty || profile.command.trimmed == "ssh")
            }
        }
    }
}

struct SSHPlanSummary: View {
    let plan: SSHPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("目标", plan.target.description)
            if !plan.jumps.isEmpty {
                row("跳板", plan.jumps.map(\.description).joined(separator: " → "))
            }
            switch plan.mode {
            case .tunnelOnly: row("模式", "只建隧道（-N）")
            case .shell: row("模式", "打开终端")
            case .command(let c): row("命令", c)
            }
            if !plan.target.identityFiles.isEmpty {
                row("密钥", plan.target.identityFiles.map { name in
                    SSHKeyRing.lookup(name) == nil ? "\(name)（App 里没有）" : name
                }.joined(separator: "，"))
            }
            ForEach(plan.forwards, id: \.self) { f in
                row(f.kind == .local ? "-L" : f.kind == .remote ? "-R" : f.kind == .dynamic ? "-D" : "-R", forwardText(f))
            }
            ForEach(plan.warnings, id: \.self) { w in
                Text("⚠︎ " + w).font(.caption).foregroundColor(.orange)
            }
        }
        .font(.footnote)
    }

    private func forwardText(_ f: SSHForward) -> String {
        let bind = f.bindHost.map { "\($0):" } ?? ""
        switch f.kind {
        case .local: return "手机 \(bind.isEmpty ? "127.0.0.1:" : bind)\(f.bindPort) → 服务器那边的 \(f.targetHost):\(f.targetPort)"
        case .dynamic: return "手机上的 SOCKS5 代理 \(bind.isEmpty ? "127.0.0.1:" : bind)\(f.bindPort)"
        case .remote: return "服务器 \(bind.isEmpty ? "localhost:" : bind)\(f.bindPort) → 手机这边的 \(f.targetHost):\(f.targetPort)"
        case .remoteDynamic: return "服务器上的 SOCKS5 代理 \(bind.isEmpty ? "localhost:" : bind)\(f.bindPort)（从手机出网）"
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k).foregroundColor(.secondary).frame(width: 40, alignment: .leading)
            Text(v).font(.footnote.monospaced()).textSelection(.enabled)
        }
    }
}

// MARK: - 连接详情

struct SSHSessionView: View {
    let profile: SSHProfile
    @ObservedObject var session: SSHSession
    @ObservedObject var mgr = SSHManager.shared
    @State private var openTerminal: SSHTerminal?
    @State private var editing = false

    private var current: SSHProfile { mgr.profiles.first { $0.id == profile.id } ?? profile }

    var body: some View {
        List {
            Section {
                HStack {
                    Circle().fill(session.statusColor).frame(width: 10, height: 10)
                    Text(session.statusText).foregroundColor(session.state == .connected ? .primary : session.statusColor)
                    Spacer()
                    if session.state == .connecting { ProgressView() }
                }
                if session.state.isActive {
                    Button(role: .destructive) { mgr.disconnect(profile.id) } label: {
                        Label("断开", systemImage: "stop.circle")
                    }
                } else {
                    Button { mgr.connect(current) } label: { Label("连接", systemImage: "play.circle") }
                }
                if session.state == .connected {
                    Button {
                        openTerminal = mgr.openTerminal(session)
                    } label: { Label("打开新终端", systemImage: "terminal") }
                }
                Text(current.command).font(.caption.monospaced()).foregroundColor(.secondary).textSelection(.enabled)
            }

            if !session.terminals.isEmpty {
                Section("终端") {
                    ForEach(session.terminals) { t in
                        Button { openTerminal = t } label: {
                            HStack {
                                Image(systemName: "terminal")
                                Text(t.title).lineLimit(1)
                                Spacer()
                                Text(t.running ? "运行中" : "已结束").font(.caption).foregroundColor(t.running ? .green : .secondary)
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { mgr.closeTerminal(t, in: session) } label: { Label("关闭", systemImage: "xmark") }
                        }
                    }
                }
            }

            if !session.forwards.isEmpty {
                Section("端口转发") {
                    ForEach(session.forwards) { f in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.listenDescription).font(.footnote.monospaced())
                            if let e = f.error { Text(e).font(.caption).foregroundColor(.red) }
                        }
                        .contextMenu {
                            if let p = f.boundPort, f.spec.kind == .local {
                                Button {
                                    _ = SSHManager.shared.web?.newTab(url: "http://127.0.0.1:\(p)/")
                                } label: { Label("在浏览器打开 127.0.0.1:\(p)", systemImage: "safari") }
                            }
                            if let p = f.boundPort {
                                Button { UIPasteboard.general.string = "127.0.0.1:\(p)" } label: { Label("复制地址", systemImage: "doc.on.doc") }
                            }
                        }
                    }
                }
            }

            if session.state == .connected {
                Section("流量") {
                    LabeledContent("上传", value: formatBytes(session.bytesUp))
                    LabeledContent("下载", value: formatBytes(session.bytesDown))
                    LabeledContent("活动连接", value: "\(session.activeChannels)（累计 \(session.totalChannels)）")
                    if let t = session.connectedAt {
                        LabeledContent("连上时间") { Text(t, style: .relative) }
                    }
                }
            }

            Section {
                if session.logs.isEmpty {
                    Text("还没有日志").foregroundColor(.secondary)
                }
                ForEach(Array(session.logs.indices.reversed()), id: \.self) { i in
                    Text(session.logs[i]).font(.caption2.monospaced()).textSelection(.enabled)
                }
            } header: {
                HStack {
                    Text("日志")
                    Spacer()
                    Button("复制") { UIPasteboard.general.string = session.logs.joined(separator: "\n") }.font(.caption)
                    Button("清空") { session.logs.removeAll() }.font(.caption)
                }
            }
        }
        .navigationTitle(current.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("编辑") { editing = true }
            }
        }
        .sheet(isPresented: $editing) {
            NavigationView {
                SSHProfileEditView(profile: current) { new in
                    if let i = mgr.profiles.firstIndex(where: { $0.id == new.id }) { mgr.profiles[i] = new }
                }
            }
        }
        .background(
            NavigationLink(
                destination: Group {
                    if let t = openTerminal { SSHTerminalScreen(terminal: t, session: session) }
                },
                isActive: Binding(get: { openTerminal != nil }, set: { if !$0 { openTerminal = nil } })
            ) { EmptyView() }
            .opacity(0)
        )
        .onChange(of: session.terminals.count) { _ in
            // shell / 命令模式连上后自动打开终端
            if openTerminal == nil, session.terminals.count == 1, let t = session.terminals.first, t.running,
               session.plan?.mode != .tunnelOnly {
                openTerminal = t
            }
        }
    }
}

// MARK: - 密钥

struct SSHKeysView: View {
    @ObservedObject var mgr = SSHManager.shared
    @State private var keys: [SSHStoredKey] = []
    @State private var importing = false
    @State private var pasting = false
    @State private var generating = false
    @State private var fileItem: IdentifiedText?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                if keys.isEmpty { Text("还没有密钥").foregroundColor(.secondary) }
                ForEach(keys) { k in
                    NavigationLink { SSHKeyDetailView(key: k) { reload() } } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(k.name).font(.body.weight(.medium))
                            Text("\(k.type)  \(k.fingerprint)").font(.caption2.monospaced()).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                }
                .onDelete { idx in
                    for i in idx { SSHKeyRing.delete(keys[i].name) }
                    reload()
                }
            } footer: {
                Text("私钥保存在钥匙串里（只在本机，不会同步）。在 ssh 命令里用 -i 名称 指定，或者不写，连接时会依次尝试所有密钥。")
            }
            Section {
                Button { generating = true } label: { Label("生成新密钥（ED25519）", systemImage: "wand.and.stars") }
                Button { pasting = true } label: { Label("粘贴私钥", systemImage: "doc.on.clipboard") }
                Button { importing = true } label: { Label("从文件导入", systemImage: "folder") }
            }
        }
        .navigationTitle("密钥")
        .onAppear(perform: reload)
        .sheet(isPresented: $generating) { NavigationView { SSHGenerateKeyView { reload() } } }
        .sheet(isPresented: $pasting) { NavigationView { SSHImportKeyView(text: UIPasteboard.general.string ?? "") { reload() } } }
        .sheet(item: $fileItem) { t in
            NavigationView { SSHImportKeyView(text: t.text) { reload() } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .item]) { r in
            guard case .success(let url) = r else { return }
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            if let d = try? Data(contentsOf: url), let s = String(data: d, encoding: .utf8) {
                fileItem = IdentifiedText(text: s)
            } else {
                error = "读不出这个文件"
            }
        }
        .alert("错误", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") {}
        } message: { Text(error ?? "") }
    }

    private func reload() {
        keys = SSHKeyRing.all()
        mgr.keysVersion += 1
    }
}

struct IdentifiedText: Identifiable {
    let id = UUID()
    let text: String
}

struct SSHKeyDetailView: View {
    let key: SSHStoredKey
    var onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var showPrivate = false
    @State private var copied = false

    var body: some View {
        Form {
            Section("信息") {
                LabeledContent("名称", value: key.name)
                LabeledContent("类型", value: key.type)
                LabeledContent("指纹") { Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled) }
                LabeledContent("密码保护", value: key.passphrase == nil ? "无" : "有（已保存）")
            }
            Section {
                Text(key.publicKeyLine).font(.caption.monospaced()).textSelection(.enabled)
                Button(copied ? "已复制" : "复制公钥") {
                    UIPasteboard.general.string = key.publicKeyLine
                    copied = true
                }
                ShareLink(item: key.publicKeyLine) { Label("分享公钥", systemImage: "square.and.arrow.up") }
                Button("复制「添加到服务器」命令") {
                    UIPasteboard.general.string = "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '\(key.publicKeyLine)' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
                }
            } header: {
                Text("公钥")
            } footer: {
                Text("把公钥加到服务器的 ~/.ssh/authorized_keys 里就能用这把密钥登录。")
            }
            Section {
                if showPrivate {
                    Text(key.privateKey).font(.caption2.monospaced()).textSelection(.enabled)
                    Button("复制私钥") { UIPasteboard.general.string = key.privateKey }
                } else {
                    Button("显示私钥") { showPrivate = true }
                }
            } header: {
                Text("私钥")
            }
            Section {
                Button("删除这个密钥", role: .destructive) { confirmDelete = true }
            }
        }
        .navigationTitle(key.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除密钥 \(key.name)？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                SSHKeyRing.delete(key.name)
                onChange()
                dismiss()
            }
        }
    }
}

struct SSHGenerateKeyView: View {
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = "id_ed25519"
    @State private var comment = "k-zhuanyong"

    private var exists: Bool { SSHKeyRing.get(name.trimmed) != nil }

    var body: some View {
        Form {
            Section {
                TextField("名称", text: $name).textInputAutocapitalization(.never).disableAutocorrection(true)
                TextField("备注（公钥末尾的注释）", text: $comment).textInputAutocapitalization(.never).disableAutocorrection(true)
            } footer: {
                Text(exists ? "已经有同名的密钥，生成会覆盖它。" : "生成后把公钥加到服务器的 ~/.ssh/authorized_keys。")
                    .foregroundColor(exists ? .orange : .secondary)
            }
        }
        .navigationTitle("生成密钥")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("生成") {
                    let g = SSHKeyParser.generateEd25519(comment: comment.trimmed)
                    if let k = try? SSHKeyRing.make(name: name.trimmed, text: g.privateKey, passphrase: nil) {
                        SSHKeyRing.save(k)
                    }
                    onDone()
                    dismiss()
                }
                .disabled(name.trimmed.isEmpty)
            }
        }
    }
}

struct SSHImportKeyView: View {
    @State var text: String
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var passphrase = ""
    @State private var error: String?

    private var encrypted: Bool { SSHKeyParser.isEncrypted(text) }

    var body: some View {
        Form {
            Section {
                TextField("名称，例如 id_rsa", text: $name).textInputAutocapitalization(.never).disableAutocorrection(true)
            } footer: {
                Text("ssh 命令里写 -i ~/.ssh/名称 或 -i 名称 就会用它。")
            }
            Section {
                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .frame(minHeight: 180)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            } header: {
                Text("私钥内容")
            } footer: {
                Text("支持 OpenSSH 格式（-----BEGIN OPENSSH PRIVATE KEY-----）和 PEM 格式（RSA / EC）：ED25519、ECDSA、RSA，可以带密码。PuTTY 的 .ppk 需要先用 PuTTYgen 导出为 OpenSSH 格式。")
            }
            if encrypted {
                Section {
                    SecureField("私钥密码", text: $passphrase)
                } footer: {
                    Text("这把私钥有密码保护，密码会和私钥一起保存在钥匙串里。")
                }
            }
            if let e = error {
                Section { Text(e).foregroundColor(.red).font(.footnote) }
            }
        }
        .navigationTitle("导入私钥")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if name.isEmpty {
                if text.contains("OPENSSH") {
                    name = (try? SSHKeyParser.parse(text, passphrase: nil)).map { k in
                        k.displayType.hasPrefix("RSA") ? "id_rsa" : k.displayType.hasPrefix("ECDSA") ? "id_ecdsa" : "id_ed25519"
                    } ?? "id_key"
                } else {
                    name = text.contains("RSA") ? "id_rsa" : "id_key"
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("导入") {
                    do {
                        let k = try SSHKeyRing.make(name: name.trimmed, text: text.trimmed + "\n",
                                                    passphrase: encrypted ? passphrase : nil)
                        SSHKeyRing.save(k)
                        onDone()
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .disabled(name.trimmed.isEmpty || text.trimmed.isEmpty)
            }
        }
    }
}

// MARK: - 配置文件

struct SSHConfigEditView: View {
    @ObservedObject var mgr = SSHManager.shared
    @State private var text = ""

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 320)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            } header: {
                Text("~/.ssh/config")
            } footer: {
                Text("和电脑上的 ~/.ssh/config 写法一样。写好 Host 之后，ssh 命令里就可以直接写别名，例如 ssh -N myserver。支持 HostName、User、Port、IdentityFile、LocalForward、RemoteForward、DynamicForward、ProxyJump、ServerAliveInterval、StrictHostKeyChecking 等。")
            }
            let aliases = SSHConfigFile(text).hostAliases
            if !aliases.isEmpty {
                Section("可以用的别名") {
                    Text(aliases.joined(separator: "  ")).font(.footnote.monospaced())
                }
            }
            Section {
                Button("填入示例") {
                    text += (text.isEmpty ? "" : "\n") + """
                    Host myserver
                        HostName 1.2.3.4
                        User root
                        Port 22
                        IdentityFile ~/.ssh/id_ed25519
                        ServerAliveInterval 30

                    Host inner
                        HostName 10.0.0.5
                        User admin
                        ProxyJump myserver
                    """
                }
            }
        }
        .navigationTitle("SSH 配置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { text = mgr.configText }
        .onDisappear { mgr.configText = text }
    }
}

// MARK: - 已知主机

struct SSHKnownHostsView: View {
    @ObservedObject var mgr = SSHManager.shared
    @State private var editingText = false
    @State private var text = ""

    var body: some View {
        let entries = mgr.knownHosts.all
        List {
            Section {
                if entries.isEmpty { Text("还没有。第一次连接一台主机时会让你确认它的指纹。").foregroundColor(.secondary) }
                ForEach(entries) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(e.host).font(.body.monospaced())
                        Text("\(e.type)  \(e.fingerprint)").font(.caption2.monospaced()).foregroundColor(.secondary)
                    }
                }
                .onDelete { idx in for i in idx { mgr.knownHosts.remove(entries[i]) } }
            } footer: {
                Text("服务器重装系统后主机密钥会变，连接时会提示「主机密钥变了」并拒绝连接（防止中间人攻击）。确认没问题后在这里左滑删掉旧的记录再连接。")
            }
            Section {
                Button("用文本编辑") { text = mgr.knownHosts.text; editingText = true }
            }
        }
        .id(mgr.knownHostsVersion)
        .navigationTitle("已知主机")
        .sheet(isPresented: $editingText) {
            NavigationView {
                TextEditor(text: $text)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .padding(.horizontal, 6)
                    .navigationTitle("known_hosts")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { editingText = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") { mgr.knownHosts.replaceAll(text: text); editingText = false }
                        }
                    }
            }
        }
    }
}

struct SSHPasswordsView: View {
    @State private var accounts: [String] = []

    var body: some View {
        List {
            Section {
                if accounts.isEmpty { Text("没有记住的密码。输入密码时选「登录并记住」会保存在钥匙串里。").foregroundColor(.secondary) }
                ForEach(accounts, id: \.self) { a in Text(a).font(.body.monospaced()) }
                    .onDelete { idx in
                        for i in idx { SSHPasswords.delete(accounts[i]) }
                        accounts = SSHPasswords.all()
                    }
            } footer: {
                Text("左滑删除。")
            }
        }
        .navigationTitle("记住的密码")
        .onAppear { accounts = SSHPasswords.all() }
    }
}

// MARK: - 帮助

struct SSHExample: Identifiable {
    var id: String { command }
    let title: String
    let command: String
    init(_ title: String, _ command: String) { self.title = title; self.command = command }
}

enum SSHExamples {
    static let all: [SSHExample] = [
        SSHExample("SOCKS5 代理（-D）", "ssh -N -D 1080 root@1.2.3.4"),
        SSHExample("本地端口转发（-L）", "ssh -N -L 8080:127.0.0.1:80 root@1.2.3.4"),
        SSHExample("访问内网机器（-L）", "ssh -N -L 3389:10.0.0.5:3389 -L 5432:db.internal:5432 user@1.2.3.4 -p 2222"),
        SSHExample("远程端口转发（-R）", "ssh -N -R 8080:127.0.0.1:8080 root@1.2.3.4"),
        SSHExample("反向 SOCKS（-R 端口）", "ssh -N -R 1080 root@1.2.3.4"),
        SSHExample("跳板机（-J）", "ssh -J jump@1.2.3.4:22 -L 8080:127.0.0.1:80 admin@10.0.0.5"),
        SSHExample("打开终端", "ssh root@1.2.3.4"),
        SSHExample("执行一条命令", "ssh root@1.2.3.4 'uptime; df -h'"),
        SSHExample("指定密钥和选项", "ssh -i ~/.ssh/id_ed25519 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -N -D 1080 root@1.2.3.4"),
    ]
}

struct SSHHelpView: View {
    var body: some View {
        List {
            Section("支持的参数") {
                help("-L [地址:]端口:主机:端口", "本地转发：手机上的端口 → 经服务器 → 目标")
                help("-R [地址:]端口:主机:端口", "远程转发：服务器上的端口 → 经手机 → 目标")
                help("-R [地址:]端口", "服务器上开一个 SOCKS5 代理，从手机这边出网")
                help("-D [地址:]端口", "手机上开 SOCKS5 代理（也支持 SOCKS4/4a、HTTP CONNECT）")
                help("-J 用户@跳板:端口[,下一个]", "经跳板机连接（ProxyJump），可以多级")
                help("-p 端口  -l 用户  -i 密钥", "端口、用户名、私钥")
                help("-N", "只建隧道不开终端")
                help("-t / -T", "强制/不要终端")
                help("-g", "转发端口对局域网开放（等于监听 0.0.0.0）")
                help("-C -q -v -f -4 -6", "可以写，没有影响")
                help("-o 选项=值", "Port、User、IdentityFile、ProxyJump、LocalForward、RemoteForward、DynamicForward、StrictHostKeyChecking、UserKnownHostsFile、ConnectTimeout、ServerAliveInterval、IdentitiesOnly、PasswordAuthentication、PubkeyAuthentication、ExitOnForwardFailure、RequestTTY、RemoteCommand 等")
                help("ssh://用户@主机:端口", "也可以这样写目标")
                help("主机名", "可以用「SSH 配置」里的 Host 别名")
            }
            Section("登录方式") {
                Text("依次尝试：-i 指定的密钥 → App 里的其他密钥（写了 IdentitiesOnly=yes 时不试）→ 密码（会弹框问，可以选择记住）。支持 ED25519、ECDSA（P-256/384/521）、RSA（rsa-sha2-512，兼容新版 OpenSSH）。")
                    .font(.footnote)
            }
            Section("例子") {
                ForEach(SSHExamples.all) { ex in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ex.title).font(.footnote.weight(.medium))
                        Text(ex.command).font(.caption.monospaced()).foregroundColor(.secondary).textSelection(.enabled)
                    }
                }
            }
            Section("不支持") {
                Text("X11 转发（-X/-Y）、ssh-agent 转发（-A）、连接复用（-M/-S）、Unix socket 转发、键盘交互式二次验证（keyboard-interactive / OTP）。").font(.footnote)
            }
        }
        .navigationTitle("命令写法")
    }

    private func help(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.footnote.monospaced().weight(.semibold))
            Text(v).font(.caption).foregroundColor(.secondary)
        }
    }
}

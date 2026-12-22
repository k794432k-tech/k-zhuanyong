import Foundation
import SwiftUI
import UIKit
import Network
import WebKit
import Security
import SSHCore

// MARK: - 保存的连接

struct SSHProfile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// 完整的 ssh 命令，例如 ssh -N -D 1080 -L 8080:10.0.0.5:80 root@1.2.3.4
    var command: String
    /// 断开后自动重连（App 回到前台时也会重连）
    var autoReconnect: Bool = false

    @MainActor var displayName: String {
        if !name.trimmed.isEmpty { return name }
        return (try? SSHPlan.make(command: command, config: SSHManager.shared.configText).target.description) ?? "SSH"
    }
}

// MARK: - 钥匙串

enum SSHKeychain {
    static func set(_ data: Data, service: String, account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(service: String, account: String) -> Data? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(service: String, account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }

    static func accounts(service: String) -> [String] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}

// MARK: - 私钥（存在钥匙串里）

struct SSHStoredKey: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var privateKey: String
    var passphrase: String?
    var publicKeyLine: String
    var fingerprint: String
    var type: String
}

enum SSHKeyRing {
    static let service = "kz.ssh.key"

    static func all() -> [SSHStoredKey] {
        SSHKeychain.accounts(service: service).compactMap(get)
    }

    static func get(_ name: String) -> SSHStoredKey? {
        guard let d = SSHKeychain.get(service: service, account: name) else { return nil }
        return try? JSONDecoder().decode(SSHStoredKey.self, from: d)
    }

    static func save(_ k: SSHStoredKey) {
        if let d = try? JSONEncoder().encode(k) { SSHKeychain.set(d, service: service, account: k.name) }
    }

    static func delete(_ name: String) { SSHKeychain.delete(service: service, account: name) }

    /// 导入：检查能不能解析（带密码的会用 passphrase 解密验证）
    static func make(name: String, text: String, passphrase: String?) throws -> SSHStoredKey {
        let k = try SSHKeyParser.parse(text, passphrase: passphrase)
        return SSHStoredKey(name: name, privateKey: text, passphrase: passphrase?.isEmpty == true ? nil : passphrase,
                            publicKeyLine: k.publicKeyLine, fingerprint: k.fingerprint, type: k.displayType)
    }

    /// -i / IdentityFile 写的是路径（~/.ssh/id_rsa），按文件名找 App 里同名的密钥
    static func lookup(_ path: String) -> SSHPrivateKey? {
        let base = (path as NSString).lastPathComponent
        let names = SSHKeychain.accounts(service: service)
        let hit = names.first { $0 == path } ?? names.first { $0 == base }
            ?? names.first { $0.lowercased() == base.lowercased() }
            ?? names.first { ($0 as NSString).deletingPathExtension.lowercased() == (base as NSString).deletingPathExtension.lowercased() }
        guard let n = hit, let k = get(n) else { return nil }
        return try? SSHKeyParser.parse(k.privateKey, passphrase: k.passphrase)
    }
}

enum SSHPasswords {
    static let service = "kz.ssh.password"
    static func get(_ account: String) -> String? {
        SSHKeychain.get(service: service, account: account).flatMap { String(data: $0, encoding: .utf8) }
    }
    static func set(_ pw: String, for account: String) { SSHKeychain.set(Data(pw.utf8), service: service, account: account) }
    static func delete(_ account: String) { SSHKeychain.delete(service: service, account: account) }
    static func all() -> [String] { SSHKeychain.accounts(service: service) }
}

// MARK: - known_hosts（存在文件里，格式和 OpenSSH 一样）

final class SSHFileKnownHosts: SSHKnownHostsStore, @unchecked Sendable {
    struct Entry: Identifiable, Hashable {
        var id: String { host + " " + key }
        let host: String
        let key: String
        var type: String { String(key.split(separator: " ").first ?? "") }
        var fingerprint: String { SSHFingerprint.sha256(publicKeyLine: key) }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    let url: URL
    var onChange: (() -> Void)?

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ssh", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("known_hosts")
        load()
    }

    private func load() {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        entries = text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, !line.hasPrefix("#") else { return nil }
            return Entry(host: String(parts[0]), key: String(parts[1]))
        }
    }

    private func save() {
        let text = entries.map { "\($0.host) \($0.key)" }.joined(separator: "\n") + "\n"
        try? text.write(to: url, atomically: true, encoding: .utf8)
        DispatchQueue.main.async { self.onChange?() }
    }

    var all: [Entry] { lock.lock(); defer { lock.unlock() }; return entries }

    var text: String {
        get { all.map { "\($0.host) \($0.key)" }.joined(separator: "\n") }
    }

    func replaceAll(text: String) {
        lock.lock()
        entries = text.split(separator: "\n").compactMap { line in
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard parts.count == 2, !line.hasPrefix("#") else { return nil }
            return Entry(host: String(parts[0]), key: String(parts[1]))
        }
        save()
        lock.unlock()
    }

    func keys(for hostID: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.host.split(separator: ",").contains { String($0) == hostID } }.map(\.key)
    }

    func add(_ keyLine: String, for hostID: String) {
        lock.lock()
        let body = keyLine.split(separator: " ").prefix(2).joined(separator: " ")
        if !entries.contains(where: { $0.host == hostID && $0.key == body }) {
            entries.append(Entry(host: hostID, key: body))
            save()
        }
        lock.unlock()
    }

    func remove(_ e: Entry) {
        lock.lock()
        entries.removeAll { $0 == e }
        save()
        lock.unlock()
    }

    func remove(host: String) {
        lock.lock()
        entries.removeAll { $0.host == host }
        save()
        lock.unlock()
    }
}

// MARK: - 弹窗（主机密钥确认、输入密码），从任何界面都能弹出

@MainActor
enum SSHPrompter {
    static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }

    static func present(_ alert: UIAlertController, attempt: Int = 0) {
        guard let top = topController() else { return }
        if top is UIAlertController || top.isBeingPresented || top.isBeingDismissed {
            // 前一个弹窗还没关，稍后再弹
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { present(alert, attempt: attempt + 1) }
            return
        }
        top.present(alert, animated: true)
    }

    static func confirmHostKey(_ p: SSHHostKeyPrompt, profile: String) async -> Bool {
        await withCheckedContinuation { cont in
            let msg = """
            第一次连接 \(p.hostID)，无法确认它的身份。

            \(p.keyType) 密钥指纹：
            \(p.fingerprint)

            确认无误后点「信任并连接」，以后会记住（和 ssh 的 known_hosts 一样）。
            """
            let a = UIAlertController(title: "\(profile)：信任这台主机？", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in cont.resume(returning: false) })
            a.addAction(UIAlertAction(title: "信任并连接", style: .default) { _ in cont.resume(returning: true) })
            present(a)
        }
    }

    /// 返回 (密码, 是否记住)；取消返回 nil
    static func askPassword(_ prompt: String, attempt: Int) async -> (String, Bool)? {
        await withCheckedContinuation { cont in
            let a = UIAlertController(title: attempt == 0 ? "输入密码" : "密码不对，请重试",
                                      message: prompt, preferredStyle: .alert)
            a.addTextField { tf in
                tf.isSecureTextEntry = true
                tf.placeholder = "密码"
                tf.textContentType = .password
            }
            a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in cont.resume(returning: nil) })
            a.addAction(UIAlertAction(title: "登录并记住", style: .default) { _ in
                cont.resume(returning: (a.textFields?.first?.text ?? "", true))
            })
            let ok = UIAlertAction(title: "登录", style: .default) { _ in
                cont.resume(returning: (a.textFields?.first?.text ?? "", false))
            }
            a.addAction(ok)
            a.preferredAction = ok
            present(a)
        }
    }
}

// MARK: - 一个连接的状态

@MainActor
final class SSHSession: ObservableObject, Identifiable {
    enum State: Equatable {
        case idle, connecting, connected, failed(String), closed(String?)
        var isActive: Bool { self == .connecting || self == .connected }
    }

    let id: UUID
    @Published var state: State = .idle
    @Published var logs: [String] = []
    @Published var forwards: [SSHForwardStatus] = []
    @Published var bytesUp: Int64 = 0
    @Published var bytesDown: Int64 = 0
    @Published var activeChannels = 0
    @Published var totalChannels = 0
    @Published var connectedAt: Date?
    @Published var terminals: [SSHTerminal] = []
    @Published var commandExit: Int?
    var connection: SSHConnection?
    var plan: SSHPlan?
    /// 用户想保持连接（自动重连用）
    var wantConnected = false
    var connectTask: Task<Void, Never>?
    private var statsTimer: Timer?

    init(id: UUID) { self.id = id }

    func log(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logs.append("\(f.string(from: Date())) \(s)")
        if logs.count > 800 { logs.removeFirst(logs.count - 800) }
    }

    func startStats() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let c = self.connection else { return }
                self.bytesUp = c.bytesUp
                self.bytesDown = c.bytesDown
                self.activeChannels = c.activeChannels
                self.totalChannels = c.totalChannels
            }
        }
    }

    func stopStats() { statsTimer?.invalidate(); statsTimer = nil }

    var statusText: String {
        switch state {
        case .idle: return "未连接"
        case .connecting: return "正在连接…"
        case .connected: return "已连接"
        case .failed(let e): return "失败：\(e)"
        case .closed(let e): return e.map { "已断开：\($0)" } ?? "已断开"
        }
    }

    var statusColor: Color {
        switch state {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        default: return .gray
        }
    }
}

// MARK: - 管理所有 SSH 连接

@MainActor
final class SSHManager: ObservableObject {
    static let shared = SSHManager()

    @Published var profiles: [SSHProfile] = [] { didSet { saveProfiles() } }
    /// ~/.ssh/config 格式的配置
    @Published var configText: String = UserDefaults.standard.string(forKey: "ssh.config") ?? "" {
        didSet { UserDefaults.standard.set(configText, forKey: "ssh.config") }
    }
    /// 浏览器走哪个连接（nil = 直连）
    @Published var browserProfileID: UUID? {
        didSet {
            UserDefaults.standard.set(browserProfileID?.uuidString, forKey: "ssh.browserProfile")
            applyBrowserProxy()
        }
    }
    /// 隧道没连上时禁止浏览器联网（防止漏掉走直连）
    @Published var browserStrict: Bool = UserDefaults.standard.bool(forKey: "ssh.browserStrict") {
        didSet { UserDefaults.standard.set(browserStrict, forKey: "ssh.browserStrict"); applyBrowserProxy() }
    }
    @Published private(set) var sessions: [UUID: SSHSession] = [:]
    @Published private(set) var browserSocksPort: Int?
    @Published var keysVersion = 0
    @Published var knownHostsVersion = 0

    let knownHosts = SSHFileKnownHosts()
    weak var web: WebController?

    private init() {
        if let d = UserDefaults.standard.data(forKey: "ssh.profiles"),
           let p = try? JSONDecoder().decode([SSHProfile].self, from: d) {
            profiles = p
        }
        if let s = UserDefaults.standard.string(forKey: "ssh.browserProfile") { browserProfileID = UUID(uuidString: s) }
        knownHosts.onChange = { [weak self] in self?.knownHostsVersion += 1 }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reconnectDropped() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keepAliveInBackground() }
        }
    }

    private func saveProfiles() {
        if let d = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(d, forKey: "ssh.profiles") }
    }

    func session(_ id: UUID) -> SSHSession {
        if let s = sessions[id] { return s }
        let s = SSHSession(id: id)
        sessions[id] = s
        return s
    }

    func profile(named n: String) -> SSHProfile? {
        let q = n.trimmed.lowercased()
        return profiles.first { $0.name.lowercased() == q || $0.id.uuidString.lowercased() == q }
            ?? profiles.first { $0.displayName.lowercased() == q }
            ?? profiles.first { $0.displayName.lowercased().contains(q) || $0.command.lowercased().contains(q) }
    }

    var connectedCount: Int { sessions.values.filter { $0.state == .connected }.count }

    var browserProxied: Bool { browserSocksPort != nil }

    // MARK: 连接

    func hooks(for session: SSHSession, profileName: String) -> SSHConnectHooks {
        let known = knownHosts
        return SSHConnectHooks(
            loadKey: { name in SSHKeyRing.lookup(name) },
            defaultKeys: {
                SSHKeyRing.all().compactMap { try? SSHKeyParser.parse($0.privateKey, passphrase: $0.passphrase) }
            },
            password: { prompt, attempt in
                // prompt 形如 "user@host:port 的密码"
                let account = prompt.components(separatedBy: " ").first ?? prompt
                if attempt == 0, let saved = SSHPasswords.get(account) { return saved }
                guard let answer = await SSHPrompter.askPassword(prompt, attempt: attempt) else { return nil }
                let (pw, remember) = answer
                if remember { SSHPasswords.set(pw, for: account) }
                else if attempt > 0 { SSHPasswords.delete(account) }
                return pw
            },
            confirmHostKey: { p in await SSHPrompter.confirmHostKey(p, profile: profileName) },
            knownHosts: known,
            log: { [weak session] line, _ in
                Task { @MainActor in session?.log(line) }
            }
        )
    }

    @discardableResult
    func connect(_ profile: SSHProfile) -> SSHSession {
        let s = session(profile.id)
        guard !s.state.isActive else { return s }
        s.wantConnected = true
        s.state = .connecting
        s.commandExit = nil
        s.forwards = []
        let plan: SSHPlan
        do {
            plan = try SSHPlan.make(command: profile.command, config: configText)
        } catch {
            s.state = .failed(error.localizedDescription)
            s.log("命令有误：\(error.localizedDescription)")
            s.wantConnected = false
            return s
        }
        s.plan = plan
        s.log("连接 \(plan.summary)")
        let conn = SSHConnection(plan: plan, hooks: hooks(for: s, profileName: profile.displayName))
        s.connection = conn
        conn.onClose = { [weak self, weak s, weak conn] err in
            Task { @MainActor in
                guard let self, let s, let conn, s.connection === conn else { return }
                self.handleClosed(s, profile: profile, error: err)
            }
        }
        s.connectTask = Task { [weak self] in
            do {
                try await conn.connect()
                let st = try await conn.startForwards()
                await MainActor.run {
                    guard let self else { return }
                    s.forwards = st
                    s.state = .connected
                    s.connectedAt = Date()
                    s.startStats()
                    for f in st {
                        if let e = f.error { s.log("✗ \(f.spec.description)：\(e)") }
                        else { s.log("✓ \(f.listenDescription)") }
                    }
                    if self.browserProfileID == profile.id { self.applyBrowserProxy() }
                    switch plan.mode {
                    case .shell: self.openTerminal(s, closesConnection: true)
                    case .command(let cmd): self.runCommand(s, cmd)
                    case .tunnelOnly: break
                    }
                }
            } catch {
                await MainActor.run {
                    let msg = SSHConnection.describe(error)
                    s.log("连接失败：\(msg)")
                    s.state = .failed(msg)
                    s.connection = nil
                    if let ce = error as? SSHCoreError {
                        switch ce {
                        case .hostKeyChanged, .hostKeyRejected, .authenticationFailed: s.wantConnected = false
                        default: break
                        }
                    }
                    if !(profile.autoReconnect && s.wantConnected) { s.wantConnected = false }
                    self?.applyBrowserProxy()
                    if profile.autoReconnect && s.wantConnected {
                        self?.scheduleReconnect(profile, after: 5)
                    }
                }
            }
        }
        return s
    }

    func disconnect(_ id: UUID) {
        guard let s = sessions[id] else { return }
        s.wantConnected = false
        s.connectTask?.cancel()
        let c = s.connection
        s.connection = nil
        s.stopStats()
        s.state = .closed(nil)
        s.log("已断开")
        for t in s.terminals { t.finish(note: "连接已断开") }
        Task { await c?.close() }
        applyBrowserProxy()
    }

    func disconnectAll() { for id in sessions.keys { disconnect(id) } }

    private func handleClosed(_ s: SSHSession, profile: SSHProfile, error: Error?) {
        guard s.state == .connected || s.state == .connecting else { return }
        s.stopStats()
        s.connection = nil
        let msg = error.map { SSHConnection.describe($0) }
        s.state = .closed(msg)
        s.log("连接断开" + (msg.map { "：\($0)" } ?? ""))
        for t in s.terminals { t.finish(note: "连接已断开") }
        applyBrowserProxy()
        if profile.autoReconnect && s.wantConnected && UIApplication.shared.applicationState == .active {
            scheduleReconnect(profile, after: 3)
        }
    }

    private func scheduleReconnect(_ profile: SSHProfile, after seconds: Double) {
        let s = session(profile.id)
        s.log("\(Int(seconds)) 秒后重连…")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, s.wantConnected, !s.state.isActive,
                  let p = self.profiles.first(where: { $0.id == profile.id }) else { return }
            self.connect(p)
        }
    }

    private func reconnectDropped() {
        for p in profiles where p.autoReconnect {
            if let s = sessions[p.id], s.wantConnected, !s.state.isActive { connect(p) }
        }
    }

    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    /// 切到后台时尽量多保持一会儿（iOS 会在几十秒后挂起 App）
    private func keepAliveInBackground() {
        guard connectedCount > 0, bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "ssh") { [weak self] in
            guard let self else { return }
            UIApplication.shared.endBackgroundTask(self.bgTask)
            self.bgTask = .invalid
        }
    }

    // MARK: 终端 / 命令

    @discardableResult
    func openTerminal(_ s: SSHSession, closesConnection: Bool = false) -> SSHTerminal? {
        guard let c = s.connection, s.state == .connected else { return nil }
        let t = SSHTerminal(title: s.plan?.target.description ?? "终端")
        s.terminals.append(t)
        t.start(on: c) { [weak self, weak s] in
            guard let s else { return }
            if closesConnection, s.terminals.first === t { self?.disconnect(s.id) }
        }
        return t
    }

    func closeTerminal(_ t: SSHTerminal, in s: SSHSession) {
        t.stop()
        s.terminals.removeAll { $0 === t }
    }

    private func runCommand(_ s: SSHSession, _ cmd: String) {
        guard let c = s.connection else { return }
        let t = SSHTerminal(title: cmd)
        s.terminals.append(t)
        t.runCommand(cmd, on: c) { [weak self, weak s] code in
            guard let s else { return }
            s.commandExit = code
            s.log("命令结束，退出码 \(code)")
            // 和 ssh 一样：命令结束就断开（只有命令、没有转发时）
            if s.forwards.isEmpty { self?.disconnect(s.id) }
        }
    }

    /// 给 AI 用：在连接上执行命令
    func exec(_ s: SSHSession, _ cmd: String) async -> String {
        guard let c = s.connection, s.state == .connected else { return "错误：还没有连接" }
        do {
            let (out, code) = try await c.exec(cmd, maxBytes: 200_000)
            return "退出码 \(code)\n" + out
        } catch {
            return "错误：\(SSHConnection.describe(error))"
        }
    }

    // MARK: 浏览器代理

    private var privateStores: [WKWebsiteDataStore] {
        var out = [WKWebsiteDataStore.default()]
        if let p = web?.privateStoreIfCreated { out.append(p) }
        return out
    }

    private var proxyTask: Task<Void, Never>?

    func applyBrowserProxy() {
        proxyTask?.cancel()
        guard let id = browserProfileID, let s = sessions[id], s.state == .connected, let c = s.connection else {
            let wasOn = browserSocksPort != nil
            browserSocksPort = nil
            if browserProfileID != nil && browserStrict {
                setProxy(port: 9)   // 指向不存在的端口：隧道没连上时网页打不开，不会走直连
            } else {
                setProxy(port: nil)
            }
            if wasOn { web?.showToast("SSH 隧道已断开，浏览器" + (browserStrict && browserProfileID != nil ? "暂停联网" : "恢复直连")) }
            return
        }
        if let p = browserSocksPort, sessions[id]?.connection === c { setProxy(port: p); return }
        proxyTask = Task { [weak self] in
            do {
                let port = try await c.startInternalSocks()
                guard let self, !Task.isCancelled else { return }
                self.browserSocksPort = port
                self.setProxy(port: port)
                s.log("浏览器已经走这个隧道（内部 SOCKS5 127.0.0.1:\(port)）")
                self.web?.showToast("浏览器已走 SSH 隧道")
                self.web?.webView.reload()
            } catch {
                s.log("浏览器代理启动失败：\(SSHConnection.describe(error))")
            }
        }
    }

    private func setProxy(port: Int?) {
        let configs: [ProxyConfiguration]
        if let port, let p = NWEndpoint.Port(rawValue: UInt16(port)) {
            var pc = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: p))
            pc.excludedDomains = ["localhost", "127.0.0.1", "::1"]
            pc.allowFailover = false
            configs = [pc]
        } else {
            configs = []
        }
        for store in privateStores { store.proxyConfigurations = configs }
        if port != nil {
            let cfg = URLSessionConfiguration.default
            cfg.proxyConfigurations = configs
            SSHProxySession.set(URLSession(configuration: cfg))
        } else {
            SSHProxySession.set(nil)
        }
    }

    /// 网页抓取/脚本请求用的 URLSession（浏览器走隧道时也走隧道）
    nonisolated static var urlSession: URLSession { SSHProxySession.get() ?? .shared }
}

/// 可以从任意线程读取的代理 URLSession
enum SSHProxySession {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: URLSession?
    static func set(_ s: URLSession?) { lock.lock(); value = s; lock.unlock() }
    static func get() -> URLSession? { lock.lock(); defer { lock.unlock() }; return value }
}

extension SSHForwardStatus {
    var shortText: String { listenDescription }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .binary)
}

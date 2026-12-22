import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Citadel

// MARK: - 错误

public enum SSHCoreError: LocalizedError, Sendable {
    case authenticationFailed(String)
    case hostKeyRejected(String)
    case hostKeyChanged(host: String, expected: String, got: String)
    case notConnected
    case forwardFailed(String)
    case remoteForwardClosed

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed(let s): return "认证失败：\(s)"
        case .hostKeyRejected(let h): return "没有信任 \(h) 的主机密钥，已取消连接"
        case .hostKeyChanged(let h, let e, let g):
            return "⚠️ \(h) 的主机密钥变了！可能有人在中间监听。\n之前：\(e)\n现在：\(g)\n确认服务器确实换过密钥的话，到「已知主机」里删掉旧记录再连。"
        case .notConnected: return "还没有连接"
        case .forwardFailed(let s): return "端口转发失败：\(s)"
        case .remoteForwardClosed: return "服务器关闭了远程转发"
        }
    }
}

// MARK: - 已知主机（known_hosts）

public protocol SSHKnownHostsStore: AnyObject, Sendable {
    /// 返回这个主机记录过的公钥行（「ssh-ed25519 AAAA...」）
    func keys(for hostID: String) -> [String]
    func add(_ keyLine: String, for hostID: String)
}

public final class SSHMemoryKnownHosts: SSHKnownHostsStore, @unchecked Sendable {
    private var map: [String: [String]] = [:]
    private let lock = NSLock()
    public init() {}
    public func keys(for hostID: String) -> [String] { lock.kzSync { map[hostID] ?? [] } }
    public func add(_ keyLine: String, for hostID: String) { lock.kzSync { map[hostID, default: []].append(keyLine) } }
}

public struct SSHHostKeyPrompt: Sendable {
    public let hostID: String
    public let keyType: String
    public let fingerprint: String
}

public enum SSHHostID {
    /// known_hosts 里的写法：22 端口写主机名，其他写 [主机]:端口
    public static func make(host: String, port: Int) -> String {
        port == 22 ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }
}

final class SSHHostKeyChecker: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let hostID: String
    let policy: StrictHostKeyChecking
    let disabled: Bool
    let hooks: SSHConnectHooks

    init(hostID: String, policy: StrictHostKeyChecking, disabled: Bool, hooks: SSHConnectHooks) {
        self.hostID = hostID
        self.policy = policy
        self.disabled = disabled
        self.hooks = hooks
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        let type = String(line.split(separator: " ").first ?? "")
        let fp = SSHFingerprint.sha256(publicKeyLine: line)
        let known = disabled ? [] : hooks.knownHosts.keys(for: hostID)
        let normalized = known.map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
        let current = line.split(separator: " ").prefix(2).joined(separator: " ")

        if normalized.contains(current) {
            hooks.log("主机密钥已确认：\(type) \(fp)", 1)
            validationCompletePromise.succeed(())
            return
        }
        if let old = normalized.first(where: { $0.hasPrefix(type + " ") }), policy != .no {
            validationCompletePromise.fail(SSHCoreError.hostKeyChanged(host: hostID,
                                                                      expected: SSHFingerprint.sha256(publicKeyLine: old),
                                                                      got: fp))
            return
        }
        switch policy {
        case .no:
            hooks.log("StrictHostKeyChecking=no：直接接受 \(hostID) 的主机密钥 \(fp)", 0)
            if !disabled { hooks.knownHosts.add(line, for: hostID) }
            validationCompletePromise.succeed(())
        case .acceptNew:
            hooks.log("首次连接 \(hostID)，已记录主机密钥 \(type) \(fp)", 0)
            if !disabled { hooks.knownHosts.add(line, for: hostID) }
            validationCompletePromise.succeed(())
        case .yes:
            validationCompletePromise.fail(SSHCoreError.hostKeyRejected(hostID + "（StrictHostKeyChecking=yes 且没有记录过）"))
        case .ask:
            let prompt = SSHHostKeyPrompt(hostID: hostID, keyType: type, fingerprint: fp)
            let hooks = self.hooks
            let disabled = self.disabled
            let hostID = self.hostID
            Task {
                if await hooks.confirmHostKey(prompt) {
                    if !disabled { hooks.knownHosts.add(line, for: hostID) }
                    hooks.log("已信任 \(hostID) 的主机密钥 \(type) \(fp)", 0)
                    validationCompletePromise.succeed(())
                } else {
                    validationCompletePromise.fail(SSHCoreError.hostKeyRejected(hostID))
                }
            }
        }
    }
}

// MARK: - App 提供的回调

public struct SSHConnectHooks: Sendable {
    /// -i 指定的私钥名 → 私钥（找不到返回 nil）
    public var loadKey: @Sendable (_ name: String) -> SSHPrivateKey?
    /// 没用 -i 时依次尝试的私钥
    public var defaultKeys: @Sendable () -> [SSHPrivateKey]
    /// 需要密码时调用；attempt 从 0 开始，返回 nil 表示不输入了
    public var password: @Sendable (_ prompt: String, _ attempt: Int) async -> String?
    /// 第一次连接某台主机时，问用户是否信任它的主机密钥
    public var confirmHostKey: @Sendable (SSHHostKeyPrompt) async -> Bool
    public var knownHosts: SSHKnownHostsStore
    /// 日志；第二个参数是详细程度（0 总是显示，1 需要 -v）
    public var log: @Sendable (_ line: String, _ level: Int) -> Void

    public init(loadKey: @escaping @Sendable (String) -> SSHPrivateKey?,
                defaultKeys: @escaping @Sendable () -> [SSHPrivateKey],
                password: @escaping @Sendable (String, Int) async -> String?,
                confirmHostKey: @escaping @Sendable (SSHHostKeyPrompt) async -> Bool,
                knownHosts: SSHKnownHostsStore,
                log: @escaping @Sendable (String, Int) -> Void) {
        self.loadKey = loadKey
        self.defaultKeys = defaultKeys
        self.password = password
        self.confirmHostKey = confirmHostKey
        self.knownHosts = knownHosts
        self.log = log
    }
}

// MARK: - 转发状态

public struct SSHForwardStatus: Sendable, Identifiable {
    public var id: String { spec.description }
    public let spec: SSHForward
    /// 实际监听的端口（-L 0 / -D 0 时由系统分配）
    public var boundPort: Int?
    public var error: String?

    public var listenDescription: String {
        let host = spec.bindHost ?? (spec.kind == .remote || spec.kind == .remoteDynamic ? "服务器 localhost" : "127.0.0.1")
        let p = boundPort.map(String.init) ?? "\(spec.bindPort)"
        switch spec.kind {
        case .local: return "\(host):\(p) → \(spec.targetHost):\(spec.targetPort)（经服务器）"
        case .dynamic: return "SOCKS5 代理 \(host):\(p)"
        case .remote: return "\(host):\(p) → 本机可达的 \(spec.targetHost):\(spec.targetPort)"
        case .remoteDynamic: return "服务器上的 SOCKS5 代理 \(host):\(p)（从手机出网）"
        }
    }
}

// MARK: - 一次 SSH 连接

public final class SSHConnection: @unchecked Sendable {
    public let plan: SSHPlan
    let hooks: SSHConnectHooks
    let group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton

    private let lock = NSLock()
    private var clients: [SSHClient] = []
    private var tasks: [Task<Void, Never>] = []
    private var serverChannels: [Channel] = []
    private var closed = false
    private var _activeChannels = 0
    private var _totalChannels = 0
    private var _bytesUp: Int64 = 0
    private var _bytesDown: Int64 = 0

    /// 连接断开（主动关闭时也会调用，error 为 nil）
    public var onClose: (@Sendable (Error?) -> Void)?

    public init(plan: SSHPlan, hooks: SSHConnectHooks) {
        self.plan = plan
        self.hooks = hooks
    }

    public var isConnected: Bool { lock.kzSync { !closed && (clients.last?.isConnected ?? false) } }
    public var activeChannels: Int { lock.kzSync { _activeChannels } }
    public var totalChannels: Int { lock.kzSync { _totalChannels } }
    public var bytesUp: Int64 { lock.kzSync { _bytesUp } }
    public var bytesDown: Int64 { lock.kzSync { _bytesDown } }

    var client: SSHClient {
        get throws {
            guard let c = lock.kzSync({ clients.last }) else { throw SSHCoreError.notConnected }
            return c
        }
    }

    private func log(_ s: String, _ level: Int = 0) { hooks.log(s, level) }

    // MARK: 连接（含跳板机）

    public func connect() async throws {
        for w in plan.warnings { log("提示：\(w)") }
        var previous: SSHClient?
        for (i, hop) in (plan.jumps + [plan.target]).enumerated() {
            let isJump = i < plan.jumps.count
            log((isJump ? "连接跳板机 " : "连接 ") + "\(hop.host):\(hop.port)（用户 \(hop.user)）" +
                (previous != nil ? "，经上一跳转发" : "") + "…")
            let c = try await connectHop(hop, via: previous)
            lock.kzSync { clients.append(c) }
            previous = c
        }
        let last = try client
        last.onDisconnect { [weak self] in
            guard let self = self else { return }
            let wasClosed = self.lock.kzSync { () -> Bool in
                let w = self.closed
                self.closed = true
                return w
            }
            if !wasClosed {
                self.log("连接已断开")
                self.cancelAll()
                self.onClose?(SSHCoreError.notConnected)
            }
        }
        log("已连接 \(plan.summary)")
    }

    private func connectHop(_ hop: SSHHop, via: SSHClient?) async throws -> SSHClient {
        let checker = SSHHostKeyChecker(hostID: SSHHostID.make(host: hop.host, port: hop.port),
                                        policy: plan.strictHostKeyChecking,
                                        disabled: plan.knownHostsDisabled,
                                        hooks: hooks)
        var attempts: [(label: String, make: @Sendable () -> SSHAuthenticationMethod)] = []
        if plan.pubkeyAuthentication {
            var keys: [SSHPrivateKey] = []
            var seen = Set<String>()
            for name in hop.identityFiles {
                if let k = hooks.loadKey(name) {
                    if seen.insert(k.fingerprint).inserted { keys.append(k) }
                } else {
                    log("找不到私钥「\(name)」（请在「密钥」里添加同名密钥）")
                }
            }
            if !plan.identitiesOnly || hop.identityFiles.isEmpty {
                for k in hooks.defaultKeys() where seen.insert(k.fingerprint).inserted { keys.append(k) }
            }
            for k in keys { attempts.append(contentsOf: k.authAttempts(username: hop.user)) }
        }

        var refusedPubkey = false
        var tried: [String] = []
        var i = 0
        while i < attempts.count {
            let a = attempts[i]
            i += 1
            log("尝试 \(a.label)", 1)
            do {
                let c = try await connectOnce(hop, via: via, checker: checker, auth: a.make)
                log("认证成功（\(a.label)）")
                return c
            } catch {
                guard isAuthFailure(error) else { throw error }
                tried.append(a.label)
                if case SSHClientError.unsupportedPrivateKeyAuthentication = error {
                    refusedPubkey = true
                    log("服务器不允许密钥登录")
                    break
                }
                log("服务器拒绝了 \(a.label)", 1)
                // 新版密钥签名被拒就别再试旧版签名了（同一把钥匙）
                if a.label.hasSuffix(" rsa-sha2-512"), i < attempts.count, attempts[i].label.hasSuffix(" ssh-rsa") {
                    log("改用旧的 ssh-rsa 签名再试一次", 1)
                }
            }
        }
        _ = refusedPubkey

        if plan.passwordAuthentication {
            for attempt in 0..<3 {
                guard let pw = await hooks.password("\(hop.user)@\(hop.host) 的密码", attempt) else { break }
                do {
                    let user = hop.user
                    let c = try await connectOnce(hop, via: via, checker: checker,
                                                  auth: { .passwordBased(username: user, password: pw) })
                    log("认证成功（密码）")
                    return c
                } catch {
                    guard isAuthFailure(error) else { throw error }
                    if case SSHClientError.unsupportedPasswordAuthentication = error {
                        log("服务器不允许密码登录")
                        tried.append("密码（服务器不允许）")
                        break
                    }
                    log("密码不对")
                    tried.append("密码")
                }
            }
        }
        let triedText = tried.isEmpty ? "没有可用的密钥或密码" : "试过：" + tried.joined(separator: "、")
        throw SSHCoreError.authenticationFailed("\(hop.user)@\(hop.host)，\(triedText)")
    }

    private func connectOnce(_ hop: SSHHop, via: SSHClient?, checker: SSHHostKeyChecker,
                             auth: @escaping @Sendable () -> SSHAuthenticationMethod) async throws -> SSHClient {
        var s = SSHClientSettings(host: hop.host, port: hop.port, authenticationMethod: auth,
                                  hostKeyValidator: .custom(checker))
        s.algorithms = .all
        s.connectTimeout = .seconds(Int64(max(3, plan.connectTimeout)))
        if let via = via {
            return try await via.jump(to: s)
        }
        return try await SSHClient.connect(to: s)
    }

    private func isAuthFailure(_ e: Error) -> Bool {
        if let c = e as? SSHClientError {
            switch c {
            case .allAuthenticationOptionsFailed, .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication, .unsupportedHostBasedAuthentication: return true
            case .channelCreationFailed: return false
            @unknown default: return false
            }
        }
        if e is AuthenticationFailed { return true }
        if let n = e as? NIOSSHError, "\(n)".contains("allAuthenticationOptionsFailed") || "\(n)".contains("userAuth") { return true }
        return false
    }

    // MARK: 关闭

    public func close() async {
        let (cs, chs) = lock.kzSync { () -> ([SSHClient], [Channel]) in
            closed = true
            return (clients, serverChannels)
        }
        cancelAll()
        for ch in chs { try? await ch.close() }
        for c in cs.reversed() { try? await c.close() }
        log("已断开")
        onClose?(nil)
    }

    private func cancelAll() {
        let ts = lock.kzSync { () -> [Task<Void, Never>] in
            let t = tasks
            tasks = []
            return t
        }
        ts.forEach { $0.cancel() }
    }

    private func addTask(_ t: Task<Void, Never>) {
        lock.kzSync { tasks.append(t) }
    }

    // MARK: 端口转发

    /// 按计划启动所有 -L / -D / -R
    public func startForwards() async throws -> [SSHForwardStatus] {
        var out: [SSHForwardStatus] = []
        for f in plan.forwards {
            var st = SSHForwardStatus(spec: f)
            do {
                switch f.kind {
                case .local, .dynamic:
                    st.boundPort = try await startLocalListener(f)
                case .remote, .remoteDynamic:
                    st.boundPort = try await startRemoteForward(f)
                }
                log("转发已开启：\(st.listenDescription)")
            } catch {
                st.error = describe(error)
                log("转发失败 \(f)：\(st.error!)")
                if plan.exitOnForwardFailure { throw SSHCoreError.forwardFailed("\(f)：\(st.error!)") }
            }
            out.append(st)
        }
        return out
    }

    /// 额外开一个只给 App 内部用的 SOCKS5 代理（浏览器走隧道用），返回端口
    public func startInternalSocks(port: Int = 0) async throws -> Int {
        try await startLocalListener(SSHForward(kind: .dynamic, bindHost: "127.0.0.1", bindPort: port))
    }

    private func bindAddress(_ f: SSHForward) -> String {
        if let h = f.bindHost {
            if h == "localhost" { return "127.0.0.1" }
            return h
        }
        return plan.gatewayPorts ? "0.0.0.0" : "127.0.0.1"
    }

    private func startLocalListener(_ f: SSHForward) async throws -> Int {
        let host = bindAddress(f)
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: host, port: f.bindPort) { channel in
                channel.eventLoop.makeCompletedFuture(withResultOf: {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                })
            }
        let port = server.channel.localAddress?.port ?? f.bindPort
        lock.kzSync { serverChannels.append(server.channel) }
        let t = Task { [weak self] in
            do {
                try await server.executeThenClose { inbound in
                    try await withThrowingDiscardingTaskGroup { group in
                        for try await conn in inbound {
                            group.addTask {
                                guard let self = self else { return }
                                if f.isDynamic {
                                    await self.handleProxyClient(conn, connector: .ssh)
                                } else {
                                    await self.handleLocalForward(conn, f)
                                }
                            }
                        }
                    }
                }
            } catch {
                if !Task.isCancelled { self?.log("监听 \(host):\(port) 结束：\(self?.describe(error) ?? "")", 1) }
            }
        }
        addTask(t)
        return port
    }

    private func handleLocalForward(_ conn: NIOAsyncChannel<ByteBuffer, ByteBuffer>, _ f: SSHForward) async {
        let origin = conn.channel.remoteAddress
        do {
            try await conn.executeThenClose { inbound, outbound in
                log("新连接 \(origin?.description ?? "?") → \(f.targetHost):\(f.targetPort)", 2)
                let remote = try await self.openSSHChannel(host: f.targetHost, port: f.targetPort, origin: origin)
                try await self.relay(inbound.makeAsyncIterator(), outbound, remote, pending: nil)
            }
        } catch {
            log("转发到 \(f.targetHost):\(f.targetPort) 失败：\(describe(error))", 1)
        }
    }

    /// 通过 SSH 服务器连到某个地址（direct-tcpip）
    public func openSSHChannel(host: String, port: Int, origin: SocketAddress? = nil) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        let c = try client
        let originAddr: SocketAddress
        if let o = origin {
            originAddr = o
        } else {
            originAddr = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        }
        let box = AsyncChannelBox()
        _ = try await c.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(targetHost: host, targetPort: port, originatorAddress: originAddr)
        ) { channel in
            channel.eventLoop.makeCompletedFuture(withResultOf: {
                box.value = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            })
        }
        guard let v = box.value else { throw SSHCoreError.forwardFailed("无法打开到 \(host):\(port) 的通道") }
        return v
    }

    private func openLocalChannel(host: String, port: Int) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        try await ClientBootstrap(group: group)
            .connectTimeout(.seconds(15))
            .connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture(withResultOf: {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                })
            }
    }

    enum Connector { case ssh, local }

    private func connect(_ connector: Connector, host: String, port: Int, origin: SocketAddress?) async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        switch connector {
        case .ssh: return try await openSSHChannel(host: host, port: port, origin: origin)
        case .local: return try await openLocalChannel(host: host, port: port)
        }
    }

    /// 双向转发，直到任意一边关闭
    private func relay(_ iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator,
                       _ out: NIOAsyncChannelOutboundWriter<ByteBuffer>,
                       _ other: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
                       pending: ByteBuffer?) async throws {
        lock.kzSync { _activeChannels += 1; _totalChannels += 1 }
        defer { lock.kzSync { _activeChannels -= 1 } }
        try await other.executeThenClose { otherIn, otherOut in
            if let p = pending, p.readableBytes > 0 {
                try await otherOut.write(p)
                self.lock.kzSync { self._bytesUp += Int64(p.readableBytes) }
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    var i = iterator
                    while let chunk = try await i.next() {
                        self.lock.kzSync { self._bytesUp += Int64(chunk.readableBytes) }
                        try await otherOut.write(chunk)
                    }
                }
                group.addTask {
                    for try await chunk in otherIn {
                        self.lock.kzSync { self._bytesDown += Int64(chunk.readableBytes) }
                        try await out.write(chunk)
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }
    }

    // MARK: SOCKS4 / SOCKS4a / SOCKS5 / HTTP CONNECT 代理

    private func handleProxyClient(_ conn: NIOAsyncChannel<ByteBuffer, ByteBuffer>, connector: Connector) async {
        let origin = conn.channel.remoteAddress
        do {
            try await conn.executeThenClose { inbound, outbound in
                var reader = ProxyReader(it: inbound.makeAsyncIterator())
                let first = try await reader.peekByte()
                var targetHost = ""
                var targetPort = 0
                var reply: (Bool) -> ByteBuffer

                switch first {
                case 5:
                    // SOCKS5
                    _ = try await reader.bytes(1)
                    let nMethods = Int(try await reader.bytes(1)[0])
                    _ = try await reader.bytes(nMethods)
                    try await outbound.write(ByteBuffer(bytes: [5, 0]))
                    let head = try await reader.bytes(4)
                    guard head[0] == 5 else { throw SSHCoreError.forwardFailed("SOCKS5 请求格式不对") }
                    switch head[3] {
                    case 1:
                        let a = try await reader.bytes(4)
                        targetHost = a.map(String.init).joined(separator: ".")
                    case 3:
                        let n = Int(try await reader.bytes(1)[0])
                        targetHost = String(decoding: try await reader.bytes(n), as: UTF8.self)
                    case 4:
                        let a = try await reader.bytes(16)
                        targetHost = stride(from: 0, to: 16, by: 2).map { String(format: "%x", (UInt16(a[$0]) << 8) | UInt16(a[$0 + 1])) }.joined(separator: ":")
                    default:
                        throw SSHCoreError.forwardFailed("SOCKS5 地址类型不支持")
                    }
                    let p = try await reader.bytes(2)
                    targetPort = Int(p[0]) << 8 | Int(p[1])
                    guard head[1] == 1 else {
                        try await outbound.write(ByteBuffer(bytes: [5, 7, 0, 1, 0, 0, 0, 0, 0, 0]))
                        throw SSHCoreError.forwardFailed("只支持 SOCKS5 CONNECT")
                    }
                    reply = { ok in ByteBuffer(bytes: [5, ok ? 0 : 5, 0, 1, 0, 0, 0, 0, 0, 0]) }
                case 4:
                    // SOCKS4 / 4a
                    let head = try await reader.bytes(8)
                    guard head[1] == 1 else { throw SSHCoreError.forwardFailed("只支持 SOCKS4 CONNECT") }
                    targetPort = Int(head[2]) << 8 | Int(head[3])
                    _ = try await reader.until(0)   // 用户名
                    if head[4] == 0 && head[5] == 0 && head[6] == 0 && head[7] != 0 {
                        targetHost = String(decoding: try await reader.until(0), as: UTF8.self)
                    } else {
                        targetHost = "\(head[4]).\(head[5]).\(head[6]).\(head[7])"
                    }
                    reply = { ok in ByteBuffer(bytes: [0, ok ? 0x5a : 0x5b, 0, 0, 0, 0, 0, 0]) }
                case UInt8(ascii: "C"):
                    // HTTP CONNECT host:port
                    let header = try await reader.until(string: "\r\n\r\n")
                    let firstLine = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
                    let parts = firstLine.split(separator: " ")
                    guard parts.count >= 2, parts[0] == "CONNECT" else { throw SSHCoreError.forwardFailed("HTTP 代理只支持 CONNECT") }
                    let (h, p) = try SSHCommandParser.splitHostPort(String(parts[1]))
                    targetHost = h
                    targetPort = p ?? 443
                    reply = { ok in ByteBuffer(string: ok ? "HTTP/1.1 200 Connection Established\r\n\r\n" : "HTTP/1.1 502 Bad Gateway\r\n\r\n") }
                default:
                    throw SSHCoreError.forwardFailed("不是 SOCKS 或 HTTP CONNECT 请求")
                }

                self.log("代理连接 \(origin?.description ?? "?") → \(targetHost):\(targetPort)", 2)
                let remote: NIOAsyncChannel<ByteBuffer, ByteBuffer>
                do {
                    remote = try await self.connect(connector, host: targetHost, port: targetPort, origin: origin)
                } catch {
                    try? await outbound.write(reply(false))
                    throw error
                }
                try await outbound.write(reply(true))
                let pending = reader.takeBuffered()
                try await self.relay(reader.it, outbound, remote, pending: pending)
            }
        } catch {
            log("代理连接失败：\(describe(error))", 1)
        }
    }

    // MARK: 远程转发 -R

    private func startRemoteForward(_ f: SSHForward) async throws -> Int {
        let c = try client
        let bindHost: String
        switch f.bindHost {
        case nil: bindHost = "localhost"
        case "0.0.0.0": bindHost = ""
        case let h?: bindHost = h
        }
        let (stream, continuation) = AsyncStream<NIOAsyncChannel<ByteBuffer, ByteBuffer>>.makeStream()
        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Int, Error>) in
            let t = Task { [weak self] in
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        do {
                            try await c.withRemotePortForward(
                                host: bindHost,
                                port: f.bindPort,
                                onOpen: { info in
                                    if once.claim() { ready.resume(returning: info.boundPort) }
                                },
                                handleChannel: { channel, _ in
                                    channel.eventLoop.makeCompletedFuture(withResultOf: {
                                        try channel.pipeline.syncOperations.addHandler(KZSSHDataCodec())
                                        let a = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                                        continuation.yield(a)
                                    })
                                }
                            )
                            if once.claim() { ready.resume(throwing: SSHCoreError.remoteForwardClosed) }
                        } catch {
                            if once.claim() { ready.resume(throwing: error) }
                        }
                        continuation.finish()
                    }
                    group.addTask {
                        await withDiscardingTaskGroup { inner in
                            for await conn in stream {
                                inner.addTask {
                                    guard let self = self else { return }
                                    if f.isDynamic {
                                        await self.handleProxyClient(conn, connector: .local)
                                    } else {
                                        await self.handleRemoteConn(conn, f)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            self.addTask(t)
        }
    }

    private func handleRemoteConn(_ conn: NIOAsyncChannel<ByteBuffer, ByteBuffer>, _ f: SSHForward) async {
        do {
            try await conn.executeThenClose { inbound, outbound in
                log("远程转发新连接 → 本地 \(f.targetHost):\(f.targetPort)", 2)
                let local = try await self.openLocalChannel(host: f.targetHost, port: f.targetPort)
                try await self.relay(inbound.makeAsyncIterator(), outbound, local, pending: nil)
            }
        } catch {
            log("远程转发连到 \(f.targetHost):\(f.targetPort) 失败：\(describe(error))", 1)
        }
    }

    // MARK: 交互式终端 / 执行命令

    public enum ShellInput: Sendable {
        case data([UInt8])
        case resize(cols: Int, rows: Int)
    }

    /// 打开交互式终端（和 ssh user@host 一样），直到远程退出或 input 结束
    public func runShell(term: String = "xterm-256color", cols: Int, rows: Int,
                         input: AsyncStream<ShellInput>,
                         output: @escaping @Sendable ([UInt8]) -> Void) async throws {
        let c = try client
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: term,
            terminalCharacterWidth: cols, terminalRowHeight: rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:]))
        do {
            try await runPTY(c, request, input: input, output: output)
        } catch let e as ChannelError where e == .alreadyClosed {
            // 远程已经退出并关闭了通道（Citadel 收尾时会再关一次），属于正常结束
        }
    }

    private func runPTY(_ c: SSHClient, _ request: SSHChannelRequestEvent.PseudoTerminalRequest,
                        input: AsyncStream<ShellInput>,
                        output: @escaping @Sendable ([UInt8]) -> Void) async throws {
        try await c.withPTY(request) { inbound, outbound in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await chunk in inbound {
                        switch chunk {
                        case .stdout(var b), .stderr(var b):
                            if let bytes = b.readBytes(length: b.readableBytes) { output(bytes) }
                        }
                    }
                }
                group.addTask {
                    for await i in input {
                        switch i {
                        case .data(let d):
                            try await outbound.write(ByteBuffer(bytes: d))
                        case .resize(let cols, let rows):
                            try await outbound.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
                        }
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        }
    }

    /// 执行命令，输出边收边回调；返回退出码
    @discardableResult
    public func execStream(_ command: String, output: @escaping @Sendable (_ bytes: [UInt8], _ isStderr: Bool) -> Void) async throws -> Int {
        let c = try client
        let stream = try await c.executeCommandStream(command)
        do {
            for try await chunk in stream {
                switch chunk {
                case .stdout(var b):
                    if let bytes = b.readBytes(length: b.readableBytes) { output(bytes, false) }
                case .stderr(var b):
                    if let bytes = b.readBytes(length: b.readableBytes) { output(bytes, true) }
                }
            }
        } catch let e as SSHClient.CommandFailed {
            return e.exitCode
        }
        return 0
    }

    /// 执行命令并返回输出（标准输出 + 标准错误）和退出码
    public func exec(_ command: String, maxBytes: Int = 4 << 20) async throws -> (output: String, exitCode: Int) {
        let box = ExecBox()
        let code = try await execStream(command) { b, _ in box.append(b, max: maxBytes) }
        return (box.text, code)
    }

    func describe(_ e: Error) -> String { Self.describe(e) }

    /// 把错误变成看得懂的中文
    public static func describe(_ e: Error) -> String {
        if let l = e as? LocalizedError, let d = l.errorDescription { return d }
        let s = "\(e)"
        if s.contains("connectTimeout") || s.contains("ConnectTimeout") { return "连接超时" }
        if s.contains("connectionRefused") || s.contains("Connection refused") { return "连接被拒绝" }
        return s
    }
}

// MARK: - 小工具

final class AsyncChannelBox: @unchecked Sendable {
    var value: NIOAsyncChannel<ByteBuffer, ByteBuffer>?
}

final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    /// 第一次调用返回 true
    func claim() -> Bool {
        lock.kzSync {
            if done { return false }
            done = true
            return true
        }
    }
}

final class ExecBox: @unchecked Sendable {
    private var data: [UInt8] = []
    private let lock = NSLock()
    func append(_ b: [UInt8], max: Int) {
        lock.kzSync {
            if data.count < max { data.append(contentsOf: b.prefix(max - data.count)) }
        }
    }
    var text: String { lock.kzSync { String(decoding: data, as: UTF8.self) } }
}

/// 从异步数据流里按字节读取（解析代理握手用）
struct ProxyReader {
    var it: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    var buf = ByteBuffer()

    init(it: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator) { self.it = it }

    mutating func fill(_ n: Int) async throws {
        while buf.readableBytes < n {
            guard var chunk = try await it.next() else { throw SSHCoreError.forwardFailed("连接提前关闭") }
            buf.writeBuffer(&chunk)
            if buf.readableBytes > 64 * 1024 { throw SSHCoreError.forwardFailed("代理请求太长") }
        }
    }

    mutating func peekByte() async throws -> UInt8 {
        try await fill(1)
        return buf.getInteger(at: buf.readerIndex)!
    }

    mutating func bytes(_ n: Int) async throws -> [UInt8] {
        try await fill(n)
        return buf.readBytes(length: n)!
    }

    mutating func until(_ byte: UInt8) async throws -> [UInt8] {
        var out: [UInt8] = []
        while true {
            let b = try await bytes(1)[0]
            if b == byte { return out }
            out.append(b)
            if out.count > 1024 { throw SSHCoreError.forwardFailed("代理请求格式不对") }
        }
    }

    mutating func until(string: String) async throws -> [UInt8] {
        let end = Array(string.utf8)
        var out: [UInt8] = []
        while true {
            out.append(contentsOf: try await bytes(1))
            if out.count >= end.count && Array(out.suffix(end.count)) == end { return out }
            if out.count > 16 * 1024 { throw SSHCoreError.forwardFailed("代理请求太长") }
        }
    }

    mutating func takeBuffered() -> ByteBuffer? {
        guard buf.readableBytes > 0 else { return nil }
        return buf.readSlice(length: buf.readableBytes)
    }
}

/// SSH 通道数据 ↔ 字节（远程转发进来的通道需要）
final class KZSSHDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let d = unwrapInboundIn(data)
        guard case .byteBuffer(let bytes) = d.data else { return }
        // 只转发标准数据（不是 stderr 扩展数据）
        guard case .channel = d.type else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let b = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(b))), promise: promise)
    }
}

extension NSLock {
    /// 加锁执行（不依赖新版 Foundation 的 withLock）
    @inline(__always)
    func kzSync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

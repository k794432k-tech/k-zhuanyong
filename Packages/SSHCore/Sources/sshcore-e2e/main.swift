// 端到端测试：连真正的 OpenSSH 服务器，测试 App 里的 SSH 功能
// 用法：sshcore-e2e genkey <目录>   生成一把 ED25519 测试密钥（测试本 App 的密钥生成）
//      sshcore-e2e run              运行全部测试（参数见环境变量）
import Foundation
import NIOCore
import NIOPosix
import SSHCore

let env = ProcessInfo.processInfo.environment
func e(_ k: String, _ d: String = "") -> String { env[k] ?? d }

let host = e("E2E_HOST", "127.0.0.1")
let sshPort = Int(e("E2E_PORT", "22"))!
let user = e("E2E_USER", "runner")
let keyDir = e("E2E_KEYDIR", "keys")
let pwUser = e("E2E_PW_USER", "kztest")
let pw = e("E2E_PW", "")
let httpPort = Int(e("E2E_HTTP_PORT", "8000"))!
let marker = e("E2E_MARKER", "KZ-MARKER-42")
let bigFile = e("E2E_BIGFILE", "")

// MARK: - 输出

var failures = 0
var passes = 0

func annotate(_ kind: String, _ msg: String) {
    let clean = msg.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
    print("::\(kind)::\(clean)")
}

func pass(_ name: String, _ detail: String = "") {
    passes += 1
    print("PASS \(name) \(detail)")
}

var failLines: [String] = []

func fail(_ name: String, _ why: String) {
    failures += 1
    print("FAIL \(name): \(why)")
    failLines.append("FAIL \(name): \(String(why.prefix(1500)))")
}

func check(_ name: String, _ cond: Bool, _ why: @autoclosure () -> String) {
    if cond { pass(name) } else { fail(name, why()) }
}

// MARK: - 测试用的钩子

final class Log: @unchecked Sendable {
    var lines: [String] = []
    let lock = NSLock()
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

func readKey(_ name: String) -> String? {
    try? String(contentsOfFile: "\(keyDir)/\(name)", encoding: .utf8)
}

final class Counter: @unchecked Sendable {
    var n = 0
    let lock = NSLock()
    func inc() { lock.lock(); n += 1; lock.unlock() }
}

func hooks(keys: [String: (String, String?)] = [:], defaults: [String] = [], password: String? = nil,
           known: SSHKnownHostsStore = SSHMemoryKnownHosts(), confirm: Bool = true, confirmCount: Counter? = nil,
           log: Log) -> SSHConnectHooks {
    SSHConnectHooks(
        loadKey: { name in
            let base = (name as NSString).lastPathComponent
            guard let entry = keys[base], let text = readKey(entry.0) else { return nil }
            return try? SSHKeyParser.parse(text, passphrase: entry.1)
        },
        defaultKeys: {
            defaults.compactMap { f in readKey(f).flatMap { try? SSHKeyParser.parse($0) } }
        },
        password: { _, attempt in attempt < 3 ? password : nil },
        confirmHostKey: { _ in
            confirmCount?.inc()
            return confirm
        },
        knownHosts: known,
        log: { line, _ in log.add(line) }
    )
}

func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { g in
        g.addTask { try await body() }
        g.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw NSError(domain: "timeout", code: 1, userInfo: [NSLocalizedDescriptionKey: "超时 \(Int(seconds)) 秒"])
        }
        defer { g.cancelAll() }
        return try await g.next()!
    }
}

func connect(_ cmd: String, config: String = "", hooks h: SSHConnectHooks) async throws -> (SSHConnection, [SSHForwardStatus]) {
    let plan = try SSHPlan.make(command: cmd, config: config)
    let c = SSHConnection(plan: plan, hooks: h)
    try await withTimeout(40) { try await c.connect() }
    let st = try await c.startForwards()
    return (c, st)
}

// MARK: - 本地 HTTP 客户端（可选经 SOCKS / HTTP CONNECT）

enum ProxyMode { case none, socks5Domain, socks5IP, socks4a, httpConnect }

func httpGet(port: Int, path: String, via: ProxyMode = .none, targetHost: String = "localhost", targetPort: Int = httpPort) async throws -> [UInt8] {
    let ch = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: port) { channel in
            channel.eventLoop.makeCompletedFuture(withResultOf: {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            })
        }
    return try await ch.executeThenClose { inbound, outbound -> [UInt8] in
        try await httpExchange(inbound, outbound, path: path, via: via, targetHost: targetHost, targetPort: targetPort)
    }
}

final class ByteQueue {
    var it: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    var buf = ByteBuffer()
    init(_ it: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator) { self.it = it }
    func need(_ n: Int) async throws {
        while buf.readableBytes < n {
            guard var c = try await it.next() else {
                throw NSError(domain: "eof", code: 1, userInfo: [NSLocalizedDescriptionKey: "代理握手时连接关闭"])
            }
            buf.writeBuffer(&c)
        }
    }
    func read(_ n: Int) async throws -> [UInt8] {
        try await need(n)
        return buf.readBytes(length: n)!
    }
}

func bytes(_ parts: [UInt8]...) -> ByteBuffer {
    var all: [UInt8] = []
    for p in parts { all.append(contentsOf: p) }
    return ByteBuffer(bytes: all)
}

func httpExchange(_ inbound: NIOAsyncChannelInboundStream<ByteBuffer>, _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
                  path: String, via: ProxyMode, targetHost: String, targetPort: Int) async throws -> [UInt8] {
    let q = ByteQueue(inbound.makeAsyncIterator())
    let tp: [UInt8] = [UInt8(targetPort >> 8), UInt8(targetPort & 0xff)]
    let h: [UInt8] = Array(targetHost.utf8)
    switch via {
    case .none:
        break
    case .socks5Domain, .socks5IP:
        try await outbound.write(bytes([5, 1, 0]))
        let r = try await q.read(2)
        guard r == [5, 0] else { throw NSError(domain: "socks", code: 1, userInfo: [NSLocalizedDescriptionKey: "SOCKS5 方法协商失败 \(r)"]) }
        if via == .socks5Domain {
            try await outbound.write(bytes([5, 1, 0, 3, UInt8(h.count)], h, tp))
        } else {
            try await outbound.write(bytes([5, 1, 0, 1, 127, 0, 0, 1], tp))
        }
        let rep = try await q.read(10)
        guard rep[1] == 0 else { throw NSError(domain: "socks", code: 2, userInfo: [NSLocalizedDescriptionKey: "SOCKS5 连接失败，代码 \(rep[1])"]) }
    case .socks4a:
        let user: [UInt8] = Array("u".utf8)
        try await outbound.write(bytes([4, 1], tp, [0, 0, 0, 1], user, [0], h, [0]))
        let rep = try await q.read(8)
        guard rep[1] == 0x5a else { throw NSError(domain: "socks", code: 3, userInfo: [NSLocalizedDescriptionKey: "SOCKS4a 失败 \(rep[1])"]) }
    case .httpConnect:
        try await outbound.write(ByteBuffer(string: "CONNECT \(targetHost):\(targetPort) HTTP/1.1\r\nHost: \(targetHost):\(targetPort)\r\n\r\n"))
        var head: [UInt8] = []
        while true {
            let b = try await q.read(1)
            head.append(b[0])
            let n = head.count
            if n >= 4 && head[n - 4] == 13 && head[n - 3] == 10 && head[n - 2] == 13 && head[n - 1] == 10 { break }
        }
        let line = String(decoding: head, as: UTF8.self)
        guard line.hasPrefix("HTTP/1.1 200") else { throw NSError(domain: "http", code: 1, userInfo: [NSLocalizedDescriptionKey: "CONNECT 失败：\(line)"]) }
    }
    try await outbound.write(ByteBuffer(string: "GET \(path) HTTP/1.0\r\nHost: \(targetHost)\r\n\r\n"))
    var all: [UInt8] = q.buf.readBytes(length: q.buf.readableBytes) ?? []
    while var c = try await q.it.next() {
        all.append(contentsOf: c.readBytes(length: c.readableBytes)!)
    }
    // 去掉 HTTP 头
    var i = 0
    while i + 3 < all.count {
        if all[i] == 13 && all[i + 1] == 10 && all[i + 2] == 13 && all[i + 3] == 10 {
            return Array(all[(i + 4)...])
        }
        i += 1
    }
    return all
}

// MARK: - 测试

func parserTests() {
    do {
        let p = try SSHPlan.make(command: "ssh -N -p 2222 -D 1080 -L 8080:intra:80 -L [::1]:9090:[fe80::1]:443 -R 0.0.0.0:7000:localhost:22 -R 1081 -i ~/.ssh/id_ed25519 -o ConnectTimeout=7 -o 'StrictHostKeyChecking accept-new' -J jump@j1:2200,j2 admin@example.com")
        let t1: Bool = p.target.host == "example.com"
        let t2: Bool = p.target.user == "admin"
        let t3: Bool = p.target.port == 2222
        check("parse.target", t1 && t2 && t3, "\(p.target)")
        check("parse.mode", p.mode == .tunnelOnly, "\(p.mode)")
        check("parse.forwards.count", p.forwards.count == 5, "\(p.forwards.map(\.description))")
        let l2 = p.forwards.first { $0.kind == .local && $0.bindHost == "::1" }
        let v1: Bool = l2?.targetHost == "fe80::1"
        let v2: Bool = l2?.targetPort == 443
        let v3: Bool = l2?.bindPort == 9090
        check("parse.ipv6", v1 && v2 && v3, "\(String(describing: l2))")
        check("parse.remoteDynamic", p.forwards.contains { $0.kind == .remoteDynamic && $0.bindPort == 1081 }, "")
        let remoteAll: Bool = p.forwards.contains { (f: SSHForward) -> Bool in
            let a: Bool = f.kind == .remote
            let b: Bool = f.bindHost == "0.0.0.0"
            let c: Bool = f.bindPort == 7000
            return a && b && c
        }
        check("parse.remoteAll", remoteAll, "")
        var jumpsOK: Bool = p.jumps.count == 2
        if jumpsOK {
            let j1: Bool = p.jumps[0].user == "jump"
            let j2: Bool = p.jumps[0].port == 2200
            let j3: Bool = p.jumps[1].host == "j2"
            jumpsOK = j1 && j2 && j3
        }
        check("parse.jumps", jumpsOK, "\(p.jumps)")
        let o1: Bool = p.connectTimeout == 7
        let o2: Bool = p.strictHostKeyChecking == .acceptNew
        check("parse.options", o1 && o2, "\(p.connectTimeout) \(p.strictHostKeyChecking)")
        check("parse.identity", p.target.identityFiles == ["~/.ssh/id_ed25519"], "\(p.target.identityFiles)")

        let p2 = try SSHPlan.make(command: "ssh root@10.0.0.1 uptime -p")
        check("parse.command", p2.mode == .command("uptime -p"), "\(p2.mode)")
        let p3 = try SSHPlan.make(command: "ssh -NfCgL8080:127.0.0.1:80 -p2201 ssh://bob@h.example:2022")
        let c1: Bool = p3.target.port == 2201
        let c2: Bool = p3.target.user == "bob"
        let c3: Bool = p3.forwards.first?.bindPort == 8080
        check("parse.combined", c1 && c2 && c3 && p3.gatewayPorts, "\(p3.target) \(p3.forwards)")
        let cfg = """
        Host web
          HostName 1.2.3.4
          User deploy
          Port 2200
          IdentityFile ~/.ssh/deploy
          LocalForward 5432 127.0.0.1:5432
          DynamicForward 1080
        Host *
          ServerAliveInterval 30
          User nobody
        """
        let p4 = try SSHPlan.make(command: "ssh -N web", config: cfg)
        let k1: Bool = p4.target.host == "1.2.3.4"
        let k2: Bool = p4.target.user == "deploy"
        let k3: Bool = p4.target.port == 2200
        let k4: Bool = p4.forwards.count == 2
        let k5: Bool = p4.serverAliveInterval == 30
        let k6: Bool = p4.target.identityFiles == ["~/.ssh/deploy"]
        check("parse.config", k1 && k2 && k3 && k4 && k5 && k6, "\(p4.target) \(p4.forwards) \(p4.serverAliveInterval)")
        let p5 = try SSHPlan.make(command: "ssh -l alice -p 23 web -t 'top -b -n1'", config: cfg)
        let w1: Bool = p5.target.user == "alice"
        let w2: Bool = p5.target.port == 23
        let w3: Bool = p5.mode == .command("top -b -n1")
        check("parse.cmdFirstWins", w1 && w2 && w3 && p5.requestTTY, "\(p5.target) \(p5.mode)")
        do {
            _ = try SSHPlan.make(command: "ssh -L 8080 host")
            fail("parse.badForward", "应该报错")
        } catch { pass("parse.badForward") }
        do {
            _ = try SSHPlan.make(command: "ssh -Z host")
            fail("parse.badFlag", "应该报错")
        } catch { pass("parse.badFlag") }
    } catch {
        fail("parse", "\(error)")
    }
}

func keyTests() {
    let names = ["ed25519", "ed25519_enc", "rsa", "rsa_enc", "ecdsa", "ecdsa384", "rsa_pem", "gen_ed25519"]
    for n in names {
        guard let text = readKey(n) else { fail("key.\(n)", "文件不存在"); continue }
        let passphrase: String? = n.hasSuffix("_enc") ? "testpass" : nil
        do {
            if n.hasSuffix("_enc") {
                check("key.\(n).encrypted", SSHKeyParser.isEncrypted(text), "没识别出加密")
                do {
                    _ = try SSHKeyParser.parse(text, passphrase: nil)
                    fail("key.\(n).needpass", "没要求密码")
                } catch SSHKeyError.needPassphrase { pass("key.\(n).needpass") } catch { fail("key.\(n).needpass", "\(error)") }
                do {
                    _ = try SSHKeyParser.parse(text, passphrase: "wrong")
                    fail("key.\(n).wrongpass", "错误密码也通过了")
                } catch SSHKeyError.wrongPassphrase { pass("key.\(n).wrongpass") } catch { fail("key.\(n).wrongpass", "\(error)") }
            }
            let k = try SSHKeyParser.parse(text, passphrase: passphrase)
            let expected = (try? String(contentsOfFile: "\(keyDir)/\(n).fp", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            check("key.\(n).fingerprint", k.fingerprint == expected, "ours=\(k.fingerprint) ssh-keygen=\(expected)")
            let pub = (try? String(contentsOfFile: "\(keyDir)/\(n).pub", encoding: .utf8)) ?? ""
            let pubBody = pub.split(separator: " ").prefix(2).joined(separator: " ")
            let ourBody = k.publicKeyLine.split(separator: " ").prefix(2).joined(separator: " ")
            check("key.\(n).publine", pubBody == ourBody, "ours=\(ourBody.prefix(60)) file=\(pubBody.prefix(60))")
        } catch {
            fail("key.\(n)", "\(error)")
        }
    }
}

func run(_ name: String, timeout: Double = 60, _ body: @escaping @Sendable () async throws -> Void) async {
    do {
        try await withTimeout(timeout, body)
    } catch {
        fail(name, "\(error)")
    }
}

func execTest(_ name: String, _ cmd: String, keys: [String: (String, String?)] = [:], defaults: [String] = [],
                        password: String? = nil, expectInLog: String? = nil) async {
    await run(name) {
        let log = Log()
        let (c, _) = try await connect(cmd, hooks: hooks(keys: keys, defaults: defaults, password: password, log: log))
        defer { Task { await c.close() } }
        let (out, code) = try await c.exec("echo hello-$((40+2))")
        check(name, out.contains("hello-42") && code == 0, "输出=\(out) 退出码=\(code)\n日志：\(log.text)")
        if let exp = expectInLog {
            check(name + ".log", log.text.contains(exp), "日志里没有「\(exp)」：\(log.text)")
        }
    }
}

func sha256Hex(_ b: [UInt8]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sha256sum")
    let inPipe = Pipe(), outPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = outPipe
    try? p.run()
    inPipe.fileHandleForWriting.write(Data(b))
    try? inPipe.fileHandleForWriting.close()
    p.waitUntilExit()
    let s = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return String(s.prefix(64))
}

func runAll() async {
    let args = CommandLine.arguments
    if args.count >= 3 && args[1] == "genkey" {
        let (priv, pub) = SSHKeyParser.generateEd25519(comment: "kz-generated")
        try! priv.write(toFile: args[2] + "/gen_ed25519", atomically: true, encoding: .utf8)
        try! (pub + "\n").write(toFile: args[2] + "/gen_ed25519.pub", atomically: true, encoding: .utf8)
        print("generated")
        return
    }

    parserTests()
    keyTests()

    let target = "\(user)@\(host)"
    let p = sshPort == 22 ? "" : " -p \(sshPort)"
    let base = "ssh -o StrictHostKeyChecking=accept-new\(p)"
    let all: [String: (String, String?)] = [
        "id_ed25519": ("ed25519", nil), "id_ed25519_enc": ("ed25519_enc", "testpass"),
        "id_rsa": ("rsa", nil), "id_rsa_enc": ("rsa_enc", "testpass"), "id_ecdsa": ("ecdsa", nil),
        "id_ecdsa384": ("ecdsa384", nil), "id_rsa_pem": ("rsa_pem", nil), "id_gen": ("gen_ed25519", nil), "unauth": ("unauth", nil),
    ]

    await execTest("auth.ed25519", "\(base) -o IdentitiesOnly=yes -i id_ed25519 \(target)", keys: all)
    await execTest("auth.ed25519_enc", "\(base) -o IdentitiesOnly=yes -i id_ed25519_enc \(target)", keys: all)
    await execTest("auth.rsa_sha512", "\(base) -o IdentitiesOnly=yes -i id_rsa \(target)", keys: all, expectInLog: "认证成功（RSA 3072 密钥（kz-rsa） rsa-sha2-512）")
    await execTest("auth.rsa_enc", "\(base) -o IdentitiesOnly=yes -i id_rsa_enc \(target)", keys: all)
    await execTest("auth.ecdsa", "\(base) -o IdentitiesOnly=yes -i id_ecdsa \(target)", keys: all)
    await execTest("auth.ecdsa384", "\(base) -o IdentitiesOnly=yes -i id_ecdsa384 \(target)", keys: all)
    await execTest("auth.rsa_pem", "\(base) -o IdentitiesOnly=yes -i id_rsa_pem \(target)", keys: all)
    await execTest("auth.generated", "\(base) -o IdentitiesOnly=yes -i id_gen \(target)", keys: all)
    await execTest("auth.fallbackKey", "\(base) -o IdentitiesOnly=yes -i unauth -i id_ed25519 \(target)", keys: all, expectInLog: "认证成功（ED25519")
    await execTest("auth.defaultKeys", "\(base) \(target)", defaults: ["unauth", "ecdsa"])
    if !pw.isEmpty {
        await execTest("auth.password", "\(base) -o PubkeyAuthentication=no \(pwUser)@\(host)", password: pw, expectInLog: "认证成功（密码）")
        await execTest("auth.keyThenPassword", "\(base) -o IdentitiesOnly=yes -i unauth \(pwUser)@\(host)", keys: all, password: pw, expectInLog: "认证成功（密码）")
        await run("auth.wrongPassword") {
            let log = Log()
            do {
                _ = try await connect("\(base) -o PubkeyAuthentication=no \(pwUser)@\(host)", hooks: hooks(password: "nope-\(UUID())", log: log))
                fail("auth.wrongPassword", "错误密码也连上了")
            } catch let e as SSHCoreError {
                if case .authenticationFailed = e { pass("auth.wrongPassword") } else { fail("auth.wrongPassword", "\(e)") }
            }
        }
    }

    // 执行命令的退出码
    await run("exec.exitCode") {
        let log = Log()
        let (c, _) = try await connect("\(base) -i id_ed25519 \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        let (_, code) = try await c.exec("echo x; exit 3")
        check("exec.exitCode", code == 3, "退出码 \(code)")
        let (out, _) = try await c.exec("echo err 1>&2")
        check("exec.stderr", out.contains("err"), "输出 \(out)")
    }

    // -L 本地转发
    await run("forward.L") {
        let log = Log()
        let (c, st) = try await connect("\(base) -N -i id_ed25519 -L 0:127.0.0.1:\(httpPort) \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        guard let port = st.first?.boundPort, st.first?.error == nil else { fail("forward.L", "没有监听：\(st)"); return }
        let body = try await httpGet(port: port, path: "/marker.txt")
        check("forward.L", String(decoding: body, as: UTF8.self).contains(marker), "收到：\(String(decoding: body.prefix(200), as: UTF8.self))")
        // 并发 20 个请求
        let results = try await withThrowingTaskGroup(of: Bool.self) { g -> [Bool] in
            for _ in 0..<20 { g.addTask { String(decoding: try await httpGet(port: port, path: "/marker.txt"), as: UTF8.self).contains(marker) } }
            var r: [Bool] = []
            for try await x in g { r.append(x) }
            return r
        }
        let allTrue: Bool = !results.contains(false)
        check("forward.L.concurrent", allTrue && results.count == 20, "\(results)")
        if !bigFile.isEmpty, let data = FileManager.default.contents(atPath: bigFile) {
            let got = try await httpGet(port: port, path: "/" + (bigFile as NSString).lastPathComponent)
            let sameSize: Bool = got.count == data.count
        let sameHash: Bool = sha256Hex(got) == sha256Hex(Array(data))
        check("forward.L.big", sameSize && sameHash, "收到 \(got.count) 字节，应为 \(data.count)")
        }
        let s1: Bool = c.totalChannels >= 21
        let s2: Bool = c.bytesDown > 0
        check("forward.stats", s1 && s2, "channels=\(c.totalChannels) down=\(c.bytesDown)")
    }

    // -D 动态转发（SOCKS5 / SOCKS4a / HTTP CONNECT）
    await run("forward.D", timeout: 120) {
        let log = Log()
        let (c, st) = try await connect("\(base) -N -i id_ed25519 -D 0 \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        guard let port = st.first?.boundPort else { fail("forward.D", "没有监听：\(st)"); return }
        for mode in [ProxyMode.socks5Domain, .socks5IP, .socks4a, .httpConnect] {
            do {
                let body = try await httpGet(port: port, path: "/marker.txt", via: mode)
                check("forward.D.\(mode)", String(decoding: body, as: UTF8.self).contains(marker), "收到：\(String(decoding: body.prefix(200), as: UTF8.self))")
            } catch {
                fail("forward.D.\(mode)", "\(error)")
            }
        }
        // 连不上的目标应返回失败而不是挂住
        do {
            _ = try await httpGet(port: port, path: "/", via: .socks5Domain, targetHost: "127.0.0.1", targetPort: 1)
            fail("forward.D.refused", "应该失败")
        } catch { pass("forward.D.refused") }
        let internalPort = try await c.startInternalSocks()
        let body = try await httpGet(port: internalPort, path: "/marker.txt", via: .socks5Domain)
        check("forward.D.internal", String(decoding: body, as: UTF8.self).contains(marker), "内部 SOCKS 失败")
    }

    // -R 远程转发（在服务器上用 curl 访问）
    await run("forward.R", timeout: 90) {
        let log = Log()
        let (c, st) = try await connect("\(base) -i id_ed25519 -R 18080:127.0.0.1:\(httpPort) -R 18081 \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        let allOK: Bool = st.allSatisfy { (x: SSHForwardStatus) -> Bool in x.error == nil }
        check("forward.R.open", st.count == 2 && allOK, "\(st.map { "\($0.spec) \($0.error ?? "ok")" })\n\(log.text)")
        let (out1, _) = try await c.exec("curl -s -m 10 http://127.0.0.1:18080/marker.txt")
        check("forward.R", out1.contains(marker), "服务器上 curl 收到：\(out1)\n\(log.text)")
        let (out2, _) = try await c.exec("curl -s -m 10 --socks5-hostname 127.0.0.1:18081 http://localhost:\(httpPort)/marker.txt")
        check("forward.R.dynamic", out2.contains(marker), "服务器上经 SOCKS 收到：\(out2)\n\(log.text)")
    }

    // -J 跳板机
    await run("jump") {
        let log = Log()
        let (c, _) = try await connect("\(base) -i id_ed25519 -J \(target)\(sshPort == 22 ? "" : ":\(sshPort)") \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        let (out, _) = try await c.exec("echo jumped-$((6*7))")
        check("jump", out.contains("jumped-42"), "\(out)\n\(log.text)")
    }

    // 交互式终端
    await run("shell") {
        let log = Log()
        let (c, _) = try await connect("\(base) -i id_ed25519 \(target)", hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        let (stream, cont) = AsyncStream<SSHConnection.ShellInput>.makeStream()
        let collected = Log()
        cont.yield(.resize(cols: 100, rows: 30))
        cont.yield(.data(Array("echo TERM=$TERM; stty size; tty; exit\n".utf8)))
        try await c.runShell(cols: 80, rows: 24, input: stream) { bytes in collected.add(String(decoding: bytes, as: UTF8.self)) }
        cont.finish()
        let out = collected.lines.joined()
        check("shell.term", out.contains("TERM=xterm-256color"), out)
        check("shell.pty", out.contains("/dev/pts"), out)
        check("shell.resize", out.contains("30 100"), out)
    }

    // 主机密钥：首次询问、记住、变化时拒绝
    await run("hostkey") {
        let store = SSHMemoryKnownHosts()
        let count = Counter()
        let cmd = "ssh\(p) -i id_ed25519 \(target)"
        let (c1, _) = try await connect(cmd, hooks: hooks(keys: all, known: store, confirmCount: count, log: Log()))
        await c1.close()
        let (c2, _) = try await connect(cmd, hooks: hooks(keys: all, known: store, confirmCount: count, log: Log()))
        await c2.close()
        check("hostkey.askOnce", count.n == 1, "询问了 \(count.n) 次")
        do {
            _ = try await connect(cmd, hooks: hooks(keys: all, confirm: false, log: Log()))
            fail("hostkey.reject", "拒绝后还连上了")
        } catch let e as SSHCoreError {
            if case .hostKeyRejected = e { pass("hostkey.reject") } else { fail("hostkey.reject", "\(e)") }
        }
        let fake = SSHMemoryKnownHosts()
        let id = SSHHostID.make(host: host, port: sshPort)
        for t in ["ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa"] {
            fake.add("\(t) " + String(SSHKeyParser.generateEd25519(comment: "").publicKeyLine.split(separator: " ")[1]), for: id)
        }
        do {
            _ = try await connect(cmd, hooks: hooks(keys: all, known: fake, log: Log()))
            fail("hostkey.changed", "主机密钥变了还连上了")
        } catch let e as SSHCoreError {
            if case .hostKeyChanged = e { pass("hostkey.changed") } else { fail("hostkey.changed", "\(e)") }
        }
    }

    // 配置文件 + 别名
    await run("config") {
        let cfg = """
        Host kzalias
          HostName \(host)
          User \(user)
          Port \(sshPort)
          IdentityFile ~/.ssh/id_ed25519
          IdentitiesOnly yes
          StrictHostKeyChecking no
          LocalForward 0 127.0.0.1:\(httpPort)
        """
        let log = Log()
        let (c, st) = try await connect("ssh -N kzalias", config: cfg, hooks: hooks(keys: all, log: log))
        defer { Task { await c.close() } }
        guard let port = st.first?.boundPort else { fail("config", "没有转发 \(st)"); return }
        let body = try await httpGet(port: port, path: "/marker.txt")
        check("config", String(decoding: body, as: UTF8.self).contains(marker), "\(log.text)")
    }

    // 关闭后端口释放、onClose 被调用
    await run("close") {
        let log = Log()
        let (c, st) = try await connect("\(base) -N -i id_ed25519 -L 0:127.0.0.1:\(httpPort) \(target)", hooks: hooks(keys: all, log: log))
        let port = st.first!.boundPort!
        let closedFlag = Counter()
        c.onClose = { _ in closedFlag.inc() }
        await c.close()
        try await Task.sleep(nanoseconds: 300_000_000)
        check("close.callback", closedFlag.n >= 1, "onClose 没有调用")
        do {
            _ = try await httpGet(port: port, path: "/marker.txt")
            fail("close.port", "关闭后端口还能连")
        } catch { pass("close.port") }
    }

    print("\n通过 \(passes) 项，失败 \(failures) 项")
    annotate(failures == 0 ? "notice" : "error", "SSH 端到端测试：通过 \(passes) 项，失败 \(failures) 项\n" + failLines.joined(separator: "\n"))
    exit(failures == 0 ? 0 : 1)
}

await runAll()

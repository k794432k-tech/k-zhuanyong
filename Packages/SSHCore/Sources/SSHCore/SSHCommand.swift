import Foundation

// MARK: - 解析出来的结构

/// 一条端口转发（-L / -R / -D）
public struct SSHForward: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: String, Sendable { case local = "L", remote = "R", dynamic = "D", remoteDynamic = "R*" }
    public var kind: Kind
    /// 监听地址；nil 表示默认（-L/-D 只监听本机，-R 由服务器决定，默认 localhost）
    public var bindHost: String?
    public var bindPort: Int
    /// 目标（动态转发为空）
    public var targetHost: String
    public var targetPort: Int

    public init(kind: Kind, bindHost: String?, bindPort: Int, targetHost: String = "", targetPort: Int = 0) {
        self.kind = kind
        self.bindHost = bindHost
        self.bindPort = bindPort
        self.targetHost = targetHost
        self.targetPort = targetPort
    }

    public var isDynamic: Bool { kind == .dynamic || kind == .remoteDynamic }

    public var description: String {
        let bind = (bindHost.map { $0.contains(":") ? "[\($0)]" : $0 }.map { "\($0):" } ?? "") + "\(bindPort)"
        switch kind {
        case .local: return "-L \(bind):\(targetHost):\(targetPort)"
        case .remote: return "-R \(bind):\(targetHost):\(targetPort)"
        case .dynamic: return "-D \(bind)"
        case .remoteDynamic: return "-R \(bind)"
        }
    }
}

public enum StrictHostKeyChecking: String, Sendable {
    case yes, no, acceptNew = "accept-new", ask
}

/// 命令行和配置文件里读出来的所有选项（还没合并配置文件）
public struct SSHOptions: Sendable {
    public var destination: String?
    public var hostName: String?
    public var user: String?
    public var port: Int?
    public var identityFiles: [String] = []
    public var localForwards: [SSHForward] = []
    public var remoteForwards: [SSHForward] = []
    public var dynamicForwards: [SSHForward] = []
    public var proxyJump: String?
    public var noRemoteCommand = false
    public var requestTTY = 0
    public var disableTTY = false
    public var command: [String] = []
    public var remoteCommand: String?
    public var gatewayPorts: Bool?
    public var strictHostKeyChecking: StrictHostKeyChecking?
    public var knownHostsDisabled: Bool?
    public var connectTimeout: Int?
    public var serverAliveInterval: Int?
    public var identitiesOnly: Bool?
    public var passwordAuthentication: Bool?
    public var pubkeyAuthentication: Bool?
    public var exitOnForwardFailure: Bool?
    public var verbose = 0
    public var quiet = false
    public var warnings: [String] = []

    public init() {}
}

public struct SSHParseError: LocalizedError, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

// MARK: - 拆分命令行（支持引号和反斜杠）

public enum SSHShellWords {
    public static func split(_ s: String) throws -> [String] {
        var out: [String] = []
        var cur = ""
        var hasToken = false
        var quote: Character? = nil
        var escape = false
        for ch in s {
            if escape {
                cur.append(ch)
                escape = false
                hasToken = true
                continue
            }
            if let q = quote {
                if ch == q {
                    quote = nil
                } else if ch == "\\" && q == "\"" {
                    escape = true
                } else {
                    cur.append(ch)
                }
                continue
            }
            switch ch {
            case "\\":
                escape = true
            case "'", "\"":
                quote = ch
                hasToken = true
            case " ", "\t", "\n", "\r":
                if hasToken || !cur.isEmpty { out.append(cur) }
                cur = ""
                hasToken = false
            default:
                cur.append(ch)
                hasToken = true
            }
        }
        if quote != nil { throw SSHParseError("引号没有闭合") }
        if escape { cur.append("\\") }
        if hasToken || !cur.isEmpty { out.append(cur) }
        return out
    }
}

// MARK: - 解析 ssh 命令

public enum SSHCommandParser {
    private static let flagsNoArg = Set("1246AaCfGgKkMNnqsTtVvXxYy")
    private static let flagsWithArg = Set("BbcDEeFIiJLlmOoPpQRSWw")

    /// 解析一条完整的 ssh 命令，例如：ssh -N -D 1080 -p 2222 -i id_ed25519 root@1.2.3.4
    public static func parse(_ commandLine: String) throws -> SSHOptions {
        var tokens = try SSHShellWords.split(commandLine)
        if let first = tokens.first, first == "ssh" || first.hasSuffix("/ssh") { tokens.removeFirst() }
        guard !tokens.isEmpty else { throw SSHParseError("请填写 ssh 命令，例如：ssh -N -D 1080 root@1.2.3.4") }

        var o = SSHOptions()
        var i = 0
        var terminated = false
        while i < tokens.count {
            let t = tokens[i]
            if !terminated && t == "--" {
                terminated = true
                i += 1
                continue
            }
            if !terminated && t.hasPrefix("-") && t.count > 1 {
                var chars = Array(t.dropFirst())
                while !chars.isEmpty {
                    let c = chars.removeFirst()
                    if flagsNoArg.contains(c) {
                        try applyFlag(c, &o)
                    } else if flagsWithArg.contains(c) {
                        var value: String
                        if !chars.isEmpty {
                            value = String(chars)
                            chars = []
                        } else {
                            i += 1
                            guard i < tokens.count else { throw SSHParseError("选项 -\(c) 后面缺少参数") }
                            value = tokens[i]
                        }
                        if value.isEmpty && c != "o" { throw SSHParseError("选项 -\(c) 的参数是空的") }
                        try applyArg(c, value, &o)
                    } else {
                        throw SSHParseError("不认识的选项 -\(c)")
                    }
                }
                i += 1
                continue
            }
            if o.destination == nil {
                try setDestination(t, &o)
                i += 1
                continue
            }
            // 目标后面的就是要在服务器上执行的命令
            o.command = Array(tokens[i...])
            break
        }
        guard o.destination != nil else { throw SSHParseError("没有写要连接的服务器（例如 root@1.2.3.4）") }
        return o
    }

    static func setDestination(_ t: String, _ o: inout SSHOptions) throws {
        var s = t
        if s.lowercased().hasPrefix("ssh://") {
            s.removeFirst(6)
            if s.hasSuffix("/") { s.removeLast() }
            var user: String?
            if let at = s.lastIndex(of: "@") {
                user = String(s[..<at])
                s = String(s[s.index(after: at)...])
            }
            let (h, p) = try splitHostPort(s)
            if let u = user, !u.isEmpty { o.user = o.user ?? u }
            if let p = p { o.port = o.port ?? p }
            o.destination = h
            return
        }
        if let at = s.lastIndex(of: "@") {
            let u = String(s[..<at])
            s = String(s[s.index(after: at)...])
            if !u.isEmpty { o.user = o.user ?? u }
        }
        if s.hasPrefix("[") && s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        guard !s.isEmpty else { throw SSHParseError("服务器地址是空的") }
        o.destination = s
    }

    /// host、host:port、[v6]、[v6]:port
    static func splitHostPort(_ s: String) throws -> (String, Int?) {
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { throw SSHParseError("地址 \(s) 的方括号没有闭合") }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.first == ":", let p = Int(rest.dropFirst()), (1...65535).contains(p) else {
                throw SSHParseError("端口不正确：\(s)")
            }
            return (host, p)
        }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard let p = Int(parts[1]), (1...65535).contains(p) else { throw SSHParseError("端口不正确：\(s)") }
            return (String(parts[0]), p)
        }
        return (s, nil)
    }

    static func applyFlag(_ c: Character, _ o: inout SSHOptions) throws {
        switch c {
        case "N": o.noRemoteCommand = true
        case "T": o.disableTTY = true
        case "t": o.requestTTY += 1
        case "g": o.gatewayPorts = o.gatewayPorts ?? true
        case "v": o.verbose += 1
        case "q": o.quiet = true
        case "f": o.warnings.append("-f：App 里的连接本来就在后台保持，已忽略")
        case "A": o.warnings.append("-A（转发 ssh-agent）不支持，已忽略")
        case "X", "Y": o.warnings.append("-\(c)（X11 转发）不支持，已忽略")
        case "s": o.warnings.append("-s（子系统）不支持，已忽略")
        case "M": o.warnings.append("-M（连接复用）不支持，已忽略")
        case "V": o.warnings.append("K专用 内置 SSH（SwiftNIO SSH / Citadel）")
        default: break   // -1 -2 -4 -6 -a -C -G -K -k -n -x -y：不影响这里的连接，忽略
        }
    }

    static func applyArg(_ c: Character, _ v: String, _ o: inout SSHOptions) throws {
        switch c {
        case "p":
            guard let p = Int(v), (1...65535).contains(p) else { throw SSHParseError("端口不正确：-p \(v)") }
            o.port = p
        case "l": o.user = v
        case "i": o.identityFiles.append(v)
        case "L": o.localForwards.append(try parseForward(v, kind: .local))
        case "R": o.remoteForwards.append(try parseForward(v, kind: .remote))
        case "D": o.dynamicForwards.append(try parseForward(v, kind: .dynamic))
        case "J": o.proxyJump = o.proxyJump ?? v
        case "o": try applyOption(v, &o, fromConfig: false)
        case "F": o.warnings.append("-F：请把配置写在 App 的「SSH 配置」里，已忽略 \(v)")
        case "W": throw SSHParseError("-W（标准输入输出转发）在 App 里没有意义，不支持")
        case "O": throw SSHParseError("-O（控制主连接）不支持")
        case "w": throw SSHParseError("-w（tun 隧道）在 iOS 上不支持")
        case "E", "S", "e", "b", "c", "m", "B", "I", "P", "Q":
            o.warnings.append("-\(c) \(v)：已忽略")
        default: break
        }
    }

    /// 端口转发格式：
    ///   -L [bind:]port:host:hostport   -R [bind:]port:host:hostport   -R [bind:]port（远程动态）
    ///   -D [bind:]port
    public static func parseForward(_ spec: String, kind: SSHForward.Kind) throws -> SSHForward {
        let f = try splitForwardFields(spec)
        func port(_ s: String, allowZero: Bool = true) throws -> Int {
            guard let p = Int(s), ((allowZero ? 0 : 1)...65535).contains(p) else { throw SSHParseError("端口不正确：\(s)（在 \(spec) 里）") }
            return p
        }
        func bind(_ s: String) -> String? {
            if s.isEmpty || s == "*" { return "0.0.0.0" }
            return s
        }
        if f.contains(where: { $0.contains("/") }) {
            throw SSHParseError("不支持 Unix 套接字转发：\(spec)")
        }
        switch kind {
        case .dynamic:
            switch f.count {
            case 1: return SSHForward(kind: .dynamic, bindHost: nil, bindPort: try port(f[0]))
            case 2: return SSHForward(kind: .dynamic, bindHost: bind(f[0]), bindPort: try port(f[1]))
            default: throw SSHParseError("-D 格式应为 [地址:]端口，例如 -D 1080")
            }
        case .local, .remote:
            switch f.count {
            case 1 where kind == .remote:
                return SSHForward(kind: .remoteDynamic, bindHost: nil, bindPort: try port(f[0]))
            case 2 where kind == .remote:
                return SSHForward(kind: .remoteDynamic, bindHost: bind(f[0]), bindPort: try port(f[1]))
            case 3:
                return SSHForward(kind: kind, bindHost: nil, bindPort: try port(f[0]),
                                  targetHost: f[1], targetPort: try port(f[2], allowZero: false))
            case 4:
                return SSHForward(kind: kind, bindHost: bind(f[0]), bindPort: try port(f[1]),
                                  targetHost: f[2], targetPort: try port(f[3], allowZero: false))
            default:
                throw SSHParseError("-\(kind.rawValue) 格式应为 [地址:]端口:目标主机:目标端口，例如 -\(kind.rawValue) 8080:127.0.0.1:80")
            }
        case .remoteDynamic:
            throw SSHParseError("内部错误")
        }
    }

    /// 按冒号拆分，方括号里的 IPv6 地址不拆
    static func splitForwardFields(_ s: String) throws -> [String] {
        var out: [String] = []
        var cur = ""
        var inBracket = false
        for ch in s {
            if ch == "[" { inBracket = true; continue }
            if ch == "]" { inBracket = false; continue }
            if ch == ":" && !inBracket {
                out.append(cur)
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        if inBracket { throw SSHParseError("方括号没有闭合：\(s)") }
        out.append(cur)
        return out
    }

    // MARK: -o 选项 / 配置文件里的一行

    static func yesNo(_ v: String) -> Bool? {
        switch v.lowercased() {
        case "yes", "true", "on": return true
        case "no", "false", "off": return false
        default: return nil
        }
    }

    /// `Key=Value` 或 `Key Value`。fromConfig 为 true 时只填还没设置的值（和 ssh 一样，先出现的生效）
    static func applyOption(_ raw: String, _ o: inout SSHOptions, fromConfig: Bool) throws {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        var key = ""
        var value = ""
        if let eq = line.firstIndex(where: { $0 == "=" || $0 == " " || $0 == "\t" }) {
            key = String(line[..<eq])
            value = String(line[line.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: " \t="))
        } else {
            key = line
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
        let k = key.lowercased()
        func setInt(_ target: inout Int?, _ name: String) throws {
            guard let n = Int(value) else { throw SSHParseError("\(name) 应该是数字：\(value)") }
            if !fromConfig || target == nil { target = n }
        }
        func setBool(_ target: inout Bool?) {
            if let b = yesNo(value), !fromConfig || target == nil { target = b }
        }
        switch k {
        case "hostname": if !fromConfig || o.hostName == nil { o.hostName = value }
        case "user": if !fromConfig || o.user == nil { o.user = value }
        case "port":
            guard let p = Int(value), (1...65535).contains(p) else { throw SSHParseError("Port 不正确：\(value)") }
            if !fromConfig || o.port == nil { o.port = p }
        case "identityfile": o.identityFiles.append(value)
        case "localforward": o.localForwards.append(try parseForward(configForwardSpec(value), kind: .local))
        case "remoteforward": o.remoteForwards.append(try parseForward(configForwardSpec(value), kind: .remote))
        case "dynamicforward": o.dynamicForwards.append(try parseForward(value, kind: .dynamic))
        case "proxyjump": if !fromConfig || o.proxyJump == nil { o.proxyJump = value }
        case "gatewayports": setBool(&o.gatewayPorts)
        case "stricthostkeychecking":
            let v: StrictHostKeyChecking?
            switch value.lowercased() {
            case "yes", "true": v = .yes
            case "no", "off", "false": v = .no
            case "accept-new": v = .acceptNew
            case "ask": v = .ask
            default: v = nil
            }
            if let v = v, !fromConfig || o.strictHostKeyChecking == nil { o.strictHostKeyChecking = v }
        case "userknownhostsfile", "globalknownhostsfile":
            if value == "/dev/null", !fromConfig || o.knownHostsDisabled == nil { o.knownHostsDisabled = true }
        case "connecttimeout": try setInt(&o.connectTimeout, "ConnectTimeout")
        case "serveraliveinterval": try setInt(&o.serverAliveInterval, "ServerAliveInterval")
        case "identitiesonly": setBool(&o.identitiesOnly)
        case "passwordauthentication": setBool(&o.passwordAuthentication)
        case "pubkeyauthentication": setBool(&o.pubkeyAuthentication)
        case "exitonforwardfailure": setBool(&o.exitOnForwardFailure)
        case "requesttty":
            switch value.lowercased() {
            case "yes", "force": o.requestTTY = max(o.requestTTY, 1)
            case "no": o.disableTTY = true
            default: break
            }
        case "sessiontype":
            if value.lowercased() == "none" { o.noRemoteCommand = true }
        case "remotecommand": if !fromConfig || o.remoteCommand == nil { o.remoteCommand = value }
        case "loglevel":
            if value.uppercased().hasPrefix("DEBUG") || value.uppercased() == "VERBOSE" { o.verbose = max(o.verbose, 1) }
            if value.uppercased() == "QUIET" { o.quiet = true }
        case "serveralivecountmax", "batchmode", "compression", "tcpkeepalive", "addkeystoagent", "usekeychain",
             "hostkeyalgorithms", "ciphers", "macs", "kexalgorithms", "pubkeyacceptedalgorithms",
             "pubkeyacceptedkeytypes", "hostkeyalias", "sendenv", "setenv", "visualhostkey", "hashknownhosts",
             "checkhostip", "addressfamily", "preferredauthentications", "kbdinteractiveauthentication",
             "challengeresponseauthentication", "gssapiauthentication", "updatehostkeys", "loglevel_",
             "controlmaster", "controlpath", "controlpersist", "forwardagent", "forwardx11", "forwardx11trusted",
             "identityagent", "canonicalizehostname", "numberofpasswordprompts", "escapechar", "permitlocalcommand",
             "localcommand", "include", "ipqos", "rekeylimit", "streamlocalbindunlink", "verifyhostkeydns":
            break
        default:
            o.warnings.append("不认识的选项：\(key)")
        }
    }

    /// 配置文件里的 LocalForward 是「[bind:]port host:hostport」，转成命令行格式
    static func configForwardSpec(_ v: String) -> String {
        let parts = v.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if parts.count == 2 { return parts[0] + ":" + parts[1] }
        return v
    }
}

// MARK: - SSH 配置（和 ~/.ssh/config 一样的格式）

public struct SSHConfigFile: Sendable {
    struct Block: Sendable {
        var patterns: [String]
        var lines: [String]
    }
    var global: [String] = []
    var blocks: [Block] = []
    public var warnings: [String] = []

    public init(_ text: String) {
        var current: Block?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("host ") || lower.hasPrefix("host=") || lower.hasPrefix("host\t") {
                if let c = current { blocks.append(c) }
                let pats = line.dropFirst(4).split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
                current = Block(patterns: pats, lines: [])
                continue
            }
            if lower.hasPrefix("match ") {
                if let c = current { blocks.append(c) }
                current = Block(patterns: ["__match_unsupported__"], lines: [])
                warnings.append("配置里的 Match 段不支持，已忽略")
                continue
            }
            if current != nil { current!.lines.append(line) } else { global.append(line) }
        }
        if let c = current { blocks.append(c) }
    }

    /// 某个主机名（命令里写的那个）适用的所有配置行，按出现顺序
    public func lines(for host: String) -> [String] {
        var out: [String] = []
        for b in blocks where SSHConfigFile.matches(host, patterns: b.patterns) {
            out.append(contentsOf: b.lines)
        }
        // 写在所有 Host 段之前的行对所有主机生效（放在最后：Host 段里的优先）
        return out + global
    }

    public var hostAliases: [String] {
        blocks.flatMap { $0.patterns }.filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") && $0 != "__match_unsupported__" }
    }

    static func matches(_ host: String, patterns: [String]) -> Bool {
        var matched = false
        for p in patterns {
            if p.hasPrefix("!") {
                if glob(host.lowercased(), String(p.dropFirst()).lowercased()) { return false }
            } else if glob(host.lowercased(), p.lowercased()) {
                matched = true
            }
        }
        return matched
    }

    static func glob(_ s: String, _ p: String) -> Bool {
        let sc = Array(s), pc = Array(p)
        var memo = [[Bool?]](repeating: [Bool?](repeating: nil, count: pc.count + 1), count: sc.count + 1)
        func m(_ i: Int, _ j: Int) -> Bool {
            if let v = memo[i][j] { return v }
            var r: Bool
            if j == pc.count { r = i == sc.count }
            else if pc[j] == "*" { r = m(i, j + 1) || (i < sc.count && m(i + 1, j)) }
            else if i < sc.count && (pc[j] == "?" || pc[j] == sc[i]) { r = m(i + 1, j + 1) }
            else { r = false }
            memo[i][j] = r
            return r
        }
        return m(0, 0)
    }
}

// MARK: - 最终的连接计划

public struct SSHHop: Sendable, Hashable, CustomStringConvertible {
    public var alias: String
    public var host: String
    public var port: Int
    public var user: String
    public var identityFiles: [String]

    public var description: String { "\(user)@\(host)" + (port == 22 ? "" : ":\(port)") }
}

public struct SSHPlan: Sendable {
    public enum Mode: Sendable, Equatable {
        case tunnelOnly        // -N
        case shell             // 交互式终端
        case command(String)   // ssh host 命令
    }

    public var target: SSHHop
    public var jumps: [SSHHop]
    public var forwards: [SSHForward]
    public var mode: Mode
    public var requestTTY: Bool
    public var gatewayPorts: Bool
    public var strictHostKeyChecking: StrictHostKeyChecking
    public var knownHostsDisabled: Bool
    public var connectTimeout: Int
    public var serverAliveInterval: Int
    public var identitiesOnly: Bool
    public var passwordAuthentication: Bool
    public var pubkeyAuthentication: Bool
    public var exitOnForwardFailure: Bool
    public var verbose: Int
    public var warnings: [String]

    /// 解析命令并合并配置文件
    public static func make(command: String, config: String = "", defaultUser: String = "root") throws -> SSHPlan {
        var o = try SSHCommandParser.parse(command)
        let cfg = SSHConfigFile(config)
        let alias = o.destination!
        for line in cfg.lines(for: alias) {
            try SSHCommandParser.applyOption(line, &o, fromConfig: true)
        }
        var warnings = o.warnings + cfg.warnings

        let target = SSHHop(alias: alias, host: o.hostName ?? alias, port: o.port ?? 22,
                            user: o.user ?? defaultUser, identityFiles: o.identityFiles)
        if o.user == nil { warnings.append("没有写用户名，使用 \(defaultUser)") }

        var jumps: [SSHHop] = []
        if let pj = o.proxyJump, pj.lowercased() != "none" {
            for spec in pj.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !spec.isEmpty {
                var j = SSHOptions()
                try SSHCommandParser.setDestination(spec, &j)
                // 跳板机名字里可以带 :端口
                if j.port == nil, let d = j.destination, !d.contains("::"), d.contains(":") {
                    let (h, p) = try SSHCommandParser.splitHostPort(d)
                    j.destination = h
                    j.port = p
                }
                let jAlias = j.destination!
                for line in cfg.lines(for: jAlias) {
                    try SSHCommandParser.applyOption(line, &j, fromConfig: true)
                }
                jumps.append(SSHHop(alias: jAlias, host: j.hostName ?? jAlias, port: j.port ?? 22,
                                    user: j.user ?? target.user,
                                    identityFiles: j.identityFiles.isEmpty ? o.identityFiles : j.identityFiles))
            }
        }

        let mode: Mode
        if o.noRemoteCommand {
            mode = .tunnelOnly
            if !o.command.isEmpty { warnings.append("用了 -N，后面的命令不会执行") }
        } else if !o.command.isEmpty {
            mode = .command(o.command.joined(separator: " "))
        } else if let rc = o.remoteCommand, !rc.isEmpty {
            mode = .command(rc)
        } else {
            mode = .shell
        }

        return SSHPlan(
            target: target,
            jumps: jumps,
            forwards: o.localForwards + o.dynamicForwards + o.remoteForwards,
            mode: mode,
            requestTTY: o.requestTTY > 0 && !o.disableTTY,
            gatewayPorts: o.gatewayPorts ?? false,
            strictHostKeyChecking: o.strictHostKeyChecking ?? .ask,
            knownHostsDisabled: o.knownHostsDisabled ?? false,
            connectTimeout: o.connectTimeout ?? 20,
            serverAliveInterval: o.serverAliveInterval ?? 0,
            identitiesOnly: o.identitiesOnly ?? false,
            passwordAuthentication: o.passwordAuthentication ?? true,
            pubkeyAuthentication: o.pubkeyAuthentication ?? true,
            exitOnForwardFailure: o.exitOnForwardFailure ?? false,
            verbose: o.verbose,
            warnings: warnings
        )
    }

    /// 用来显示的简短说明
    public var summary: String {
        var parts: [String] = []
        if !jumps.isEmpty { parts.append("经 " + jumps.map(\.description).joined(separator: " → ")) }
        parts.append(target.description)
        return parts.joined(separator: " → ")
    }
}

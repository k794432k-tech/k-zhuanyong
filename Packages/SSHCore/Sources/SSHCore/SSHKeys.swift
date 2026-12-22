import Foundation
import Crypto
import _CryptoExtras
import NIOCore
import NIOSSH
import Citadel
import CSSHBcrypt

// MARK: - 错误

public enum SSHKeyError: LocalizedError, Sendable {
    case needPassphrase
    case wrongPassphrase
    case unsupported(String)
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .needPassphrase: return "这个私钥有密码保护，需要输入私钥密码"
        case .wrongPassphrase: return "私钥密码不对"
        case .unsupported(let s): return "不支持的私钥：\(s)"
        case .invalid(let s): return "私钥格式不正确：\(s)"
        }
    }
}

// MARK: - 读字节

struct SSHBytesReader {
    var bytes: [UInt8]
    var pos = 0
    init(_ b: [UInt8]) { bytes = b }

    var remaining: Int { bytes.count - pos }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw SSHKeyError.invalid("数据被截断") }
        let v = bytes[pos..<pos + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        pos += 4
        return v
    }

    mutating func take(_ n: Int) throws -> [UInt8] {
        guard n >= 0, remaining >= n else { throw SSHKeyError.invalid("数据被截断") }
        defer { pos += n }
        return Array(bytes[pos..<pos + n])
    }

    mutating func string() throws -> [UInt8] {
        let n = Int(try u32())
        return try take(n)
    }

    mutating func text() throws -> String {
        String(decoding: try string(), as: UTF8.self)
    }
}

enum SSHBytes {
    static func u32(_ v: Int) -> [UInt8] {
        [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }

    static func string(_ b: [UInt8]) -> [UInt8] { u32(b.count) + b }
    static func string(_ s: String) -> [UInt8] { string(Array(s.utf8)) }

    /// SSH 的 mpint：去掉前导 0，最高位是 1 时补一个 0
    static func mpint(_ raw: [UInt8]) -> [UInt8] {
        var b = Array(raw.drop(while: { $0 == 0 }))
        if let f = b.first, f & 0x80 != 0 { b.insert(0, at: 0) }
        return string(b)
    }

    static func stripZeros(_ b: [UInt8]) -> [UInt8] {
        let s = Array(b.drop(while: { $0 == 0 }))
        return s.isEmpty ? [0] : s
    }

    static func leftPad(_ b: [UInt8], to n: Int) -> [UInt8] {
        let s = Array(b.drop(while: { $0 == 0 }))
        if s.count >= n { return Array(s.suffix(n)) }
        return [UInt8](repeating: 0, count: n - s.count) + s
    }
}

extension ByteBuffer {
    @discardableResult
    mutating func writeSSHBytes(_ b: [UInt8]) -> Int {
        writeInteger(UInt32(b.count)) + writeBytes(b)
    }

    mutating func readSSHBytes() -> [UInt8]? {
        guard let n: UInt32 = readInteger(), let b = readBytes(length: Int(n)) else { return nil }
        return b
    }
}

// MARK: - RSA（用 SHA-256/512 签名，新版 OpenSSH 默认不再接受 SHA-1 的 ssh-rsa）

public protocol KZRSAAlgorithm {
    static var name: String { get }
    static func sign(_ key: _RSA.Signing.PrivateKey, _ data: Data) throws -> Data
}

public enum KZRSASHA512: KZRSAAlgorithm {
    public static let name = "rsa-sha2-512"
    public static func sign(_ key: _RSA.Signing.PrivateKey, _ data: Data) throws -> Data {
        try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
    }
}

public enum KZRSASHA256: KZRSAAlgorithm {
    public static let name = "rsa-sha2-256"
    public static func sign(_ key: _RSA.Signing.PrivateKey, _ data: Data) throws -> Data {
        try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
    }
}

public enum KZRSASHA1: KZRSAAlgorithm {
    public static let name = "ssh-rsa"
    public static func sign(_ key: _RSA.Signing.PrivateKey, _ data: Data) throws -> Data {
        try key.signature(for: Insecure.SHA1.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation
    }
}

public final class KZRSAPublicKey<A: KZRSAAlgorithm>: NIOSSHPublicKeyProtocol {
    public static var publicKeyPrefix: String { A.name }
    let e: [UInt8]
    let n: [UInt8]

    init(e: [UInt8], n: [UInt8]) {
        self.e = e
        self.n = n
    }

    public var rawRepresentation: Data {
        var b = ByteBuffer()
        _ = write(to: &b)
        return Data(b.readableBytesView)
    }

    /// 客户端不需要验证自己的签名
    public func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool { false }

    public func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeBytes(SSHBytes.mpint(e)) + buffer.writeBytes(SSHBytes.mpint(n))
    }

    public static func read(from buffer: inout ByteBuffer) throws -> KZRSAPublicKey<A> {
        guard let e = buffer.readSSHBytes(), let n = buffer.readSSHBytes() else { throw SSHKeyError.invalid("RSA 公钥") }
        return KZRSAPublicKey<A>(e: e, n: n)
    }
}

public struct KZRSASignature<A: KZRSAAlgorithm>: NIOSSHSignatureProtocol {
    public static var signaturePrefix: String { A.name }
    public let rawRepresentation: Data

    public func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeSSHBytes(Array(rawRepresentation))
    }

    public static func read(from buffer: inout ByteBuffer) throws -> KZRSASignature<A> {
        guard let b = buffer.readSSHBytes() else { throw SSHKeyError.invalid("RSA 签名") }
        return KZRSASignature<A>(rawRepresentation: Data(b))
    }
}

public final class KZRSAPrivateKey<A: KZRSAAlgorithm>: NIOSSHPrivateKeyProtocol {
    public static var keyPrefix: String { A.name }
    let key: _RSA.Signing.PrivateKey
    let pub: KZRSAPublicKey<A>

    init(key: _RSA.Signing.PrivateKey, e: [UInt8], n: [UInt8]) {
        self.key = key
        self.pub = KZRSAPublicKey<A>(e: e, n: n)
    }

    public var publicKey: NIOSSHPublicKeyProtocol { pub }

    public func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        KZRSASignature<A>(rawRepresentation: try A.sign(key, Data(data)))
    }
}

/// 只提供一次公钥认证的代理（Citadel 的自定义认证只会被调用一次）
final class KZOneKeyAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    let username: String
    let key: NIOSSHPrivateKey
    private var used = false

    init(username: String, key: NIOSSHPrivateKey) {
        self.username = username
        self.key = key
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !used else {
            nextChallengePromise.fail(SSHClientError.allAuthenticationOptionsFailed)
            return
        }
        guard availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHClientError.unsupportedPrivateKeyAuthentication)
            return
        }
        used = true
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "",
                                                                   offer: .privateKey(.init(privateKey: key))))
    }
}

// MARK: - 解析好的私钥

public struct SSHPrivateKey: @unchecked Sendable {
    public enum Kind {
        case ed25519(Curve25519.Signing.PrivateKey)
        case p256(P256.Signing.PrivateKey)
        case p384(P384.Signing.PrivateKey)
        case p521(P521.Signing.PrivateKey)
        case rsa(_RSA.Signing.PrivateKey, e: [UInt8], n: [UInt8])
    }

    public let kind: Kind
    public let comment: String

    public var typeName: String {
        switch kind {
        case .ed25519: return "ssh-ed25519"
        case .p256: return "ecdsa-sha2-nistp256"
        case .p384: return "ecdsa-sha2-nistp384"
        case .p521: return "ecdsa-sha2-nistp521"
        case .rsa: return "ssh-rsa"
        }
    }

    public var displayType: String {
        switch kind {
        case .ed25519: return "ED25519"
        case .p256: return "ECDSA P-256"
        case .p384: return "ECDSA P-384"
        case .p521: return "ECDSA P-521"
        case .rsa(_, _, let n): return "RSA \(SSHBytes.stripZeros(n).count * 8)"
        }
    }

    /// 公钥数据（OpenSSH 线格式）
    public var publicKeyBlob: [UInt8] {
        switch kind {
        case .ed25519(let k):
            return SSHBytes.string("ssh-ed25519") + SSHBytes.string(Array(k.publicKey.rawRepresentation))
        case .p256(let k):
            return SSHBytes.string("ecdsa-sha2-nistp256") + SSHBytes.string("nistp256") + SSHBytes.string(Array(k.publicKey.x963Representation))
        case .p384(let k):
            return SSHBytes.string("ecdsa-sha2-nistp384") + SSHBytes.string("nistp384") + SSHBytes.string(Array(k.publicKey.x963Representation))
        case .p521(let k):
            return SSHBytes.string("ecdsa-sha2-nistp521") + SSHBytes.string("nistp521") + SSHBytes.string(Array(k.publicKey.x963Representation))
        case .rsa(_, let e, let n):
            return SSHBytes.string("ssh-rsa") + SSHBytes.mpint(e) + SSHBytes.mpint(n)
        }
    }

    /// 可以直接贴到服务器 ~/.ssh/authorized_keys 的一行
    public var publicKeyLine: String {
        typeName + " " + Data(publicKeyBlob).base64EncodedString() + (comment.isEmpty ? "" : " " + comment)
    }

    public var fingerprint: String { SSHFingerprint.sha256(publicKeyBlob) }

    /// 依次尝试的认证方式（RSA 会先试 SHA-512，再试旧的 SHA-1）
    public func authAttempts(username: String) -> [(label: String, make: @Sendable () -> SSHAuthenticationMethod)] {
        let label = "\(displayType) 密钥" + (comment.isEmpty ? "" : "（\(comment)）")
        switch kind {
        case .ed25519(let k):
            return [(label, { .ed25519(username: username, privateKey: k) })]
        case .p256(let k):
            return [(label, { .p256(username: username, privateKey: k) })]
        case .p384(let k):
            return [(label, { .p384(username: username, privateKey: k) })]
        case .p521(let k):
            return [(label, { .p521(username: username, privateKey: k) })]
        case .rsa(let k, let e, let n):
            let key512 = NIOSSHPrivateKey(custom: KZRSAPrivateKey<KZRSASHA512>(key: k, e: e, n: n))
            let key1 = NIOSSHPrivateKey(custom: KZRSAPrivateKey<KZRSASHA1>(key: k, e: e, n: n))
            return [
                (label + " rsa-sha2-512", { .custom(KZOneKeyAuth(username: username, key: key512)) }),
                (label + " ssh-rsa", { .custom(KZOneKeyAuth(username: username, key: key1)) }),
            ]
        }
    }
}

public enum SSHFingerprint {
    /// 和 ssh-keygen -l 一样的 SHA256 指纹
    public static func sha256(_ blob: [UInt8]) -> String {
        let d = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + d.replacingOccurrences(of: "=", with: "")
    }

    /// 从「ssh-ed25519 AAAA...」这种一行公钥算指纹
    public static func sha256(publicKeyLine: String) -> String {
        let parts = publicKeyLine.split(separator: " ")
        guard parts.count >= 2, let d = Data(base64Encoded: String(parts[1])) else { return "?" }
        return sha256(Array(d))
    }
}

// MARK: - 解析私钥

public enum SSHKeyParser {
    private static let setupSHA512: Void = {
        kzssh_set_crypto_hash_sha512 { out, input, len in
            guard let out = out else { return }
            let data = input.map { Data(bytes: $0, count: Int(len)) } ?? Data()
            let digest = Array(SHA512.hash(data: data))
            for i in 0..<digest.count { out[i] = digest[i] }
        }
    }()

    /// 私钥是否有密码保护
    public static func isEncrypted(_ text: String) -> Bool {
        if text.contains("Proc-Type: 4,ENCRYPTED") || text.contains("BEGIN ENCRYPTED PRIVATE KEY") { return true }
        guard let blob = try? pemBody(text, label: "OPENSSH PRIVATE KEY") else { return false }
        var r = SSHBytesReader(blob)
        guard (try? r.take(15)) == Array("openssh-key-v1\0".utf8), let cipher = try? r.text() else { return false }
        return cipher != "none"
    }

    public static func parse(_ text: String, passphrase: String? = nil) throws -> SSHPrivateKey {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("BEGIN OPENSSH PRIVATE KEY") {
            return try parseOpenSSH(try pemBody(t, label: "OPENSSH PRIVATE KEY"), passphrase: passphrase)
        }
        if t.contains("PuTTY-User-Key-File") {
            throw SSHKeyError.unsupported("PuTTY 的 .ppk 格式。请用 PuTTYgen 导出为 OpenSSH 格式")
        }
        if t.contains("Proc-Type: 4,ENCRYPTED") || t.contains("BEGIN ENCRYPTED PRIVATE KEY") {
            throw SSHKeyError.unsupported("带密码的 PEM 格式。请用 ssh-keygen -p -f 密钥文件 转成 OpenSSH 格式")
        }
        if t.contains("BEGIN RSA PRIVATE KEY") || t.contains("BEGIN PRIVATE KEY") {
            if let k = try? _RSA.Signing.PrivateKey(unsafePEMRepresentation: t) {
                let (n, e) = try rsaPublicNumbers(k)
                return SSHPrivateKey(kind: .rsa(k, e: e, n: n), comment: "")
            }
        }
        if t.contains("BEGIN EC PRIVATE KEY") || t.contains("BEGIN PRIVATE KEY") {
            if let k = try? P256.Signing.PrivateKey(pemRepresentation: t) { return SSHPrivateKey(kind: .p256(k), comment: "") }
            if let k = try? P384.Signing.PrivateKey(pemRepresentation: t) { return SSHPrivateKey(kind: .p384(k), comment: "") }
            if let k = try? P521.Signing.PrivateKey(pemRepresentation: t) { return SSHPrivateKey(kind: .p521(k), comment: "") }
        }
        if t.hasPrefix("ssh-") || t.hasPrefix("ecdsa-") {
            throw SSHKeyError.invalid("这是公钥（.pub），这里要填的是私钥（不带 .pub 的那个文件）")
        }
        throw SSHKeyError.invalid("没有认出私钥格式。支持 OpenSSH 格式（-----BEGIN OPENSSH PRIVATE KEY-----）和 PEM 格式")
    }

    static func pemBody(_ text: String, label: String) throws -> [UInt8] {
        guard let b = text.range(of: "-----BEGIN \(label)-----"),
              let e = text.range(of: "-----END \(label)-----", range: b.upperBound..<text.endIndex) else {
            throw SSHKeyError.invalid("找不到 BEGIN/END 标记")
        }
        let body = text[b.upperBound..<e.lowerBound].filter { !$0.isWhitespace }
        guard let d = Data(base64Encoded: String(body)) else { throw SSHKeyError.invalid("Base64 内容损坏") }
        return Array(d)
    }

    /// 从 PKCS#1 公钥 DER（SEQUENCE { n INTEGER, e INTEGER }）取出 n、e
    static func rsaPublicNumbers(_ k: _RSA.Signing.PrivateKey) throws -> (n: [UInt8], e: [UInt8]) {
        let der = Array(k.publicKey.pkcs1DERRepresentation)
        var i = 0
        func readLen() throws -> Int {
            guard i < der.count else { throw SSHKeyError.invalid("RSA DER") }
            let first = Int(der[i]); i += 1
            if first < 0x80 { return first }
            let n = first & 0x7f
            guard n <= 4, i + n <= der.count else { throw SSHKeyError.invalid("RSA DER") }
            var v = 0
            for _ in 0..<n { v = (v << 8) | Int(der[i]); i += 1 }
            return v
        }
        func readInt() throws -> [UInt8] {
            guard i < der.count, der[i] == 0x02 else { throw SSHKeyError.invalid("RSA DER") }
            i += 1
            let l = try readLen()
            guard i + l <= der.count else { throw SSHKeyError.invalid("RSA DER") }
            defer { i += l }
            return Array(der[i..<i + l])
        }
        guard der.first == 0x30 else { throw SSHKeyError.invalid("RSA DER") }
        i = 1
        _ = try readLen()
        let n = try readInt()
        let e = try readInt()
        return (SSHBytes.stripZeros(n), SSHBytes.stripZeros(e))
    }

    static func parseOpenSSH(_ blob: [UInt8], passphrase: String?) throws -> SSHPrivateKey {
        _ = setupSHA512
        var r = SSHBytesReader(blob)
        guard try r.take(15) == Array("openssh-key-v1\0".utf8) else { throw SSHKeyError.invalid("不是 openssh-key-v1") }
        let cipher = try r.text()
        let kdf = try r.text()
        let kdfOptions = try r.string()
        let nkeys = try r.u32()
        guard nkeys == 1 else { throw SSHKeyError.unsupported("一个文件里有多个密钥") }
        _ = try r.string()          // 公钥
        let encrypted = try r.string()

        var plain: [UInt8]
        if cipher == "none" {
            plain = encrypted
        } else {
            guard let pass = passphrase, !pass.isEmpty else { throw SSHKeyError.needPassphrase }
            guard kdf == "bcrypt" else { throw SSHKeyError.unsupported("密钥派生方式 \(kdf)") }
            var kr = SSHBytesReader(kdfOptions)
            let salt = try kr.string()
            let rounds = try kr.u32()
            let (keyLen, ivLen): (Int, Int)
            switch cipher {
            case "aes256-ctr", "aes256-cbc": (keyLen, ivLen) = (32, 16)
            case "aes192-ctr", "aes192-cbc": (keyLen, ivLen) = (24, 16)
            case "aes128-ctr", "aes128-cbc": (keyLen, ivLen) = (16, 16)
            case "aes256-gcm@openssh.com": (keyLen, ivLen) = (32, 12)
            case "aes128-gcm@openssh.com": (keyLen, ivLen) = (16, 12)
            default: throw SSHKeyError.unsupported("加密算法 \(cipher)")
            }
            var derived = [UInt8](repeating: 0, count: keyLen + ivLen)
            let passBytes = Array(pass.utf8)
            let rc = kzssh_bcrypt_pbkdf(passBytes, passBytes.count, salt, salt.count, &derived, derived.count, rounds)
            guard rc == 0 else { throw SSHKeyError.invalid("bcrypt_pbkdf 失败") }
            let key = SymmetricKey(data: derived[0..<keyLen])
            let iv = Array(derived[keyLen...])
            switch cipher {
            case let c where c.hasSuffix("-ctr"):
                plain = Array(try AES._CTR.decrypt(encrypted, using: key, nonce: try AES._CTR.Nonce(nonceBytes: iv)))
            case let c where c.hasSuffix("-cbc"):
                plain = Array(try AES._CBC.decrypt(encrypted, using: key, iv: try AES._CBC.IV(ivBytes: iv), noPadding: true))
            default:
                // GCM：认证标签在加密数据后面
                let tag = try r.take(16)
                let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: iv), ciphertext: encrypted, tag: tag)
                do {
                    plain = Array(try AES.GCM.open(box, using: key))
                } catch {
                    throw SSHKeyError.wrongPassphrase
                }
            }
        }

        var p = SSHBytesReader(plain)
        let c1 = try p.u32()
        let c2 = try p.u32()
        guard c1 == c2 else { throw cipher == "none" ? SSHKeyError.invalid("校验失败") : SSHKeyError.wrongPassphrase }
        let type = try p.text()
        let kind: SSHPrivateKey.Kind
        switch type {
        case "ssh-ed25519":
            _ = try p.string()
            let priv = try p.string()
            guard priv.count == 64 else { throw SSHKeyError.invalid("ED25519 私钥长度") }
            kind = .ed25519(try Curve25519.Signing.PrivateKey(rawRepresentation: priv[0..<32]))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try p.string()      // 曲线名
            _ = try p.string()      // 公钥点
            let d = try p.string()
            switch type {
            case "ecdsa-sha2-nistp256": kind = .p256(try P256.Signing.PrivateKey(rawRepresentation: SSHBytes.leftPad(d, to: 32)))
            case "ecdsa-sha2-nistp384": kind = .p384(try P384.Signing.PrivateKey(rawRepresentation: SSHBytes.leftPad(d, to: 48)))
            default: kind = .p521(try P521.Signing.PrivateKey(rawRepresentation: SSHBytes.leftPad(d, to: 66)))
            }
        case "ssh-rsa":
            let n = try p.string()
            let e = try p.string()
            let d = try p.string()
            _ = try p.string()      // iqmp
            let pp = try p.string()
            let q = try p.string()
            let k = try _RSA.Signing.PrivateKey(n: SSHBytes.stripZeros(n), e: SSHBytes.stripZeros(e), d: SSHBytes.stripZeros(d),
                                                p: SSHBytes.stripZeros(pp), q: SSHBytes.stripZeros(q))
            kind = .rsa(k, e: SSHBytes.stripZeros(e), n: SSHBytes.stripZeros(n))
        case let other where other.contains("-cert-v01"):
            throw SSHKeyError.unsupported("证书 \(other)")
        case let other where other.hasPrefix("sk-"):
            throw SSHKeyError.unsupported("硬件安全密钥 \(other)")
        default:
            throw SSHKeyError.unsupported(type)
        }
        let comment = (try? p.text()) ?? ""
        return SSHPrivateKey(kind: kind, comment: comment)
    }

    // MARK: 生成新密钥

    /// 生成 ED25519 密钥，返回 OpenSSH 格式私钥和公钥行
    public static func generateEd25519(comment: String) -> (privateKey: String, publicKeyLine: String) {
        let k = Curve25519.Signing.PrivateKey()
        let pub = Array(k.publicKey.rawRepresentation)
        let pubBlob = SSHBytes.string("ssh-ed25519") + SSHBytes.string(pub)
        let check = UInt32.random(in: .min ... .max)
        var priv: [UInt8] = SSHBytes.u32(Int(check)) + SSHBytes.u32(Int(check))
        priv += SSHBytes.string("ssh-ed25519") + SSHBytes.string(pub)
        priv += SSHBytes.string(Array(k.rawRepresentation) + pub)
        priv += SSHBytes.string(comment)
        var pad: UInt8 = 1
        while priv.count % 8 != 0 { priv.append(pad); pad += 1 }
        var out = Array("openssh-key-v1\0".utf8)
        out += SSHBytes.string("none") + SSHBytes.string("none") + SSHBytes.string([UInt8]())
        out += SSHBytes.u32(1) + SSHBytes.string(pubBlob) + SSHBytes.string(priv)
        let b64 = Data(out).base64EncodedString()
        var lines: [String] = []
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 70, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n" + lines.joined(separator: "\n") + "\n-----END OPENSSH PRIVATE KEY-----\n"
        let line = "ssh-ed25519 " + Data(pubBlob).base64EncodedString() + (comment.isEmpty ? "" : " " + comment)
        return (pem, line)
    }
}

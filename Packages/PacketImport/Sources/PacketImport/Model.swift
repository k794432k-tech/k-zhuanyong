import Foundation

/// 一个请求头 / 响应头
public struct PacketHeader: Hashable {
    public var name: String
    public var value: String
    public init(_ name: String, _ value: String) { self.name = name; self.value = value }
}

/// WebSocket 消息
public struct PacketWSMessage: Hashable {
    /// in / out / close
    public var dir: String
    public var data: String
    public var time: Date?
    public init(dir: String, data: String, time: Date?) { self.dir = dir; self.data = data; self.time = time }
}

/// 从文件里导入的一条完整请求（请求 + 响应）
public struct ImportedPacket {
    public var method: String = "GET"
    public var url: String = ""
    public var httpVersion: String = "HTTP/1.1"
    public var reqHeaders: [PacketHeader] = []
    /// 已经按 Content-Encoding 解压过的请求体
    public var reqBody: Data?
    public var status: Int = 0
    public var statusText: String = ""
    public var resHeaders: [PacketHeader] = []
    /// 已经解压（gzip/deflate/br）、去掉 chunked 的响应体
    public var resBody: Data?
    /// 原始传输大小（解压前）
    public var resWireSize: Int?
    public var mime: String = ""
    public var start: Date?
    /// 毫秒
    public var duration: Int?
    public var ws: [PacketWSMessage] = []
    /// Chrome HAR 的 _resourceType 之类：document / xhr / fetch / script / stylesheet / image / media / font / websocket / other
    public var resourceType: String?
    public var error: String?
    public var note: String?
    /// 客户端 / 服务器地址（pcap 里有）
    public var client: String?
    public var server: String?

    public init() {}

    public func header(_ name: String, response: Bool = false) -> String? {
        let n = name.lowercased()
        return (response ? resHeaders : reqHeaders).first { $0.name.lowercased() == n }?.value
    }
}

public struct ImportResult {
    public var format: String
    public var packets: [ImportedPacket]
    public var warnings: [String]
    public init(format: String, packets: [ImportedPacket], warnings: [String] = []) {
        self.format = format; self.packets = packets; self.warnings = warnings
    }
}

public enum PacketImportError: Error, LocalizedError {
    case unknownFormat(String)
    case invalid(String)
    case empty(String)

    public var errorDescription: String? {
        switch self {
        case .unknownFormat(let s): return s
        case .invalid(let s): return s
        case .empty(let s): return s
        }
    }
}

// MARK: - 小工具

extension Data {
    func u16be(_ o: Int) -> Int { Int(self[startIndex + o]) << 8 | Int(self[startIndex + o + 1]) }
    func u16le(_ o: Int) -> Int { Int(self[startIndex + o + 1]) << 8 | Int(self[startIndex + o]) }
    func u32be(_ o: Int) -> UInt32 {
        let s = startIndex + o
        return UInt32(self[s]) << 24 | UInt32(self[s + 1]) << 16 | UInt32(self[s + 2]) << 8 | UInt32(self[s + 3])
    }
    func u32le(_ o: Int) -> UInt32 {
        let s = startIndex + o
        return UInt32(self[s + 3]) << 24 | UInt32(self[s + 2]) << 16 | UInt32(self[s + 1]) << 8 | UInt32(self[s])
    }
    func u32(_ o: Int, le: Bool) -> UInt32 { le ? u32le(o) : u32be(o) }
    func u16(_ o: Int, le: Bool) -> Int { le ? u16le(o) : u16be(o) }

    /// 从 0 开始计的子数据（避免 Data 切片下标的坑）
    func sub(_ from: Int, _ len: Int) -> Data {
        let s = startIndex + from
        return Data(self[s..<(s + len)])
    }

    func range(of bytes: [UInt8], from: Int = 0) -> Int? {
        guard bytes.count > 0, count >= bytes.count else { return nil }
        return withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Int? in
            let b = p.bindMemory(to: UInt8.self)
            var i = from
            let last = b.count - bytes.count
            let first = bytes[0]
            while i <= last {
                if b[i] == first {
                    var ok = true
                    for j in 1..<bytes.count where b[i + j] != bytes[j] { ok = false; break }
                    if ok { return i }
                }
                i += 1
            }
            return nil
        }
    }
}

enum Dates {
    static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ s: String?) -> Date? {
        guard var s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let d = isoFrac.date(from: s) ?? iso.date(from: s) { return d }
        // Fiddler 的 7 位小数：2026-12-28T10:00:00.1234567+08:00
        if let dot = s.firstIndex(of: "."), let tz = s[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let frac = s[s.index(after: dot)..<tz]
            if frac.count > 3 {
                s = String(s[..<s.index(after: dot)]) + frac.prefix(3) + s[tz...]
                return isoFrac.date(from: s)
            }
        }
        return nil
    }
}

/// 去掉所有 \r（统一成 \n 换行）。按 Unicode 标量处理，因为 "\r\n" 在 Swift 里是一个字符
func stripCR(_ s: String) -> String {
    String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 != "\r" }))
}

func decodeBase64(_ s: String) -> Data? {
    let clean = s.filter { !$0.isWhitespace }
    if let d = Data(base64Encoded: clean) { return d }
    let pad = (4 - clean.count % 4) % 4
    return Data(base64Encoded: clean + String(repeating: "=", count: pad))
}

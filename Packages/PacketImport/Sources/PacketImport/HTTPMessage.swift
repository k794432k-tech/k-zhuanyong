import Foundation
import CZlib
#if canImport(Compression)
import Compression
#endif

// MARK: - 解压

public enum BodyDecoder {
    /// zlib / gzip 自动识别；raw=true 时是不带头的 deflate
    static func inflate(_ data: Data, windowBits: Int32) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        let chunk = 64 * 1024
        var buf = [UInt8](repeating: 0, count: chunk)
        var input = [UInt8](data)
        var status: Int32 = Z_OK
        input.withUnsafeMutableBufferPointer { inp in
            stream.next_in = inp.baseAddress
            stream.avail_in = uInt(inp.count)
            repeat {
                buf.withUnsafeMutableBufferPointer { o in
                    stream.next_out = o.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = CZlib.inflate(&stream, Z_NO_FLUSH)
                    let produced = chunk - Int(stream.avail_out)
                    if produced > 0 { out.append(o.baseAddress!, count: produced) }
                }
                // gzip 可能有多个成员拼在一起
                if status == Z_STREAM_END && stream.avail_in > 0 {
                    inflateReset(&stream)
                    status = Z_OK
                }
            } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
        }
        if status == Z_STREAM_END || (status == Z_OK || status == Z_BUF_ERROR) && !out.isEmpty { return out }
        return nil
    }

    public static func gunzip(_ d: Data) -> Data? { inflate(d, windowBits: 15 + 32) }

    public static func deflate(_ d: Data) -> Data? {
        inflate(d, windowBits: 15 + 32) ?? inflate(d, windowBits: -15)
    }

    public static func brotli(_ d: Data) -> Data? {
        #if canImport(Compression)
        if #available(iOS 15.0, macOS 12.0, *) {
            let cap = max(d.count * 20, 64 * 1024)
            var dst = [UInt8](repeating: 0, count: cap)
            let n = d.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
                compression_decode_buffer(&dst, cap, src.bindMemory(to: UInt8.self).baseAddress!, d.count, nil, COMPRESSION_BROTLI)
            }
            if n > 0 && n < cap { return Data(dst[0..<n]) }
            if n == cap {
                // 输出太大，换成流式
                return streamDecode(d, COMPRESSION_BROTLI)
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    #if canImport(Compression)
    static func streamDecode(_ d: Data, _ algo: compression_algorithm) -> Data? {
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        let dummySrc = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyDst.deallocate(); dummySrc.deallocate() }
        var s = compression_stream(dst_ptr: dummyDst, dst_size: 0, src_ptr: dummySrc, src_size: 0, state: nil)
        guard compression_stream_init(&s, COMPRESSION_STREAM_DECODE, algo) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&s) }
        var out = Data()
        let chunk = 64 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buf.deallocate() }
        return d.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data? in
            s.src_ptr = src.bindMemory(to: UInt8.self).baseAddress!
            s.src_size = d.count
            while true {
                s.dst_ptr = buf
                s.dst_size = chunk
                let st = compression_stream_process(&s, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                out.append(buf, count: chunk - s.dst_size)
                if st == COMPRESSION_STATUS_END { return out }
                if st == COMPRESSION_STATUS_ERROR { return out.isEmpty ? nil : out }
            }
        }
    }
    #endif

    /// 按 Content-Encoding 解压；返回 (内容, 提示)
    public static func decode(_ body: Data, encoding: String?) -> (Data, String?) {
        guard let enc = encoding?.lowercased(), !enc.isEmpty, !body.isEmpty else { return (body, nil) }
        var data = body
        // 多重编码按相反顺序解
        for e in enc.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).reversed() {
            switch e {
            case "gzip", "x-gzip":
                guard let d = gunzip(data) else { return (data, "gzip 解压失败，显示原始数据") }
                data = d
            case "deflate":
                guard let d = deflate(data) else { return (data, "deflate 解压失败，显示原始数据") }
                data = d
            case "br":
                guard let d = brotli(data) else { return (data, "br（Brotli）解压失败，显示原始数据") }
                data = d
            case "identity", "":
                break
            default:
                return (data, "不支持的压缩方式 \(e)，显示原始数据")
            }
        }
        return (data, nil)
    }

    /// 去掉 chunked 分块；返回 (内容, 用掉的字节数)，数据不完整时 complete=false
    static func dechunk(_ d: Data, from start: Int = 0) -> (body: Data, consumed: Int, complete: Bool) {
        var out = Data()
        var i = start
        let crlf: [UInt8] = [13, 10]
        while i < d.count {
            guard let e = d.range(of: crlf, from: i) else { return (out, d.count - start, false) }
            let line = String(decoding: d.sub(i, e - i), as: UTF8.self)
            let hex = line.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(hex, radix: 16) else { return (out, i - start, false) }
            i = e + 2
            if size == 0 {
                // trailer，直到空行
                while let t = d.range(of: crlf, from: i) {
                    let empty = t == i
                    i = t + 2
                    if empty { break }
                }
                return (out, i - start, true)
            }
            if i + size > d.count {
                out.append(d.sub(i, d.count - i))
                return (out, d.count - start, false)
            }
            out.append(d.sub(i, size))
            i += size
            if i + 2 <= d.count && d[d.startIndex + i] == 13 { i += 2 }
        }
        return (out, i - start, false)
    }
}

// MARK: - HTTP/1.x 报文

struct HTTPHead {
    var isRequest: Bool
    var method = ""
    var target = ""
    var version = "HTTP/1.1"
    var status = 0
    var statusText = ""
    var headers: [PacketHeader] = []
    /// 头部（含空行）的字节数
    var length = 0

    func header(_ n: String) -> String? {
        let l = n.lowercased()
        return headers.first { $0.name.lowercased() == l }?.value
    }

    var contentLength: Int? {
        header("content-length").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    var chunked: Bool {
        header("transfer-encoding")?.lowercased().contains("chunked") == true
    }
}

enum HTTPParse {
    static let methods: Set<String> = ["GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH", "CONNECT", "TRACE",
                                       "PROPFIND", "PROPPATCH", "MKCOL", "COPY", "MOVE", "LOCK", "UNLOCK", "REPORT", "SEARCH", "PURGE"]

    static func looksLikeRequest(_ d: Data, at i: Int = 0) -> Bool {
        let n = min(12, d.count - i)
        guard n > 3 else { return false }
        let s = String(decoding: d.sub(i, n), as: UTF8.self)
        guard let sp = s.firstIndex(of: " ") else { return false }
        return methods.contains(String(s[..<sp]))
    }

    static func looksLikeResponse(_ d: Data, at i: Int = 0) -> Bool {
        guard d.count - i >= 8 else { return false }
        return String(decoding: d.sub(i, 5), as: UTF8.self) == "HTTP/"
    }

    /// 解析头部；数据里找不到空行时返回 nil。也接受只有 \n 的换行
    static func head(_ d: Data, at i: Int = 0) -> HTTPHead? {
        var end: Int?
        var sepLen = 4
        if let e = d.range(of: [13, 10, 13, 10], from: i) { end = e }
        if let e2 = d.range(of: [10, 10], from: i), end == nil || e2 < end! { end = e2; sepLen = 2 }
        guard let e = end else { return nil }
        // 按字节切行（"\r\n" 在 Swift 里是一个字符，不能按字符串切）
        var lines: [String] = d.sub(i, e - i).split(separator: 10, omittingEmptySubsequences: false).map { l in
            var b = Data(l)
            if b.last == 13 { b.removeLast() }
            return String(decoding: b, as: UTF8.self)
        }
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst()
        var h: HTTPHead
        if first.hasPrefix("HTTP/") {
            h = HTTPHead(isRequest: false)
            let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            h.version = parts.first.map(String.init) ?? "HTTP/1.1"
            h.status = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            h.statusText = parts.count > 2 ? String(parts[2]) : ""
        } else {
            h = HTTPHead(isRequest: true)
            let parts = first.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, methods.contains(String(parts[0])) || parts[0].allSatisfy({ $0.isUppercase }) else { return nil }
            h.method = String(parts[0])
            h.target = String(parts[1])
            h.version = parts.count > 2 ? String(parts[2]) : "HTTP/1.1"
        }
        for l in lines {
            if let c = l.firstIndex(of: ":") {
                let name = l[..<c].trimmingCharacters(in: .whitespaces)
                let value = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { h.headers.append(PacketHeader(name, value)) }
            } else if (l.hasPrefix(" ") || l.hasPrefix("\t")), var last = h.headers.popLast() {
                last.value += " " + l.trimmingCharacters(in: .whitespaces)
                h.headers.append(last)
            }
        }
        h.length = e + sepLen - i
        return h
    }

    /// 根据 Host 和请求行拼完整网址
    static func url(for h: HTTPHead, scheme: String = "http", fallbackHost: String? = nil, port: Int? = nil) -> String {
        if h.target.hasPrefix("http://") || h.target.hasPrefix("https://") || h.target.hasPrefix("ws://") || h.target.hasPrefix("wss://") {
            return h.target
        }
        if h.method == "CONNECT" { return "https://" + h.target }
        var host = h.header("host") ?? fallbackHost ?? "unknown"
        if let p = port, h.header("host") == nil, !(scheme == "http" && p == 80), !(scheme == "https" && p == 443) {
            host += ":\(p)"
        }
        let path = h.target.hasPrefix("/") || h.target == "*" ? h.target : "/" + h.target
        return "\(scheme)://\(host)\(path)"
    }

    /// 整段就是一个报文（Burp、Fiddler、粘贴）：头 + 剩下的全是正文
    static func single(_ d: Data) -> (HTTPHead, Data, String?)? {
        var start = 0
        while start < d.count, [UInt8(13), 10, 32, 9].contains(d[d.startIndex + start]) { start += 1 }
        guard var h = head(d, at: start) else {
            // 没有空行：可能只有头
            var dd = d
            dd.append(contentsOf: [13, 10, 13, 10])
            guard let h2 = head(dd, at: start) else { return nil }
            return (h2, Data(), nil)
        }
        var body = d.sub(start + h.length, d.count - start - h.length)
        var note: String?
        if h.chunked {
            let r = BodyDecoder.dechunk(body)
            if r.consumed > 0 || r.complete { body = r.body }
        } else if let cl = h.contentLength, cl < body.count {
            body = body.sub(0, cl)
        }
        let (dec, n) = BodyDecoder.decode(body, encoding: h.header("content-encoding"))
        body = dec
        note = n
        h.length = 0
        return (h, body, note)
    }

    /// 把头部和正文放进 ImportedPacket
    static func fill(_ p: inout ImportedPacket, request h: HTTPHead, body: Data, scheme: String = "http", host: String? = nil, port: Int? = nil) {
        p.method = h.method.uppercased()
        p.url = url(for: h, scheme: scheme, fallbackHost: host, port: port)
        p.httpVersion = h.version
        p.reqHeaders = h.headers
        p.reqBody = body.isEmpty ? nil : body
    }

    static func fill(_ p: inout ImportedPacket, response h: HTTPHead, body: Data, wireSize: Int? = nil) {
        p.status = h.status
        p.statusText = h.statusText
        p.resHeaders = h.headers
        p.resBody = body.isEmpty ? nil : body
        p.resWireSize = wireSize ?? h.contentLength ?? body.count
        p.mime = (h.header("content-type") ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
}

// MARK: - 内容转文字（界面显示用）

public enum BodyText {
    /// 文本就按文本显示；二进制保留为 base64，不丢数据
    public static func string(_ data: Data?, contentType: String?, limit: Int = 8 * 1024 * 1024) -> String? {
        guard let data, !data.isEmpty else { return nil }
        let ct = contentType?.lowercased() ?? ""
        if isText(data, contentType: ct) {
            if let s = String(data: data, encoding: .utf8) { return s }
            #if canImport(Darwin)
            if ct.contains("gb") || ct.isEmpty {
                let enc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
                if let s = String(data: data, encoding: String.Encoding(rawValue: enc)) { return s }
            }
            #endif
            if let s = String(data: data, encoding: .isoLatin1), !ct.hasPrefix("image/") { return s }
        }
        let d = data.count > limit ? data.prefix(limit) : data
        return "[二进制数据 \(data.count) 字节，以下为 base64\(data.count > limit ? "（已截断）" : "")]\n" + Data(d).base64EncodedString()
    }

    public static func isText(_ d: Data, contentType ct: String) -> Bool {
        if ct.hasPrefix("text/") || ct.contains("json") || ct.contains("xml") || ct.contains("javascript")
            || ct.contains("x-www-form-urlencoded") || ct.contains("mpegurl") || ct.contains("graphql") || ct.contains("csv") {
            return true
        }
        if ct.hasPrefix("image/") && !ct.contains("svg") { return false }
        if ct.hasPrefix("video/") || ct.hasPrefix("audio/") || ct.contains("octet-stream") || ct.contains("font")
            || ct.contains("protobuf") || ct.contains("zip") || ct.contains("pdf") { return false }
        // 看前 4KB 里有没有控制字符
        let sample = d.prefix(4096)
        var bad = 0
        for b in sample where b < 9 || (b > 13 && b < 32) { bad += 1 }
        if bad > sample.count / 50 { return false }
        return String(data: Data(sample), encoding: .utf8) != nil || String(data: Data(sample.dropLast(3)), encoding: .utf8) != nil
    }
}

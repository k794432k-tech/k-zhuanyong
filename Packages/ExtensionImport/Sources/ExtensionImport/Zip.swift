import Foundation
import CEZlib

enum ExtError: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? { if case .invalid(let s) = self { return s }; return nil }
}

/// 解 .crx / .zip（扩展就是一个 zip；.crx 在前面多了一段头）
enum CRXZip {
    /// 去掉 CRX 头，返回里面的 zip 数据
    static func stripCRX(_ d: Data) -> Data {
        guard d.count > 16 else { return d }
        // "Cr24"
        guard d[d.startIndex] == 0x43, d[d.startIndex + 1] == 0x72, d[d.startIndex + 2] == 0x32, d[d.startIndex + 3] == 0x34 else {
            return d
        }
        let version = u32le(d, 4)
        if version == 2 {
            let pubkeyLen = Int(u32le(d, 8))
            let sigLen = Int(u32le(d, 12))
            let start = 16 + pubkeyLen + sigLen
            return start <= d.count ? Data(d[(d.startIndex + start)...]) : d
        } else {
            // CRX3：4(magic)+4(version)+4(headerLen)+header
            let headerLen = Int(u32le(d, 8))
            let start = 12 + headerLen
            return start <= d.count ? Data(d[(d.startIndex + start)...]) : d
        }
    }

    static func u32le(_ d: Data, _ o: Int) -> UInt32 {
        let s = d.startIndex + o
        return UInt32(d[s]) | UInt32(d[s + 1]) << 8 | UInt32(d[s + 2]) << 16 | UInt32(d[s + 3]) << 24
    }
    static func u16le(_ d: Data, _ o: Int) -> Int { Int(d[d.startIndex + o]) | Int(d[d.startIndex + o + 1]) << 8 }

    /// 读 zip 里所有文件 → [路径: 内容]
    static func unzip(_ input: Data) throws -> [String: Data] {
        let d = stripCRX(input)
        guard d.count >= 22 else { throw ExtError.invalid("文件太小，不是有效的扩展包") }
        var eocd = -1
        var i = d.count - 22
        let stop = max(0, d.count - 22 - 65535)
        while i >= stop {
            if u32le(d, i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ExtError.invalid("不是有效的 zip/crx（找不到目录结尾）") }
        let count = u16le(d, eocd + 10)
        var p = Int(u32le(d, eocd + 16))
        var out: [String: Data] = [:]
        for _ in 0..<count {
            guard p + 46 <= d.count, u32le(d, p) == 0x02014b50 else { break }
            let method = u16le(d, p + 10)
            let flags = u16le(d, p + 8)
            let csize = Int(u32le(d, p + 20))
            let nlen = u16le(d, p + 28), elen = u16le(d, p + 30), clen = u16le(d, p + 32)
            let local = Int(u32le(d, p + 42))
            let nameData = Data(d[(d.startIndex + p + 46)..<(d.startIndex + p + 46 + nlen)])
            let name = String(decoding: nameData, as: UTF8.self)
            p += 46 + nlen + elen + clen
            if flags & 1 != 0 { continue } // 加密的跳过
            guard local + 30 <= d.count, u32le(d, local) == 0x04034b50 else { continue }
            let start = local + 30 + u16le(d, local + 26) + u16le(d, local + 28)
            guard start + csize <= d.count else { continue }
            let raw = Data(d[(d.startIndex + start)..<(d.startIndex + start + csize)])
            if name.hasSuffix("/") { continue }
            if method == 0 { out[name] = raw }
            else if method == 8, let x = inflateRaw(raw) { out[name] = x }
        }
        if out.isEmpty { throw ExtError.invalid("扩展包是空的") }
        return out
    }

    static func inflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var out = Data()
        let chunk = 65536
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
                    status = inflate(&stream, Z_NO_FLUSH)
                    let n = chunk - Int(stream.avail_out)
                    if n > 0 { out.append(o.baseAddress!, count: n) }
                }
            } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
        }
        return (status == Z_STREAM_END || !out.isEmpty) ? out : nil
    }
}

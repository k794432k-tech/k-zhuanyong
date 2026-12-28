import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: - HAR（Chrome / Safari / Firefox 开发者工具、Charles、Proxyman、Fiddler、HTTP Catcher、Stream 等都能导出）

enum HARImporter {
    static func parse(_ root: [String: Any]) throws -> ImportResult {
        guard let log = root["log"] as? [String: Any], let entries = log["entries"] as? [[String: Any]] else {
            throw PacketImportError.invalid("HAR 文件格式不对：找不到 log.entries")
        }
        var warnings: [String] = []
        var packets: [ImportedPacket] = []
        for e in entries {
            var p = ImportedPacket()
            let req = e["request"] as? [String: Any] ?? [:]
            let res = e["response"] as? [String: Any] ?? [:]
            p.method = (req["method"] as? String ?? "GET").uppercased()
            p.url = req["url"] as? String ?? ""
            p.httpVersion = req["httpVersion"] as? String ?? "HTTP/1.1"
            p.reqHeaders = headers(req["headers"])
            if let post = req["postData"] as? [String: Any] {
                if let t = post["text"] as? String {
                    if (post["encoding"] as? String)?.lowercased() == "base64", let d = decodeBase64(t) { p.reqBody = d }
                    else { p.reqBody = Data(t.utf8) }
                } else if let params = post["params"] as? [[String: Any]] {
                    let s = params.map { "\($0["name"] as? String ?? "")=\($0["value"] as? String ?? ($0["fileName"] as? String ?? ""))" }.joined(separator: "&")
                    p.reqBody = Data(s.utf8)
                }
            }
            p.status = number(res["status"]) ?? 0
            p.statusText = res["statusText"] as? String ?? ""
            p.resHeaders = headers(res["headers"])
            if let c = res["content"] as? [String: Any] {
                p.mime = (c["mimeType"] as? String ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if let t = c["text"] as? String {
                    if (c["encoding"] as? String)?.lowercased() == "base64" {
                        if let d = decodeBase64(t) {
                            p.resBody = d
                            // 有的工具把压缩过的原始数据直接存进来
                            if let enc = p.header("content-encoding", response: true), looksCompressed(d) {
                                let (dec, n) = BodyDecoder.decode(d, encoding: enc)
                                if n == nil { p.resBody = dec }
                            }
                        }
                    } else {
                        p.resBody = Data(t.utf8)
                    }
                }
                p.resWireSize = number(c["size"])
                if (c["comment"] as? String)?.isEmpty == false { p.note = c["comment"] as? String }
            }
            if p.mime.isEmpty, let ct = p.header("content-type", response: true) {
                p.mime = ct.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            }
            p.start = Dates.parse(e["startedDateTime"] as? String)
            if let t = double(e["time"]), t >= 0 { p.duration = Int(t.rounded()) }
            p.resourceType = (e["_resourceType"] as? String)?.lowercased()
            if let err = res["_error"] as? String, !err.isEmpty { p.error = err }
            else if p.status == 0, let err = (e["_error"] as? String), !err.isEmpty { p.error = err }
            if let ip = e["serverIPAddress"] as? String { p.server = ip }
            if let ws = e["_webSocketMessages"] as? [[String: Any]] {
                p.ws = ws.map { m in
                    let type = m["type"] as? String ?? "receive"
                    var data = m["data"] as? String ?? ""
                    if number(m["opcode"]) == 2 { data = "[二进制] " + data }
                    let t = double(m["time"]).map { Date(timeIntervalSince1970: $0 > 1e11 ? $0 / 1000 : $0) }
                    return PacketWSMessage(dir: type == "send" ? "out" : "in", data: data, time: t)
                }
                if p.resourceType == nil { p.resourceType = "websocket" }
            }
            packets.append(p)
        }
        if packets.isEmpty { throw PacketImportError.empty("HAR 文件里没有请求") }
        let creator = (log["creator"] as? [String: Any])?["name"] as? String
        if packets.contains(where: { $0.resBody == nil && $0.status > 0 }) {
            warnings.append("部分请求没有保存响应内容（导出 HAR 时选择「包含内容 / with content」可以保存完整内容）")
        }
        return ImportResult(format: "HAR" + (creator.map { "（\($0)）" } ?? ""), packets: packets, warnings: warnings)
    }

    static func looksCompressed(_ d: Data) -> Bool {
        guard d.count >= 2 else { return false }
        let a = d[d.startIndex], b = d[d.startIndex + 1]
        return (a == 0x1f && b == 0x8b) || (a == 0x78 && [0x01, 0x5e, 0x9c, 0xda].contains(b))
    }

    static func headers(_ v: Any?) -> [PacketHeader] {
        (v as? [[String: Any]] ?? []).compactMap { h in
            guard let n = h["name"] as? String else { return nil }
            return PacketHeader(n, h["value"] as? String ?? "\(h["value"] ?? "")")
        }
    }

    static func number(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func double(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }
}

// MARK: - Charles JSON 会话（.chlsj）

enum CharlesImporter {
    static func parse(_ arr: [[String: Any]]) throws -> ImportResult {
        var packets: [ImportedPacket] = []
        for t in arr {
            var p = ImportedPacket()
            p.method = (t["method"] as? String ?? "GET").uppercased()
            let scheme = t["scheme"] as? String ?? "http"
            let host = t["host"] as? String ?? ""
            let port = HARImporter.number(t["actualPort"]) ?? HARImporter.number(t["port"])
            var url = "\(scheme)://\(host)"
            if let port, !(scheme == "http" && port == 80), !(scheme == "https" && port == 443), port > 0 { url += ":\(port)" }
            url += t["path"] as? String ?? "/"
            if let q = t["query"] as? String, !q.isEmpty { url += "?" + q }
            p.url = url
            p.httpVersion = t["protocolVersion"] as? String ?? "HTTP/1.1"
            if let req = t["request"] as? [String: Any] {
                p.reqHeaders = headers(req["header"])
                p.reqBody = body(req["body"], encoding: req["contentEncoding"] as? String)
            }
            if let res = t["response"] as? [String: Any] {
                p.status = HARImporter.number(res["status"]) ?? 0
                p.resHeaders = headers(res["header"])
                if let first = (res["header"] as? [String: Any])?["firstLine"] as? String {
                    let parts = first.split(separator: " ", maxSplits: 2)
                    if parts.count > 2 { p.statusText = String(parts[2]) }
                }
                p.mime = res["mimeType"] as? String ?? ""
                p.resBody = body(res["body"], encoding: res["contentEncoding"] as? String)
                p.resWireSize = HARImporter.number((res["sizes"] as? [String: Any])?["body"])
            }
            if let times = t["times"] as? [String: Any] {
                p.start = Dates.parse(times["start"] as? String) ?? Dates.parse(times["requestBegin"] as? String)
            }
            if let dur = t["durations"] as? [String: Any], let total = HARImporter.number(dur["total"]) { p.duration = total }
            if let s = t["status"] as? String, s != "COMPLETE" {
                p.error = (t["errorMessage"] as? String) ?? "Charles 状态：\(s)"
            }
            if t["webSocket"] as? Bool == true { p.resourceType = "websocket" }
            if let ws = t["webSocketMessages"] as? [[String: Any]] ?? (t["webSocket"] as? [String: Any])?["messages"] as? [[String: Any]] {
                p.ws = ws.map { m in
                    let out = (m["type"] as? String ?? "").lowercased().contains("send") || (m["direction"] as? String ?? "").lowercased().contains("out")
                    return PacketWSMessage(dir: out ? "out" : "in", data: m["text"] as? String ?? m["data"] as? String ?? "",
                                           time: Dates.parse(m["time"] as? String))
                }
            }
            p.client = t["clientAddress"] as? String
            p.server = t["remoteAddress"] as? String
            if t["tunnel"] as? Bool == true && p.method == "CONNECT" {
                p.note = "SSL 隧道（Charles 没有开启这个域名的 SSL 代理，所以看不到内容）"
            }
            packets.append(p)
        }
        if packets.isEmpty { throw PacketImportError.empty("Charles 会话里没有请求") }
        return ImportResult(format: "Charles 会话", packets: packets)
    }

    static func headers(_ v: Any?) -> [PacketHeader] {
        guard let h = v as? [String: Any] else { return [] }
        return HARImporter.headers(h["headers"])
    }

    static func body(_ v: Any?, encoding: String?) -> Data? {
        guard let b = v as? [String: Any] else { return nil }
        var data: Data?
        if let t = b["text"] as? String {
            if b["encoded"] as? Bool == true || (b["encoding"] as? String)?.lowercased() == "base64" { data = decodeBase64(t) }
            else { data = Data(t.utf8) }
        } else if let t = b["encoded"] as? String {
            data = decodeBase64(t)
        }
        if let d = data, b["decoded"] as? Bool != true, HARImporter.looksCompressed(d) {
            let (dec, n) = BodyDecoder.decode(d, encoding: encoding)
            if n == nil { data = dec }
        }
        return data?.isEmpty == true ? nil : data
    }
}

// MARK: - Burp Suite（Proxy History / Target 里「Save items」导出的 XML）

final class BurpImporter: NSObject, XMLParserDelegate {
    private var items: [[String: String]] = []
    private var cur: [String: String]?
    private var attrs: [String: [String: String]] = [:]
    private var text = ""
    private var path: [String] = []

    static func parse(_ d: Data) throws -> ImportResult {
        let me = BurpImporter()
        let parser = XMLParser(data: d)
        parser.delegate = me
        guard parser.parse() || !me.items.isEmpty else {
            throw PacketImportError.invalid("Burp XML 解析失败：\(parser.parserError?.localizedDescription ?? "")")
        }
        var packets: [ImportedPacket] = []
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "EEE MMM dd HH:mm:ss zzz yyyy"
        for it in me.items {
            var p = ImportedPacket()
            let url = it["url"] ?? ""
            let scheme = it["protocol"] ?? (url.hasPrefix("https") ? "https" : "http")
            let port = Int(it["port"] ?? "")
            let host = it["host"]
            if let raw = it["request"], let data = (it["request.base64"] == "true" ? decodeBase64(raw) : Data(raw.utf8) as Data?),
               let m = HTTPParse.single(data) {
                HTTPParse.fill(&p, request: m.0, body: m.1, scheme: scheme, host: host, port: port)
            } else {
                p.method = it["method"] ?? "GET"
            }
            if !url.isEmpty { p.url = url }
            if let raw = it["response"], !raw.isEmpty, let data = (it["response.base64"] == "true" ? decodeBase64(raw) : Data(raw.utf8) as Data?),
               let m = HTTPParse.single(data) {
                HTTPParse.fill(&p, response: m.0, body: m.1, wireSize: Int(it["responselength"] ?? ""))
                if let note = m.2 { p.note = note }
            } else {
                p.status = Int(it["status"] ?? "") ?? 0
                if p.status == 0 { p.error = "没有响应" }
            }
            p.start = it["time"].flatMap { fmt.date(from: $0) }
            if let c = it["comment"], !c.isEmpty { p.note = [p.note, "备注：" + c].compactMap { $0 }.joined(separator: "；") }
            p.server = it["host.ip"]
            packets.append(p)
        }
        if packets.isEmpty { throw PacketImportError.empty("Burp 文件里没有请求") }
        return ImportResult(format: "Burp Suite", packets: packets)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        path.append(name)
        text = ""
        if name == "item" && path.count == 2 { cur = [:] }
        if cur != nil {
            for (k, v) in attributes { cur?["\(name).\(k)"] = v }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "item" && path.count == 2, let c = cur {
            items.append(c)
            cur = nil
        } else if cur != nil && path.count == 3 {
            cur?[name] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        path.removeLast()
        text = ""
    }
}

// MARK: - Fiddler（.saz 就是 zip，里面 raw/N_c.txt 请求、N_s.txt 响应、N_m.xml 时间）

enum SAZImporter {
    static func parse(_ d: Data) throws -> ImportResult {
        let files = try ZipReader.read(d)
        var sessions: [Int: (c: Data?, s: Data?, m: Data?)] = [:]
        for (name, data) in files {
            let n = name.replacingOccurrences(of: "\\", with: "/")
            guard n.lowercased().hasPrefix("raw/") else { continue }
            let file = String(n.dropFirst(4))
            guard let us = file.firstIndex(of: "_"), let id = Int(file[..<us]) else { continue }
            let kind = file[file.index(after: us)...].lowercased()
            var s = sessions[id] ?? (nil, nil, nil)
            if kind == "c.txt" { s.c = data } else if kind == "s.txt" { s.s = data } else if kind == "m.xml" { s.m = data }
            sessions[id] = s
        }
        guard !sessions.isEmpty else { throw PacketImportError.invalid("不是 Fiddler 的 .saz 文件（找不到 raw/ 目录）") }
        var packets: [ImportedPacket] = []
        for id in sessions.keys.sorted() {
            let s = sessions[id]!
            var p = ImportedPacket()
            guard let c = s.c, let req = HTTPParse.single(c) else { continue }
            let meta = s.m.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let https = meta.lowercased().contains("https-") || meta.contains(":443\"")
            HTTPParse.fill(&p, request: req.0, body: req.1, scheme: https ? "https" : "http")
            if let r = s.s, !r.isEmpty, let res = HTTPParse.single(r) {
                HTTPParse.fill(&p, response: res.0, body: res.1)
                p.note = res.2
            } else {
                p.error = "没有响应"
            }
            if let m = s.m {
                let x = String(decoding: m, as: UTF8.self)
                let begin = attr(x, "ClientBeginRequest") ?? attr(x, "ClientConnected")
                p.start = Dates.parse(begin)
                if let end = Dates.parse(attr(x, "ClientDoneResponse")), let st = p.start {
                    p.duration = max(0, Int(end.timeIntervalSince(st) * 1000))
                }
            }
            if p.method == "CONNECT" { p.note = [p.note, "HTTPS 隧道（CONNECT）"].compactMap { $0 }.joined(separator: "；") }
            packets.append(p)
        }
        if packets.isEmpty { throw PacketImportError.empty("SAZ 里没有可解析的会话") }
        return ImportResult(format: "Fiddler 会话", packets: packets)
    }

    static func attr(_ x: String, _ name: String) -> String? {
        guard let r = x.range(of: name + "=\"") else { return nil }
        guard let e = x[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(x[r.upperBound..<e])
    }
}

enum ZipReader {
    /// 读 zip 里所有文件（只支持不压缩和 deflate，够用了）
    static func read(_ d: Data) throws -> [(String, Data)] {
        guard d.count >= 22 else { throw PacketImportError.invalid("zip 文件太小") }
        var eocd = -1
        var i = d.count - 22
        let stop = max(0, d.count - 22 - 65535)
        while i >= stop {
            if d.u32le(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw PacketImportError.invalid("不是有效的 zip 文件") }
        let count = d.u16le(eocd + 10)
        var p = Int(d.u32le(eocd + 16))
        var out: [(String, Data)] = []
        for _ in 0..<count {
            guard p + 46 <= d.count, d.u32le(p) == 0x02014b50 else { break }
            let method = d.u16le(p + 10)
            let flags = d.u16le(p + 8)
            let csize = Int(d.u32le(p + 20))
            let nlen = d.u16le(p + 28), elen = d.u16le(p + 30), clen = d.u16le(p + 32)
            let local = Int(d.u32le(p + 42))
            let name = String(decoding: d.sub(p + 46, nlen), as: UTF8.self)
            p += 46 + nlen + elen + clen
            if flags & 1 != 0 { throw PacketImportError.invalid("这个文件有密码保护，请在 Fiddler 里不加密重新保存") }
            guard local + 30 <= d.count, d.u32le(local) == 0x04034b50 else { continue }
            let start = local + 30 + d.u16le(local + 26) + d.u16le(local + 28)
            guard start + csize <= d.count else { continue }
            let raw = d.sub(start, csize)
            if method == 0 { out.append((name, raw)) }
            else if method == 8, let x = BodyDecoder.inflate(raw, windowBits: -15) { out.append((name, x)) }
        }
        return out
    }
}

// MARK: - 粘贴的原始 HTTP 报文（Burp Repeater、浏览器开发者工具里复制的）

enum RawHTTPImporter {
    static func parse(_ text: String) throws -> ImportResult {
        // 统一换行，按报文起始行切开
        let norm = text.replacingOccurrences(of: "\r\n", with: "\n")
        var blocks: [String] = []
        var cur: [String] = []
        let lines = norm.components(separatedBy: "\n")
        for (idx, l) in lines.enumerated() {
            let prevBlank = idx == 0 || lines[idx - 1].trimmingCharacters(in: .whitespaces).isEmpty || cur.isEmpty
            if isStartLine(l) && prevBlank && !cur.joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(cur.joined(separator: "\n"))
                cur = []
            }
            cur.append(l)
        }
        if !cur.isEmpty { blocks.append(cur.joined(separator: "\n")) }

        var packets: [ImportedPacket] = []
        for b in blocks {
            let trimmed = b.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var body = trimmed
            // 正文按 \n 原样保留；头部用 \r\n
            if let r = trimmed.range(of: "\n\n") {
                body = trimmed[..<r.lowerBound].replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n" + trimmed[r.upperBound...]
            } else {
                body = trimmed.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n"
            }
            guard let m = HTTPParse.single(Data(body.utf8)) else { continue }
            let (h, data, note) = m
            if h.isRequest {
                var p = ImportedPacket()
                HTTPParse.fill(&p, request: h, body: data, scheme: "https")
                packets.append(p)
            } else if !packets.isEmpty && packets[packets.count - 1].status == 0 {
                HTTPParse.fill(&packets[packets.count - 1], response: h, body: data)
                if let note { packets[packets.count - 1].note = note }
            } else {
                var p = ImportedPacket()
                p.method = "?"
                p.url = "（只有响应）"
                HTTPParse.fill(&p, response: h, body: data)
                packets.append(p)
            }
        }
        if packets.isEmpty { throw PacketImportError.unknownFormat("没认出来格式") }
        return ImportResult(format: "原始 HTTP 报文", packets: packets,
                            warnings: ["粘贴的报文按 https 处理；如果是 http，请用重放里的「编辑」改网址"])
    }

    static func isStartLine(_ l: String) -> Bool {
        if l.hasPrefix("HTTP/") { return true }
        guard let sp = l.firstIndex(of: " ") else { return false }
        return HTTPParse.methods.contains(String(l[..<sp])) && l.contains(" HTTP/")
    }
}

// MARK: - cURL 命令（浏览器开发者工具「复制为 cURL (bash)」）

enum CurlImporter {
    static func parse(_ text: String) throws -> ImportResult {
        // 去掉续行，按 curl 开头切成多条命令
        let joined = text.replacingOccurrences(of: "\\\r\n", with: " ").replacingOccurrences(of: "\\\n", with: " ")
            .replacingOccurrences(of: "^\r\n", with: " ").replacingOccurrences(of: "^\n", with: " ")
        var cmds: [String] = []
        var cur = ""
        for line in joined.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("curl ") || t == "curl" {
                if !cur.isEmpty { cmds.append(cur) }
                cur = t
            } else if !t.isEmpty {
                cur += cur.isEmpty ? t : " " + t
            }
        }
        if !cur.isEmpty { cmds.append(cur) }
        var packets: [ImportedPacket] = []
        var warnings: [String] = []
        for c in cmds {
            let words = shellWords(c)
            guard words.first == "curl" else { continue }
            var p = ImportedPacket()
            var method: String?
            var data: [String] = []
            var getMode = false
            var i = 1
            func next() -> String? { i += 1; return i < words.count ? words[i] : nil }
            while i < words.count {
                let w = words[i]
                switch w {
                case "-X", "--request": method = next()
                case "-H", "--header":
                    if let h = next(), let c = h.firstIndex(of: ":") {
                        let v = h[h.index(after: c)...].trimmingCharacters(in: .whitespaces)
                        p.reqHeaders.append(PacketHeader(String(h[..<c]).trimmingCharacters(in: .whitespaces), v))
                    }
                case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii", "--data-urlencode":
                    if let v = next() {
                        if v.hasPrefix("@") && w != "--data-raw" { warnings.append("请求体引用了文件 \(v)，无法导入") }
                        data.append(v)
                    }
                case "--json":
                    if let v = next() {
                        data.append(v)
                        p.reqHeaders.append(PacketHeader("Content-Type", "application/json"))
                        p.reqHeaders.append(PacketHeader("Accept", "application/json"))
                    }
                case "-F", "--form", "--form-string":
                    if let v = next() { data.append(v); warnings.append("multipart 表单（-F）按文本导入") }
                case "-b", "--cookie": if let v = next() { p.reqHeaders.append(PacketHeader("Cookie", v)) }
                case "-A", "--user-agent": if let v = next() { p.reqHeaders.append(PacketHeader("User-Agent", v)) }
                case "-e", "--referer": if let v = next() { p.reqHeaders.append(PacketHeader("Referer", v)) }
                case "-u", "--user":
                    if let v = next() { p.reqHeaders.append(PacketHeader("Authorization", "Basic " + Data(v.utf8).base64EncodedString())) }
                case "--url": if let v = next() { p.url = v }
                case "-I", "--head": method = "HEAD"
                case "-G", "--get": getMode = true
                case "-o", "--output", "-x", "--proxy", "-m", "--max-time", "--connect-timeout", "-w", "--write-out",
                     "--resolve", "-E", "--cert", "--key", "--cacert", "-r", "--range", "--retry", "-T", "--upload-file",
                     "--limit-rate", "-c", "--cookie-jar", "--interface", "-K", "--config", "--max-redirs", "--proxy-user", "-U":
                    _ = next()
                default:
                    if !w.hasPrefix("-") && p.url.isEmpty { p.url = w }
                    else if w.hasPrefix("-d") && w.count > 2 { data.append(String(w.dropFirst(2))) }
                    else if w.hasPrefix("-X") && w.count > 2 { method = String(w.dropFirst(2)) }
                    else if w.hasPrefix("-H") && w.count > 2, let c = w.firstIndex(of: ":") {
                        p.reqHeaders.append(PacketHeader(String(w[w.index(w.startIndex, offsetBy: 2)..<c]),
                                                         w[w.index(after: c)...].trimmingCharacters(in: .whitespaces)))
                    }
                }
                i += 1
            }
            guard !p.url.isEmpty else { continue }
            if !p.url.contains("://") { p.url = "http://" + p.url }
            let body = data.joined(separator: "&")
            if getMode && !body.isEmpty {
                p.url += (p.url.contains("?") ? "&" : "?") + body
            } else if !body.isEmpty {
                p.reqBody = Data(body.utf8)
                if !p.reqHeaders.contains(where: { $0.name.lowercased() == "content-type" }) {
                    p.reqHeaders.append(PacketHeader("Content-Type", "application/x-www-form-urlencoded"))
                }
            }
            p.method = (method ?? (p.reqBody != nil ? "POST" : "GET")).uppercased()
            p.note = "从 cURL 命令导入（只有请求，可以用「重放」发送）"
            packets.append(p)
        }
        if packets.isEmpty { throw PacketImportError.unknownFormat("没认出来格式") }
        return ImportResult(format: "cURL 命令", packets: packets, warnings: Array(Set(warnings)))
    }

    /// 按 bash 规则拆词：'...'、"..."、$'...'、反斜杠转义
    static func shellWords(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var has = false
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == " " || c == "\t" || c == "\n" || c == "\r" {
                if has { out.append(cur); cur = ""; has = false }
                i += 1
                continue
            }
            has = true
            if c == "$" && i + 1 < chars.count && chars[i + 1] == "'" {
                i += 2
                while i < chars.count && chars[i] != "'" {
                    if chars[i] == "\\" && i + 1 < chars.count {
                        i += 1
                        switch chars[i] {
                        case "n": cur.append("\n")
                        case "t": cur.append("\t")
                        case "r": cur.append("\r")
                        case "0": cur.append("\0")
                        case "x":
                            var hex = ""
                            while hex.count < 2, i + 1 < chars.count, chars[i + 1].isHexDigit { i += 1; hex.append(chars[i]) }
                            if let v = UInt8(hex, radix: 16) { cur.unicodeScalars.append(Unicode.Scalar(v)) }
                        case "u", "U":
                            let maxLen = chars[i] == "u" ? 4 : 8
                            var hex = ""
                            while hex.count < maxLen, i + 1 < chars.count, chars[i + 1].isHexDigit { i += 1; hex.append(chars[i]) }
                            if let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) { cur.unicodeScalars.append(sc) }
                        default: cur.append(chars[i])
                        }
                    } else {
                        cur.append(chars[i])
                    }
                    i += 1
                }
                i += 1
            } else if c == "'" {
                i += 1
                while i < chars.count && chars[i] != "'" { cur.append(chars[i]); i += 1 }
                i += 1
            } else if c == "\"" {
                i += 1
                while i < chars.count && chars[i] != "\"" {
                    if chars[i] == "\\" && i + 1 < chars.count && "\"\\$`".contains(chars[i + 1]) { i += 1 }
                    cur.append(chars[i])
                    i += 1
                }
                i += 1
            } else if c == "\\" && i + 1 < chars.count {
                cur.append(chars[i + 1])
                i += 2
            } else {
                cur.append(c)
                i += 1
            }
        }
        if has { out.append(cur) }
        return out
    }
}

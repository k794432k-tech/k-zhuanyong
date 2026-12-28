import Foundation

/// 解析 pcap / pcapng（Wireshark、tcpdump、Stream、HTTP Catcher 等导出），重组 TCP 流，提取 HTTP/1.x 请求和响应
enum PcapImporter {
    struct Frame {
        var time: Date
        var linkType: Int
        var data: Data
    }

    struct Endpoint: Hashable {
        var ip: String
        var port: Int
        var text: String { ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)" }
    }

    struct Segment {
        var seq: UInt32
        var data: Data
        var time: Date
    }

    final class Flow {
        var a: Endpoint
        var b: Endpoint
        /// SYN 的发起方就是客户端
        var client: Endpoint?
        var segs: [Endpoint: [Segment]] = [:]
        var isn: [Endpoint: UInt32] = [:]
        var firstTime: Date
        var order: Int
        init(a: Endpoint, b: Endpoint, time: Date, order: Int) { self.a = a; self.b = b; firstTime = time; self.order = order }
    }

    static func isPcap(_ d: Data) -> Bool {
        guard d.count >= 24 else { return false }
        let m = d.u32be(0)
        return m == 0xa1b2c3d4 || m == 0xd4c3b2a1 || m == 0xa1b23c4d || m == 0x4d3cb2a1 || m == 0x0a0d0d0a
    }

    static func parse(_ d: Data) throws -> ImportResult {
        let frames = d.u32be(0) == 0x0a0d0d0a ? try readPcapNG(d) : try readPcap(d)
        guard !frames.isEmpty else { throw PacketImportError.empty("抓包文件里没有数据包") }

        var flows: [String: Flow] = [:]
        var flowOrder = 0
        var nonTCP = 0
        var unsupportedLink = Set<Int>()

        for f in frames {
            guard let ip = linkPayload(f.data, linkType: f.linkType) else {
                if !knownLink(f.linkType) { unsupportedLink.insert(f.linkType) }
                continue
            }
            guard let t = parseIP(ip) else { nonTCP += 1; continue }
            let (src, dst, tcp) = t
            guard tcp.count >= 20 else { continue }
            let off = Int(tcp[tcp.startIndex + 12] >> 4) * 4
            guard off >= 20, off <= tcp.count else { continue }
            let flags = tcp[tcp.startIndex + 13]
            let syn = flags & 0x02 != 0, ack = flags & 0x10 != 0
            let seq = tcp.u32be(4)
            let payload = tcp.sub(off, tcp.count - off)

            let key = [src.text, dst.text].sorted().joined(separator: "|")
            var flow = flows[key]
            // 同一对端口重新握手（端口复用）就当新连接
            if let fl = flow, syn, !ack, fl.client != nil, !(fl.segs.values.allSatisfy { $0.isEmpty }) {
                flows[key + "#\(flowOrder)"] = fl
                flow = nil
            }
            if flow == nil {
                flowOrder += 1
                flow = Flow(a: src, b: dst, time: f.time, order: flowOrder)
                flows[key] = flow
            }
            let fl = flow!
            if syn {
                fl.isn[src] = seq &+ 1
                if !ack { fl.client = src }
                else if fl.client == nil { fl.client = dst }
            }
            if !payload.isEmpty {
                if fl.isn[src] == nil { fl.isn[src] = seq }
                fl.segs[src, default: []].append(Segment(seq: seq, data: payload, time: f.time))
            }
        }

        var packets: [(Date, Int, ImportedPacket)] = []
        var tlsFlows = 0, otherFlows = 0, h2Flows = 0
        for fl in flows.values {
            // 确定客户端
            var client = fl.client
            if client == nil {
                for ep in [fl.a, fl.b] {
                    if let s = fl.segs[ep]?.min(by: { rel($0.seq, fl.isn[ep]!) < rel($1.seq, fl.isn[ep]!) }),
                       HTTPParse.looksLikeRequest(s.data) { client = ep }
                }
            }
            let c: Endpoint = client ?? (fl.a.port > fl.b.port ? fl.a : fl.b)
            let s = c == fl.a ? fl.b : fl.a
            let up = assemble(fl.segs[c] ?? [], isn: fl.isn[c])
            let down = assemble(fl.segs[s] ?? [], isn: fl.isn[s])
            if up.data.isEmpty && down.data.isEmpty { continue }
            if up.data.count >= 3 && up.data[0] == 0x16 && up.data[1] == 0x03 { tlsFlows += 1; continue }
            if up.data.range(of: Array("PRI * HTTP/2.0".utf8)) == 0 { h2Flows += 1; continue }
            guard HTTPParse.looksLikeRequest(up.data) else { otherFlows += 1; continue }
            for p in http(up: up, down: down, client: c, server: s) {
                packets.append((p.start ?? fl.firstTime, fl.order, p))
            }
        }
        packets.sort { ($0.0, $0.1) < ($1.0, $1.1) }

        var warnings: [String] = []
        if tlsFlows > 0 { warnings.append("\(tlsFlows) 个 HTTPS（TLS 加密）连接无法解析：pcap 里是加密数据，需要用带解密的抓包工具导出 HAR") }
        if h2Flows > 0 { warnings.append("\(h2Flows) 个明文 HTTP/2 连接暂不支持") }
        if otherFlows > 0 { warnings.append("\(otherFlows) 个非 HTTP 的 TCP 连接已跳过") }
        if !unsupportedLink.isEmpty { warnings.append("不支持的链路类型：\(unsupportedLink.sorted().map(String.init).joined(separator: "、"))") }
        if packets.isEmpty {
            throw PacketImportError.empty("没有找到明文 HTTP 请求。" + warnings.joined(separator: "；"))
        }
        return ImportResult(format: d.u32be(0) == 0x0a0d0d0a ? "pcapng" : "pcap", packets: packets.map(\.2), warnings: warnings)
    }

    static func rel(_ seq: UInt32, _ isn: UInt32) -> Int64 { Int64(Int32(bitPattern: seq &- isn)) }

    struct Stream {
        var data = Data()
        /// (流里的位置, 时间)
        var marks: [(Int, Date)] = []
        var gaps = 0

        func time(at offset: Int) -> Date? {
            var lo = 0, hi = marks.count - 1, best: Date?
            while lo <= hi {
                let m = (lo + hi) / 2
                if marks[m].0 <= offset { best = marks[m].1; lo = m + 1 } else { hi = m - 1 }
            }
            return best ?? marks.first?.1
        }
    }

    /// 按序号重组，去掉重传，遇到缺包就跳过
    static func assemble(_ segs: [Segment], isn: UInt32?) -> Stream {
        var st = Stream()
        guard !segs.isEmpty else { return st }
        let base = isn ?? segs[0].seq
        let sorted = segs.enumerated().sorted { l, r in
            let a = rel(l.element.seq, base), b = rel(r.element.seq, base)
            return a == b ? l.offset < r.offset : a < b
        }.map(\.element)
        var next: Int64 = rel(sorted[0].seq, base)
        for s in sorted {
            let start = rel(s.seq, base)
            let end = start + Int64(s.data.count)
            if end <= next { continue }
            if start > next { st.gaps += 1; next = start }
            let skip = Int(next - start)
            st.marks.append((st.data.count, s.time))
            st.data.append(s.data.sub(skip, s.data.count - skip))
            next = end
        }
        return st
    }

    /// 从两个方向的字节流里切出一个个 HTTP 请求和响应，一一配对
    static func http(up: Stream, down: Stream, client: Endpoint, server: Endpoint) -> [ImportedPacket] {
        struct Req { var head: HTTPHead; var body: Data; var start: Int; var end: Int }
        var reqs: [Req] = []
        var i = 0
        let u = up.data
        while i < u.count {
            guard HTTPParse.looksLikeRequest(u, at: i), let h = HTTPParse.head(u, at: i) else { break }
            var j = i + h.length
            var body = Data()
            if h.chunked {
                let r = BodyDecoder.dechunk(u, from: j)
                body = r.body
                j += r.consumed
            } else if let cl = h.contentLength {
                let n = min(cl, u.count - j)
                body = u.sub(j, n)
                j += n
            }
            reqs.append(Req(head: h, body: body, start: i, end: j))
            i = j
            if h.header("upgrade")?.lowercased() == "websocket" { break }
        }
        let wsUpgradeIndex = reqs.lastIndex { $0.head.header("upgrade")?.lowercased() == "websocket" }

        var out: [ImportedPacket] = []
        let d = down.data
        var k = 0
        var wsStart: (up: Int, down: Int)?
        let scheme = server.port == 443 ? "https" : "http"
        let hostFallback = server.text
        for (n, r) in reqs.enumerated() {
            var p = ImportedPacket()
            HTTPParse.fill(&p, request: r.head, body: r.body, scheme: scheme, host: hostFallback, port: nil)
            let (rb, rnote) = BodyDecoder.decode(r.body, encoding: r.head.header("content-encoding"))
            p.reqBody = rb.isEmpty ? nil : rb
            p.start = up.time(at: r.start)
            p.client = client.text
            p.server = server.text
            var notes: [String] = []
            if let rn = rnote { notes.append("请求体：" + rn) }

            // 找对应的响应（跳过 1xx，101 除外）
            var resHead: HTTPHead?
            var resStart = 0
            while k < d.count, HTTPParse.looksLikeResponse(d, at: k), let h = HTTPParse.head(d, at: k) {
                resStart = k
                k += h.length
                if h.status >= 100 && h.status < 200 && h.status != 101 { continue }
                resHead = h
                break
            }
            if let h = resHead {
                var body = Data()
                var complete = true
                let noBody = r.head.method == "HEAD" || h.status == 204 || h.status == 304 || h.status == 101 || r.head.method == "CONNECT" && h.status / 100 == 2
                if noBody {
                } else if h.chunked {
                    let c = BodyDecoder.dechunk(d, from: k)
                    body = c.body
                    k += c.consumed
                    complete = c.complete
                } else if let cl = h.contentLength {
                    let len = min(cl, d.count - k)
                    complete = len == cl
                    body = d.sub(k, len)
                    k += len
                } else {
                    // 没有长度：读到连接结束
                    body = d.sub(k, d.count - k)
                    k = d.count
                }
                let wire = body.count
                let (dec, note) = BodyDecoder.decode(body, encoding: h.header("content-encoding"))
                HTTPParse.fill(&p, response: h, body: dec, wireSize: wire)
                if let note { notes.append(note) }
                if !complete { notes.append("响应不完整（抓包时没有抓全）") }
                if let t0 = p.start, let t1 = down.time(at: max(resStart, k - 1)) {
                    p.duration = max(0, Int(t1.timeIntervalSince(t0) * 1000))
                }
                if h.status == 101, n == wsUpgradeIndex {
                    wsStart = (r.end, k)
                    p.url = p.url.replacingOccurrences(of: "http://", with: "ws://").replacingOccurrences(of: "https://", with: "wss://")
                    p.resourceType = "websocket"
                }
            } else {
                p.error = "没有抓到响应"
            }
            if up.gaps > 0 || down.gaps > 0 { notes.append("这个连接有丢包，内容可能不完整") }
            if !notes.isEmpty { p.note = notes.joined(separator: "；") }
            out.append(p)
        }

        if let ws = wsStart, !out.isEmpty {
            var msgs = WebSocketFrames.parse(up.data, from: ws.up, dir: "out") { up.time(at: $0) }
            msgs += WebSocketFrames.parse(down.data, from: ws.down, dir: "in") { down.time(at: $0) }
            msgs.sort { ($0.time ?? .distantPast) < ($1.time ?? .distantPast) }
            out[out.count - 1].ws = msgs
        }
        return out
    }

    // MARK: 链路层 / IP 层

    static func knownLink(_ t: Int) -> Bool { [0, 1, 12, 14, 101, 108, 113, 228, 229, 276].contains(t) }

    static func linkPayload(_ d: Data, linkType: Int) -> Data? {
        switch linkType {
        case 1: // Ethernet
            guard d.count >= 14 else { return nil }
            var off = 12
            var type = d.u16be(off)
            while type == 0x8100 || type == 0x88a8 { // VLAN
                off += 4
                guard d.count >= off + 2 else { return nil }
                type = d.u16be(off)
            }
            guard type == 0x0800 || type == 0x86dd else { return nil }
            return d.sub(off + 2, d.count - off - 2)
        case 0, 108: // BSD loopback
            guard d.count >= 4 else { return nil }
            return d.sub(4, d.count - 4)
        case 12, 14, 101, 228, 229: // 原始 IP
            return d
        case 113: // Linux cooked
            guard d.count >= 16 else { return nil }
            let p = d.u16be(14)
            guard p == 0x0800 || p == 0x86dd else { return nil }
            return d.sub(16, d.count - 16)
        case 276: // Linux cooked v2
            guard d.count >= 20 else { return nil }
            let p = d.u16be(0)
            guard p == 0x0800 || p == 0x86dd else { return nil }
            return d.sub(20, d.count - 20)
        default:
            return nil
        }
    }

    /// 返回 TCP 段（源、目的、TCP 头+数据）
    static func parseIP(_ d: Data) -> (Endpoint, Endpoint, Data)? {
        guard d.count >= 20 else { return nil }
        let v = d[d.startIndex] >> 4
        var src = "", dst = "", proto = 0, off = 0, total = d.count
        if v == 4 {
            let ihl = Int(d[d.startIndex] & 0x0f) * 4
            guard ihl >= 20, d.count >= ihl else { return nil }
            let tl = d.u16be(2)
            if tl >= ihl && tl <= d.count { total = tl }
            // 分片（不是第一个分片）不处理
            if d.u16be(6) & 0x1fff != 0 { return nil }
            proto = Int(d[d.startIndex + 9])
            src = (12..<16).map { String(d[d.startIndex + $0]) }.joined(separator: ".")
            dst = (16..<20).map { String(d[d.startIndex + $0]) }.joined(separator: ".")
            off = ihl
        } else if v == 6 {
            guard d.count >= 40 else { return nil }
            let pl = d.u16be(4)
            if 40 + pl <= d.count { total = 40 + pl }
            proto = Int(d[d.startIndex + 6])
            src = ipv6(d.sub(8, 16))
            dst = ipv6(d.sub(24, 16))
            off = 40
            // 跳过扩展头
            var guardCount = 0
            while [0, 43, 60].contains(proto), off + 8 <= total, guardCount < 8 {
                proto = Int(d[d.startIndex + off])
                off += (Int(d[d.startIndex + off + 1]) + 1) * 8
                guardCount += 1
            }
            if proto == 44 { return nil }
        } else {
            return nil
        }
        guard proto == 6, total > off + 4 else { return nil }
        let tcp = d.sub(off, total - off)
        let sp = tcp.u16be(0), dp = tcp.u16be(2)
        return (Endpoint(ip: src, port: sp), Endpoint(ip: dst, port: dp), tcp)
    }

    static func ipv6(_ b: Data) -> String {
        var groups: [String] = []
        for i in stride(from: 0, to: 16, by: 2) { groups.append(String(b.u16be(i), radix: 16)) }
        // 压缩最长的一串 0
        var bestStart = -1, bestLen = 0, curStart = -1, curLen = 0
        for (i, g) in groups.enumerated() {
            if g == "0" {
                if curStart < 0 { curStart = i; curLen = 0 }
                curLen += 1
                if curLen > bestLen { bestLen = curLen; bestStart = curStart }
            } else { curStart = -1 }
        }
        if bestLen >= 2 {
            let head = groups[..<bestStart].joined(separator: ":")
            let tail = groups[(bestStart + bestLen)...].joined(separator: ":")
            return head + "::" + tail
        }
        return groups.joined(separator: ":")
    }

    // MARK: 文件格式

    static func readPcap(_ d: Data) throws -> [Frame] {
        let m = d.u32be(0)
        let le = m == 0xd4c3b2a1 || m == 0x4d3cb2a1
        let nano = m == 0xa1b23c4d || m == 0x4d3cb2a1
        let link = Int(d.u32(20, le: le) & 0x0fff_ffff)
        var frames: [Frame] = []
        var i = 24
        while i + 16 <= d.count {
            let sec = Double(d.u32(i, le: le))
            let frac = Double(d.u32(i + 4, le: le))
            let incl = Int(d.u32(i + 8, le: le))
            i += 16
            guard incl >= 0, i + incl <= d.count else { break }
            let t = Date(timeIntervalSince1970: sec + frac / (nano ? 1e9 : 1e6))
            frames.append(Frame(time: t, linkType: link, data: d.sub(i, incl)))
            i += incl
        }
        return frames
    }

    static func readPcapNG(_ d: Data) throws -> [Frame] {
        var frames: [Frame] = []
        var le = true
        var ifaces: [(link: Int, tsres: Double)] = []
        var i = 0
        while i + 12 <= d.count {
            let typeBE = d.u32be(i)
            if typeBE == 0x0a0d0d0a {
                // 新的 Section：重新确定字节序
                let bom = d.u32le(i + 8)
                le = bom == 0x1a2b3c4d
                ifaces = []
            }
            let type = d.u32(i, le: le)
            let len = Int(d.u32(i + 4, le: le))
            guard len >= 12, i + len <= d.count else { break }
            let body = i + 8
            switch type {
            case 1: // Interface Description
                let link = d.u16(body, le: le)
                var tsres = 1e-6
                var o = body + 8
                while o + 4 <= i + len - 4 {
                    let code = d.u16(o, le: le), olen = d.u16(o + 2, le: le)
                    if code == 0 { break }
                    if code == 9, olen >= 1 {
                        let v = d[d.startIndex + o + 4]
                        tsres = v & 0x80 != 0 ? pow(2, -Double(v & 0x7f)) : pow(10, -Double(v))
                    }
                    o += 4 + ((olen + 3) & ~3)
                }
                ifaces.append((link, tsres))
            case 6: // Enhanced Packet
                let ifid = Int(d.u32(body, le: le))
                let ts = UInt64(d.u32(body + 4, le: le)) << 32 | UInt64(d.u32(body + 8, le: le))
                let cap = Int(d.u32(body + 12, le: le))
                let iface = ifid < ifaces.count ? ifaces[ifid] : (link: 1, tsres: 1e-6)
                if body + 20 + cap <= i + len {
                    frames.append(Frame(time: Date(timeIntervalSince1970: Double(ts) * iface.tsres),
                                        linkType: iface.link, data: d.sub(body + 20, cap)))
                }
            case 3: // Simple Packet
                let orig = Int(d.u32(body, le: le))
                let cap = min(orig, len - 16)
                let iface = ifaces.first ?? (link: 1, tsres: 1e-6)
                if cap > 0 { frames.append(Frame(time: Date(timeIntervalSince1970: 0), linkType: iface.link, data: d.sub(body + 4, cap))) }
            case 2: // 旧版 Packet Block
                let ifid = d.u16(body, le: le)
                let ts = UInt64(d.u32(body + 4, le: le)) << 32 | UInt64(d.u32(body + 8, le: le))
                let cap = Int(d.u32(body + 12, le: le))
                let iface = ifid < ifaces.count ? ifaces[ifid] : (link: 1, tsres: 1e-6)
                if body + 20 + cap <= i + len {
                    frames.append(Frame(time: Date(timeIntervalSince1970: Double(ts) * iface.tsres),
                                        linkType: iface.link, data: d.sub(body + 20, cap)))
                }
            default:
                break
            }
            i += len
        }
        return frames
    }
}

// MARK: - WebSocket 帧

enum WebSocketFrames {
    static func parse(_ d: Data, from start: Int, dir: String, time: (Int) -> Date?) -> [PacketWSMessage] {
        var out: [PacketWSMessage] = []
        var i = start
        var fragments = Data()
        var fragOp: UInt8 = 0
        while i + 2 <= d.count {
            let b0 = d[d.startIndex + i], b1 = d[d.startIndex + i + 1]
            let fin = b0 & 0x80 != 0
            let op = b0 & 0x0f
            let masked = b1 & 0x80 != 0
            var len = Int(b1 & 0x7f)
            var o = i + 2
            if len == 126 {
                guard o + 2 <= d.count else { break }
                len = d.u16be(o); o += 2
            } else if len == 127 {
                guard o + 8 <= d.count else { break }
                len = Int(d.u32be(o + 4)); o += 8
            }
            var mask: [UInt8] = []
            if masked {
                guard o + 4 <= d.count else { break }
                mask = [UInt8](d.sub(o, 4)); o += 4
            }
            guard o + len <= d.count else { break }
            var payload = [UInt8](d.sub(o, len))
            if masked { for k in 0..<payload.count { payload[k] ^= mask[k & 3] } }
            let t = time(i)
            i = o + len
            switch op {
            case 0:
                fragments.append(contentsOf: payload)
                if fin {
                    out.append(message(fragOp, Data(fragments), dir, t))
                    fragments = Data()
                }
            case 1, 2:
                if fin { out.append(message(op, Data(payload), dir, t)) }
                else { fragOp = op; fragments = Data(payload) }
            case 8:
                var text = "连接关闭"
                if payload.count >= 2 {
                    text += "（代码 \(Int(payload[0]) << 8 | Int(payload[1]))"
                    if payload.count > 2 { text += "，" + String(decoding: payload[2...], as: UTF8.self) }
                    text += "）"
                }
                out.append(PacketWSMessage(dir: "close", data: text, time: t))
            default:
                break // ping / pong
            }
        }
        return out
    }

    static func message(_ op: UInt8, _ data: Data, _ dir: String, _ t: Date?) -> PacketWSMessage {
        let text = op == 1 ? String(decoding: data, as: UTF8.self) : "[二进制 \(data.count) 字节] " + data.base64EncodedString()
        return PacketWSMessage(dir: dir, data: text, time: t)
    }
}

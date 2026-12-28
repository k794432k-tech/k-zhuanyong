import Foundation

/// 自动识别格式并导入
public enum PacketImporter {
    public static let supportedExtensions = ["har", "pcap", "pcapng", "cap", "dmp", "chlsj", "saz", "xml", "burp", "txt", "http", "json", "curl", "sh"]

    public static func importData(_ data: Data, filename: String = "") throws -> ImportResult {
        guard !data.isEmpty else { throw PacketImportError.empty("文件是空的") }
        let ext = (filename as NSString).pathExtension.lowercased()

        if PcapImporter.isPcap(data) { return try PcapImporter.parse(data) }
        if data.count > 4, data.u32le(0) == 0x04034b50 { return try SAZImporter.parse(data) }
        if ext == "chls" {
            throw PacketImportError.unknownFormat("Charles 的 .chls 是私有格式，请在 Charles 里用 File → Export Session… 导出为 HAR 或 JSON Session File (.chlsj)")
        }

        // 文本格式：去掉 BOM
        var d = data
        if d.count >= 3 && d[d.startIndex] == 0xef && d[d.startIndex + 1] == 0xbb && d[d.startIndex + 2] == 0xbf { d = d.dropFirst(3) }
        let head = String(decoding: d.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        if head.hasPrefix("{") || head.hasPrefix("[") {
            let obj: Any
            do { obj = try JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) } catch {
                throw PacketImportError.invalid("JSON 解析失败：\(error.localizedDescription)")
            }
            if let o = obj as? [String: Any], o["log"] != nil { return try HARImporter.parse(o) }
            if let arr = obj as? [[String: Any]], arr.first?["host"] != nil || arr.first?["request"] != nil {
                return try CharlesImporter.parse(arr)
            }
            if let o = obj as? [String: Any], o["entries"] != nil { return try HARImporter.parse(["log": o]) }
            throw PacketImportError.unknownFormat("这个 JSON 不是 HAR 也不是 Charles 会话")
        }
        if head.hasPrefix("<?xml") || head.hasPrefix("<items") {
            if head.contains("<items") || String(decoding: d.prefix(4096), as: UTF8.self).contains("<items") {
                return try BurpImporter.parse(Data(d))
            }
            throw PacketImportError.unknownFormat("这个 XML 不是 Burp Suite 导出的文件")
        }
        let text = String(decoding: d, as: UTF8.self)
        return try importText(text)
    }

    /// 粘贴的文字：HAR JSON、cURL 命令、原始 HTTP 报文
    public static func importText(_ text: String) throws -> ImportResult {
        let t = stripCR(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw PacketImportError.empty("内容是空的") }
        if t.hasPrefix("{") || t.hasPrefix("[") || t.hasPrefix("<") {
            return try importData(Data(t.utf8), filename: "")
        }
        if t.hasPrefix("curl ") || t.contains("\ncurl ") {
            return try CurlImporter.parse(t)
        }
        if let first = t.split(separator: "\n").first, RawHTTPImporter.isStartLine(String(first).trimmingCharacters(in: .whitespaces)) {
            return try RawHTTPImporter.parse(t)
        }
        throw PacketImportError.unknownFormat("""
        没认出来格式。支持：
        · HAR（.har，Chrome/Safari 开发者工具、Charles、Proxyman、Fiddler、HTTP Catcher、Stream 都能导出）
        · pcap / pcapng（Wireshark、tcpdump，只能解析明文 HTTP）
        · Charles JSON 会话（.chlsj）
        · Burp Suite「Save items」导出的 XML
        · Fiddler 会话（.saz）
        · cURL 命令、原始 HTTP 请求/响应报文
        """)
    }
}

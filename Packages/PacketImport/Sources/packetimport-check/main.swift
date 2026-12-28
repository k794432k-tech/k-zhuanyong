// 用法：packetimport-check 文件...   每个文件输出一行 JSON（解析结果），给测试脚本检查
//      packetimport-check --text 文件  按「粘贴的文字」导入
import Foundation
import PacketImport

var args = Array(CommandLine.arguments.dropFirst())
var asText = false
if args.first == "--text" { asText = true; args.removeFirst() }

for path in args {
    var out: [String: Any] = ["file": (path as NSString).lastPathComponent]
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let r = asText ? try PacketImporter.importText(String(decoding: data, as: UTF8.self))
                       : try PacketImporter.importData(data, filename: path)
        out["format"] = r.format
        out["warnings"] = r.warnings
        out["packets"] = r.packets.map { p -> [String: Any] in
            var d: [String: Any] = [
                "method": p.method, "url": p.url, "status": p.status, "statusText": p.statusText,
                "mime": p.mime, "httpVersion": p.httpVersion,
                "reqHeaders": p.reqHeaders.map { [$0.name, $0.value] },
                "resHeaders": p.resHeaders.map { [$0.name, $0.value] },
                "reqBody": p.reqBody?.base64EncodedString() ?? NSNull(),
                "resBody": p.resBody?.base64EncodedString() ?? NSNull(),
                "resText": BodyText.string(p.resBody, contentType: p.mime).map { String($0.prefix(300)) } ?? NSNull(),
                "ws": p.ws.map { ["dir": $0.dir, "data": $0.data] },
                "duration": p.duration ?? -1,
                "start": p.start?.timeIntervalSince1970 ?? 0,
                "note": p.note ?? NSNull(), "error": p.error ?? NSNull(),
                "resourceType": p.resourceType ?? NSNull(),
            ]
            if let c = p.client { d["client"] = c }
            if let s = p.server { d["server"] = s }
            return d
        }
    } catch {
        out["error"] = error.localizedDescription
    }
    let json = try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
    print(String(decoding: json, as: UTF8.self))
}

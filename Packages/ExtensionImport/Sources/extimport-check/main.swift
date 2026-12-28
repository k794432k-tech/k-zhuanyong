import Foundation
import ExtensionImport

let args = Array(CommandLine.arguments.dropFirst())

func emit(_ o: [String: Any]) {
    let d = try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
    print(String(decoding: d, as: UTF8.self))
}

if args.first == "--filter" {
    let text = (try? String(contentsOfFile: args[1], encoding: .utf8)) ?? ""
    let r = FilterListConverter.convert(text)
    emit(["count": r.count, "skipped": r.skipped, "note": r.note, "json": r.json])
} else {
    for path in args {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let p = try ExtensionImporter.read(data)
            emit([
                "file": (path as NSString).lastPathComponent,
                "name": p.name, "version": p.version, "manifestVersion": p.manifestVersion,
                "description": p.description,
                "i18n": p.i18nMessages,
                "scripts": p.contentScripts.map { s -> [String: Any] in
                    ["matches": s.matches, "excludeMatches": s.excludeMatches, "runAt": s.runAt,
                     "allFrames": s.allFrames, "code": s.code, "css": s.css]
                },
                "files": p.files.keys.sorted(),
                "blockerCount": p.blockerRuleCount,
                "blockerJSON": p.contentBlockerJSON ?? "",
                "warnings": p.warnings,
            ])
        } catch {
            emit(["file": (path as NSString).lastPathComponent, "error": error.localizedDescription])
        }
    }
}

import Foundation

/// 一条要注入的内容脚本（已经把多个 js 文件拼好）
public struct ImportedContentScript {
    public var matches: [String]
    public var excludeMatches: [String]
    public var code: String        // 拼好的 JS（还没加 chrome 垫片，由 App 端加）
    public var css: String
    public var runAt: String       // document_start / document_end / document_idle
    public var allFrames: Bool
}

public struct ExtensionPackage {
    public var name: String
    public var version: String
    public var manifestVersion: Int
    public var description: String
    public var contentScripts: [ImportedContentScript]
    public var files: [String: Data]              // 所有文件（资源，供 kzext:// 访问）
    public var i18nMessages: [String: String]      // 默认语言的 _locales 文案
    public var defaultLocale: String
    public var hostPermissions: [String]
    /// 静态 declarative_net_request 规则转成的内容拦截 JSON（可能为空）
    public var contentBlockerJSON: String?
    public var blockerRuleCount: Int
    public var warnings: [String]
}

public enum ExtensionImporter {
    public static func read(_ data: Data) throws -> ExtensionPackage {
        let files = try CRXZip.unzip(data)
        guard let manData = file(files, "manifest.json") else {
            throw ExtError.invalid("扩展包里没有 manifest.json")
        }
        let man = try ManifestParser.parse(manData)
        var warnings: [String] = []

        // i18n
        var messages: [String: String] = [:]
        if !man.defaultLocale.isEmpty, let md = file(files, "_locales/\(man.defaultLocale)/messages.json"),
           let obj = try? JSONSerialization.jsonObject(with: md) as? [String: Any] {
            for (k, v) in obj {
                if let m = v as? [String: Any], let msg = m["message"] as? String { messages[k.lowercased()] = msg }
            }
        }
        func i18n(_ s: String) -> String {
            guard s.hasPrefix("__MSG_"), s.hasSuffix("__") else { return s }
            let key = String(s.dropFirst(6).dropLast(2)).lowercased()
            return messages[key] ?? s
        }

        var scripts: [ImportedContentScript] = []
        for cs in man.contentScripts {
            var code = ""
            for f in cs.js {
                if let d = file(files, f) { code += "\n;/* \(f) */\n" + String(decoding: d, as: UTF8.self) }
                else { warnings.append("缺少脚本文件 \(f)") }
            }
            var css = ""
            for f in cs.css {
                if let d = file(files, f) { css += "\n/* \(f) */\n" + String(decoding: d, as: UTF8.self) }
                else { warnings.append("缺少样式文件 \(f)") }
            }
            if code.isEmpty && css.isEmpty { continue }
            scripts.append(ImportedContentScript(matches: cs.matches, excludeMatches: cs.excludeMatches,
                                                 code: code, css: css, runAt: cs.runAt, allFrames: cs.allFrames))
        }

        // 静态 DNR 规则 → 内容拦截 JSON
        var blockerJSON: String?
        var blockerCount = 0
        if !man.dnrRulesetFiles.isEmpty {
            var rules: [[String: Any]] = []
            for path in man.dnrRulesetFiles {
                guard let d = file(files, path),
                      let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { continue }
                rules.append(contentsOf: arr)
            }
            if !rules.isEmpty {
                let conv = DNRConverter.convert(rules)
                blockerCount = conv.count
                if !conv.json.isEmpty { blockerJSON = conv.json }
                if conv.skipped > 0 { warnings.append("\(conv.skipped) 条拦截规则无法转换（iOS 内容拦截不支持）") }
            }
        }

        if man.hasBackground { warnings.append("后台脚本（background / service worker）无法运行，已忽略") }
        if man.hasAction { warnings.append("工具栏弹窗（popup）不支持，已忽略") }
        if man.contentScripts.isEmpty && blockerJSON == nil {
            warnings.append("这个扩展没有内容脚本，也没有静态拦截规则，可能主要靠后台运行——装进来可能没效果")
        }

        return ExtensionPackage(
            name: i18n(man.name), version: man.version, manifestVersion: man.manifestVersion,
            description: i18n(man.description), contentScripts: scripts, files: files,
            i18nMessages: messages, defaultLocale: man.defaultLocale, hostPermissions: man.hostPermissions,
            contentBlockerJSON: blockerJSON, blockerRuleCount: blockerCount, warnings: warnings)
    }

    /// 文件名查找（忽略大小写、开头的 ./ 和 /）
    static func file(_ files: [String: Data], _ name: String) -> Data? {
        let n = name.hasPrefix("./") ? String(name.dropFirst(2)) : (name.hasPrefix("/") ? String(name.dropFirst()) : name)
        if let d = files[n] { return d }
        let low = n.lowercased()
        return files.first { $0.key.lowercased() == low }?.value
    }
}

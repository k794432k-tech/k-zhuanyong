import Foundation

public struct ExtContentScript {
    public var matches: [String] = []
    public var excludeMatches: [String] = []
    public var js: [String] = []
    public var css: [String] = []
    public var runAt: String = "document_idle"   // document_start / document_end / document_idle
    public var allFrames = false
}

public struct ExtManifest {
    public var name = ""
    public var version = ""
    public var manifestVersion = 2
    public var description = ""
    public var defaultLocale = ""
    public var contentScripts: [ExtContentScript] = []
    public var webAccessibleResources: [String] = []
    public var hostPermissions: [String] = []
    public var permissions: [String] = []
    public var dnrRulesetFiles: [String] = []   // declarative_net_request 的 json 规则文件
    public var hasBackground = false
    public var hasAction = false
    public var hasOptionsPage = false
}

enum ManifestParser {
    static func parse(_ data: Data) throws -> ExtManifest {
        let obj = try json(data)
        guard let m = obj as? [String: Any] else { throw ExtError.invalid("manifest.json 格式不对") }
        var man = ExtManifest()
        man.name = (m["name"] as? String) ?? ""
        man.version = "\(m["version"] ?? "")"
        man.manifestVersion = (m["manifest_version"] as? NSNumber)?.intValue ?? Int("\(m["manifest_version"] ?? "2")") ?? 2
        man.description = (m["description"] as? String) ?? ""
        man.defaultLocale = (m["default_locale"] as? String) ?? ""
        man.permissions = (m["permissions"] as? [Any])?.compactMap { $0 as? String } ?? []
        man.hostPermissions = (m["host_permissions"] as? [Any])?.compactMap { $0 as? String } ?? []
        man.hasBackground = m["background"] != nil
        man.hasAction = m["action"] != nil || m["browser_action"] != nil || m["page_action"] != nil
        man.hasOptionsPage = m["options_page"] != nil || m["options_ui"] != nil

        for cs in (m["content_scripts"] as? [[String: Any]] ?? []) {
            var c = ExtContentScript()
            c.matches = cs["matches"] as? [String] ?? []
            c.excludeMatches = cs["exclude_matches"] as? [String] ?? []
            c.js = cs["js"] as? [String] ?? []
            c.css = cs["css"] as? [String] ?? []
            c.runAt = cs["run_at"] as? String ?? "document_idle"
            c.allFrames = cs["all_frames"] as? Bool ?? false
            if !c.js.isEmpty || !c.css.isEmpty { man.contentScripts.append(c) }
        }

        // web_accessible_resources：MV2 是字符串数组，MV3 是 [{resources:[...]}]
        if let war = m["web_accessible_resources"] as? [String] {
            man.webAccessibleResources = war
        } else if let war = m["web_accessible_resources"] as? [[String: Any]] {
            man.webAccessibleResources = war.flatMap { $0["resources"] as? [String] ?? [] }
        }

        // declarative_net_request
        if let dnr = m["declarative_net_request"] as? [String: Any],
           let rs = dnr["rule_resources"] as? [[String: Any]] {
            man.dnrRulesetFiles = rs.compactMap { $0["path"] as? String }
        }
        return man
    }

    /// 容错 JSON：去掉注释和尾逗号（有些 manifest 带注释）
    static func json(_ data: Data) throws -> Any {
        if let o = try? JSONSerialization.jsonObject(with: data) { return o }
        let cleaned = stripJSONC(String(decoding: data, as: UTF8.self))
        return try JSONSerialization.jsonObject(with: Data(cleaned.utf8))
    }

    static func stripJSONC(_ s: String) -> String {
        var out = ""
        var inStr = false, esc = false
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inStr {
                out.append(c)
                if esc { esc = false } else if c == "\\" { esc = true } else if c == "\"" { inStr = false }
                i += 1; continue
            }
            if c == "\"" { inStr = true; out.append(c); i += 1; continue }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "/" {
                while i < chars.count && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2; continue
            }
            out.append(c)
            i += 1
        }
        // 去尾逗号  ,}  ,]
        var result = ""
        let oc = Array(out)
        var j = 0
        while j < oc.count {
            if oc[j] == "," {
                var k = j + 1
                while k < oc.count && oc[k].isWhitespace { k += 1 }
                if k < oc.count && (oc[k] == "}" || oc[k] == "]") { j += 1; continue }
            }
            result.append(oc[j]); j += 1
        }
        return result
    }
}

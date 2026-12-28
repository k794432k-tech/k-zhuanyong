import Foundation

public struct ConvertResult {
    public var json: String
    public var count: Int
    public var skipped: Int
    public var note: String
}

/// 把 AdBlock Plus / uBlock / EasyList 语法的过滤规则转成 iOS 的内容拦截规则（Safari content blocker JSON）
public enum FilterListConverter {
    // Safari 单个列表最多 5 万条
    static let limit = 50000

    public static func convert(_ text: String) -> ConvertResult {
        var rules: [[String: Any]] = []
        var skipped = 0
        // 元素隐藏按「域名签名」归组，减少规则数
        var hideByDomains: [String: [String]] = [:]
        var hideOrder: [String] = []

        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            if rules.count >= limit { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") || line.hasPrefix("# ") || line == "#" { continue }

            // 元素隐藏： domains##selector  /  ##selector
            if let r = line.range(of: "##") {
                let domainsPart = String(line[..<r.lowerBound])
                let selector = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if selector.isEmpty || selector.hasPrefix("+js") || selector.contains("^responseheader") { skipped += 1; continue }
                // 过程型选择器（uBlock 扩展语法）不支持
                if selector.contains(":has(") || selector.contains(":has-text(") || selector.contains(":xpath(")
                    || selector.contains(":matches-css") || selector.contains(":style(") || selector.contains(":remove(") {
                    skipped += 1; continue
                }
                let key = domainsPart
                if hideByDomains[key] == nil { hideByDomains[key] = []; hideOrder.append(key) }
                hideByDomains[key]?.append(selector)
                continue
            }
            // 元素隐藏例外 #@# 、uBlock #?# #$# 等暂不支持
            if line.contains("#@#") || line.contains("#?#") || line.contains("#$#") || line.contains("#%#") { skipped += 1; continue }

            // 网络规则
            if let rule = networkRule(line) { rules.append(rule) } else { skipped += 1 }
        }

        // 元素隐藏规则（放在最前面）
        var hideRules: [[String: Any]] = []
        for key in hideOrder {
            guard let sels = hideByDomains[key], !sels.isEmpty else { continue }
            let selector = Array(Set(sels)).sorted().joined(separator: ", ")
            var trigger: [String: Any] = ["url-filter": ".*"]
            let (ifDom, unlessDom) = domains(key)
            if !ifDom.isEmpty { trigger["if-domain"] = ifDom }
            if !unlessDom.isEmpty { trigger["unless-domain"] = unlessDom }
            hideRules.append(["trigger": trigger, "action": ["type": "css-display-none", "selector": selector]])
        }
        var all = hideRules + rules
        if all.count > limit { all = Array(all.prefix(limit)); skipped += (hideRules.count + rules.count - limit) }

        let data = (try? JSONSerialization.data(withJSONObject: all, options: [])) ?? Data("[]".utf8)
        return ConvertResult(json: String(decoding: data, as: UTF8.self), count: all.count, skipped: skipped,
                             note: "元素隐藏 \(hideRules.count) 条，网络拦截 \(rules.count) 条")
    }

    /// domain=a.com|~b.com 或 cosmetic 的 "a.com,~b.com" → (if-domain, unless-domain)
    static func domains(_ raw: String) -> ([String], [String]) {
        var ifDom: [String] = [], unless: [String] = []
        for part in raw.split(whereSeparator: { $0 == "," || $0 == "|" }) {
            var d = String(part).trimmingCharacters(in: .whitespaces)
            if d.isEmpty { continue }
            if d.hasPrefix("~") { unless.append("*" + String(d.dropFirst())) }
            else { ifDom.append("*" + d) }
        }
        return (ifDom, unless)
    }

    static let resourceMap: [String: String] = [
        "script": "script", "image": "image", "stylesheet": "style-sheet", "font": "font",
        "media": "media", "object": "media", "xmlhttprequest": "raw", "ping": "raw",
        "other": "raw", "websocket": "raw", "subdocument": "document", "document": "document",
    ]

    static func networkRule(_ line: String) -> [String: Any]? {
        var s = line
        var isException = false
        if s.hasPrefix("@@") { isException = true; s = String(s.dropFirst(2)) }
        // 纯正则规则 /.../ 不支持
        if s.hasPrefix("/") && s.hasSuffix("/") && s.count > 2 { return nil }

        var resourceTypes: [String] = []
        var loadType: [String] = []
        var ifDom: [String] = [], unlessDom: [String] = []
        var caseSensitive = false
        var unsupported = false

        if let d = s.lastIndex(of: "$"), optionsLook(String(s[s.index(after: d)...])) {
            let opts = String(s[s.index(after: d)...])
            s = String(s[..<d])
            for optRaw in opts.split(separator: ",") {
                var opt = String(optRaw)
                var negate = false
                if opt.hasPrefix("~") { negate = true; opt = String(opt.dropFirst()) }
                if opt.hasPrefix("domain=") {
                    let (yes, no) = domains(String(opt.dropFirst(7)))
                    ifDom += yes; unlessDom += no
                } else if opt == "third-party" {
                    loadType = [negate ? "first-party" : "third-party"]
                } else if opt == "match-case" {
                    caseSensitive = true
                } else if let rt = resourceMap[opt] {
                    if !negate { if !resourceTypes.contains(rt) { resourceTypes.append(rt) } }
                } else if ["popup", "elemhide", "generichide", "genericblock", "important", "all", "inline-script", "inline-font"].contains(opt) {
                    // 这些忽略但规则仍然有效
                } else {
                    unsupported = true // csp / redirect / removeparam / cookie / rewrite 等
                }
            }
        }
        if unsupported { return nil }

        let urlFilter = toRegex(s)
        if urlFilter.isEmpty { return nil }
        var trigger: [String: Any] = ["url-filter": urlFilter]
        if caseSensitive { trigger["url-filter-is-case-sensitive"] = true }
        if !resourceTypes.isEmpty { trigger["resource-type"] = resourceTypes }
        if !loadType.isEmpty { trigger["load-type"] = loadType }
        if !ifDom.isEmpty { trigger["if-domain"] = ifDom }
        if !unlessDom.isEmpty { trigger["unless-domain"] = unlessDom }
        let action: [String: Any] = ["type": isException ? "ignore-previous-rules" : "block"]
        return ["trigger": trigger, "action": action]
    }

    /// 右边看起来像不像选项列表（避免把 URL 里的 $ 当选项）
    static func optionsLook(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let known = Set(["script", "image", "stylesheet", "font", "media", "object", "xmlhttprequest", "ping",
                         "other", "websocket", "subdocument", "document", "third-party", "match-case", "domain",
                         "popup", "elemhide", "generichide", "genericblock", "important", "all", "csp", "redirect",
                         "removeparam", "cookie", "rewrite", "inline-script", "inline-font", "beacon", "xhr"])
        for optRaw in s.split(separator: ",") {
            var o = String(optRaw)
            if o.hasPrefix("~") { o = String(o.dropFirst()) }
            o = o.split(separator: "=").first.map(String.init) ?? o
            if !known.contains(o) { return false }
        }
        return true
    }

    /// ABP 网址匹配 → Safari url-filter 正则
    public static func toRegex(_ raw: String) -> String {
        var s = raw
        var prefix = ""
        var suffix = ""
        if s.hasPrefix("||") {
            prefix = "^[^:]+://+([^:/]+\\.)?"
            s = String(s.dropFirst(2))
        } else if s.hasPrefix("|") {
            prefix = "^"
            s = String(s.dropFirst())
        }
        if s.hasSuffix("|") {
            suffix = "$"
            s = String(s.dropLast())
        }
        var out = ""
        for ch in s {
            switch ch {
            case "*": out += ".*"
            case "^": out += "[/:?=&]"
            case ".", "+", "?", "(", ")", "[", "]", "{", "}", "\\", "$", "^" : out += "\\" + String(ch)
            case "|": out += "\\|"
            default: out.append(ch)
            }
        }
        var result = prefix + out + suffix
        if result.isEmpty || result == ".*" { return "" }
        // Safari 要求 url-filter 非空且不要太病态
        if result.count > 1000 { return "" }
        return result
    }
}

/// declarative_net_request 静态规则 → 内容拦截 JSON（仅支持常见的 block / allow）
enum DNRConverter {
    static func convert(_ rules: [[String: Any]]) -> ConvertResult {
        var out: [[String: Any]] = []
        var skipped = 0
        for r in rules {
            guard let action = r["action"] as? [String: Any], let cond = r["condition"] as? [String: Any] else { skipped += 1; continue }
            let type = action["type"] as? String ?? ""
            let act: String
            switch type {
            case "block": act = "block"
            case "allow", "allowAllRequests": act = "ignore-previous-rules"
            default: skipped += 1; continue   // redirect / modifyHeaders 不支持
            }
            var filter = ""
            if let f = cond["urlFilter"] as? String {
                filter = FilterListConverter.toRegex(f)
            } else if let re = cond["regexFilter"] as? String {
                filter = re
            }
            if filter.isEmpty { filter = ".*" }
            var trigger: [String: Any] = ["url-filter": filter]
            if let types = cond["resourceTypes"] as? [String] {
                let mapped = types.compactMap { dnrType[$0] }
                if !mapped.isEmpty { trigger["resource-type"] = Array(Set(mapped)) }
            }
            if let dom = cond["requestDomains"] as? [String] { trigger["if-domain"] = dom.map { "*" + $0 } }
            if let dom = cond["excludedRequestDomains"] as? [String] { trigger["unless-domain"] = dom.map { "*" + $0 } }
            if cond["domainType"] as? String == "thirdParty" { trigger["load-type"] = ["third-party"] }
            out.append(["trigger": trigger, "action": ["type": act]])
        }
        let data = (try? JSONSerialization.data(withJSONObject: out)) ?? Data("[]".utf8)
        return ConvertResult(json: String(decoding: data, as: UTF8.self), count: out.count, skipped: skipped, note: "")
    }

    static let dnrType: [String: String] = [
        "script": "script", "image": "image", "stylesheet": "style-sheet", "font": "font",
        "media": "media", "xmlhttprequest": "raw", "ping": "raw", "websocket": "raw",
        "sub_frame": "document", "main_frame": "document", "object": "media", "other": "raw",
    ]
}

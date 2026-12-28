import Foundation
import WebKit

// MARK: - 用户脚本（类似篡改猴 Tampermonkey）

enum ScriptRunAt: String, Codable, CaseIterable, Identifiable {
    case start = "document-start"
    case end = "document-end"
    case idle = "document-idle"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .start: return "页面开始加载时"
        case .end: return "DOM 加载完成时"
        case .idle: return "页面完全加载后"
        }
    }
}

struct UserScript: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var namespace = ""
    var version = ""
    var desc = ""
    /// @match / @include（支持 *://*.example.com/*、通配符、/正则/、或直接写域名 example.com）
    var matches: [String] = []
    var excludes: [String] = []
    var runAt: ScriptRunAt = .idle
    /// 是否也在 iframe 里运行（@noframes 为 false）
    var allFrames = false
    var enabled = true
    var code: String
    var sourceURL = ""
    var updatedAt = Date()

    init(name: String, code: String, matches: [String] = [], excludes: [String] = [],
         runAt: ScriptRunAt = .idle, allFrames: Bool = false, enabled: Bool = true) {
        self.name = name
        self.code = code
        self.matches = matches
        self.excludes = excludes
        self.runAt = runAt
        self.allFrames = allFrames
        self.enabled = enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名脚本"
        namespace = try c.decodeIfPresent(String.self, forKey: .namespace) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        desc = try c.decodeIfPresent(String.self, forKey: .desc) ?? ""
        matches = try c.decodeIfPresent([String].self, forKey: .matches) ?? []
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? []
        runAt = try c.decodeIfPresent(ScriptRunAt.self, forKey: .runAt) ?? .idle
        allFrames = try c.decodeIfPresent(Bool.self, forKey: .allFrames) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? ""
        sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL) ?? ""
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    var matchSummary: String {
        matches.isEmpty ? "所有网站" : matches.joined(separator: "  ")
    }
}

struct ScriptGroup: Identifiable {
    let site: String
    let scripts: [UserScript]
    var id: String { site }
}

/// 解析出来的 ==UserScript== 头
struct ScriptMeta {
    var name: String?
    var namespace: String?
    var version: String?
    var desc: String?
    var matches: [String] = []
    var excludes: [String] = []
    var runAt: ScriptRunAt?
    var noframes = false
}

final class ScriptStore: ObservableObject {
    @Published var scripts: [UserScript] = [] {
        didSet { save() }
    }
    /// 脚本运行出错的信息（不保存）
    @Published var lastErrors: [UUID: String] = [:]

    /// GM_setValue 保存的数据：脚本 id → (key → JSON 字符串)
    private var values: [String: [String: String]] = [:]

    private let fileURL: URL
    private let valuesURL: URL

    init() {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        fileURL = dir.appendingPathComponent("userscripts.json")
        valuesURL = dir.appendingPathComponent("userscript-values.json")
        if let d = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([UserScript].self, from: d) {
            scripts = list
        }
        if let d = try? Data(contentsOf: valuesURL),
           let v = try? JSONDecoder().decode([String: [String: String]].self, from: d) {
            values = v
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(scripts) { try? d.write(to: fileURL, options: .atomic) }
    }

    private func saveValues() {
        if let d = try? JSONEncoder().encode(values) { try? d.write(to: valuesURL, options: .atomic) }
    }

    // MARK: 增删改

    /// 新增或更新（按 id），返回保存后的脚本
    @discardableResult
    func upsert(_ s: UserScript) -> UserScript {
        var s = s
        s.updatedAt = Date()
        s.code = ScriptStore.rewriteHeader(s)
        if let i = scripts.firstIndex(where: { $0.id == s.id }) {
            scripts[i] = s
        } else {
            scripts.append(s)
        }
        lastErrors[s.id] = nil
        return s
    }

    func delete(_ id: UUID) {
        scripts.removeAll { $0.id == id }
        values[id.uuidString] = nil
        saveValues()
    }

    func script(_ id: UUID) -> UserScript? { scripts.first { $0.id == id } }

    func find(_ idOrName: String) -> UserScript? {
        if let u = UUID(uuidString: idOrName), let s = script(u) { return s }
        return scripts.first { $0.name == idOrName }
    }

    /// 从代码创建脚本：有 ==UserScript== 头就按头里的信息
    func makeScript(code: String, fallbackName: String = "新脚本") -> UserScript {
        var s = UserScript(name: fallbackName, code: code)
        apply(meta: ScriptStore.parseMeta(code), to: &s)
        return s
    }

    func apply(meta: ScriptMeta?, to s: inout UserScript) {
        guard let m = meta else { return }
        if let v = m.name, !v.isEmpty { s.name = v }
        if let v = m.namespace { s.namespace = v }
        if let v = m.version { s.version = v }
        if let v = m.desc { s.desc = v }
        if !m.matches.isEmpty { s.matches = m.matches }
        if !m.excludes.isEmpty { s.excludes = m.excludes }
        if let r = m.runAt { s.runAt = r }
        s.allFrames = !m.noframes ? s.allFrames : false
    }

    // MARK: GM 存储

    func setValue(scriptID: String, key: String, json: String?) {
        var v = values[scriptID] ?? [:]
        v[key] = json
        values[scriptID] = v
        saveValues()
    }

    func valuesObjectLiteral(_ id: UUID) -> String {
        let v = values[id.uuidString] ?? [:]
        let body = v.map { "\(ScriptStore.jsString($0.key)):\($0.value)" }.joined(separator: ",")
        return "{" + body + "}"
    }

    // MARK: 匹配

    func matching(_ url: URL?) -> [UserScript] {
        guard let u = url?.absoluteString else { return [] }
        return scripts.filter { ScriptStore.matches($0, url: u) }
    }

    static func matches(_ s: UserScript, url: String) -> Bool {
        let href = url.components(separatedBy: "#").first ?? url
        func test(_ pattern: String) -> Bool {
            guard let re = try? NSRegularExpression(pattern: regex(for: pattern), options: [.caseInsensitive]) else { return false }
            return re.firstMatch(in: href, range: NSRange(href.startIndex..., in: href)) != nil
        }
        if s.excludes.contains(where: test) { return false }
        if s.matches.isEmpty { return true }
        return s.matches.contains(where: test)
    }

    /// @match / @include / 域名 → 正则
    static func regex(for raw: String) -> String {
        let p = raw.trimmingCharacters(in: .whitespaces)
        if p.isEmpty || p == "*" || p == "<all_urls>" || p == "*://*/*" { return "^(https?|file)://.*$" }
        if p.count > 2, p.hasPrefix("/"), p.hasSuffix("/") { return String(p.dropFirst().dropLast()) }

        // 直接写域名：example.com 或 *.example.com
        if !p.contains("://"), !p.contains("/"), p.contains(".") {
            let host = p.hasPrefix("*.") ? String(p.dropFirst(2)) : p
            return "^https?://(?:[^/]*\\.)?" + NSRegularExpression.escapedPattern(for: host) + "(?::\\d+)?(?:/.*)?$"
        }

        guard let r = p.range(of: "://") else { return glob(p) }
        let scheme = String(p[..<r.lowerBound])
        let rest = p[r.upperBound...]
        let hostEnd = rest.firstIndex(of: "/") ?? rest.endIndex
        let host = String(rest[..<hostEnd])
        let path = hostEnd < rest.endIndex ? String(rest[hostEnd...]) : "/*"

        if scheme.contains("*") && scheme != "*" { return glob(p) }   // 像 http*://… 这种按通配符处理
        let schemeRe = scheme == "*" ? "https?" : NSRegularExpression.escapedPattern(for: scheme)
        var hostRe: String
        if host == "*" || host.isEmpty {
            hostRe = "[^/]*"
        } else if host.hasPrefix("*.") {
            hostRe = "(?:[^/]*\\.)?" + NSRegularExpression.escapedPattern(for: String(host.dropFirst(2)))
        } else if host.contains("*") {
            hostRe = host.map { $0 == "*" ? "[^/]*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined()
        } else {
            hostRe = NSRegularExpression.escapedPattern(for: host)
        }
        // @include 里常见 .tld 写法
        hostRe = hostRe.replacingOccurrences(of: "\\.tld", with: "\\.[a-z.]+")
        let pathRe = path.map { $0 == "*" ? ".*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined()
        return "^" + schemeRe + "://" + hostRe + "(?::\\d+)?" + pathRe + "$"
    }

    private static func glob(_ g: String) -> String {
        "^" + g.map { $0 == "*" ? ".*" : NSRegularExpression.escapedPattern(for: String($0)) }.joined() + "$"
    }

    // MARK: 按网站分组

    /// 规则 → 显示用的网站名，例如 *://*.bilibili.com/* → bilibili.com
    static func siteLabel(_ raw: String) -> String {
        let p = raw.trimmingCharacters(in: .whitespaces)
        if p.isEmpty || p == "*" || p == "<all_urls>" || p == "*://*/*" || p == "http*://*/*" { return allSitesLabel }
        if p.count > 2, p.hasPrefix("/"), p.hasSuffix("/") { return "正则规则" }
        var host = p
        if let r = p.range(of: "://") {
            let rest = p[r.upperBound...]
            host = String(rest.prefix { $0 != "/" })
        } else if let slash = p.firstIndex(of: "/") {
            host = String(p[..<slash])
        }
        host = host.lowercased()
        while host.hasPrefix("*.") { host.removeFirst(2) }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
        if host.isEmpty || host == "*" { return allSitesLabel }
        return host
    }

    static let allSitesLabel = "所有网站"

    /// 网站名 → 脚本列表（一个脚本可以出现在多个网站下）
    func grouped() -> [ScriptGroup] {
        var dict: [String: [UserScript]] = [:]
        for sc in scripts {
            let labels = sc.matches.isEmpty ? [ScriptStore.allSitesLabel] : Array(Set(sc.matches.map(ScriptStore.siteLabel)))
            for l in labels { dict[l, default: []].append(sc) }
        }
        return dict.keys.sorted { a, b in
            if a == ScriptStore.allSitesLabel { return true }
            if b == ScriptStore.allSitesLabel { return false }
            return a < b
        }.map { ScriptGroup(site: $0, scripts: dict[$0] ?? []) }
    }

    /// 用户输入的网站 → @match 规则（直接写域名时补成 *://*.域名/*）
    static func normalizeSite(_ input: String) -> String {
        var t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return t }
        if t.contains("://") || (t.hasPrefix("/") && t.hasSuffix("/") && t.count > 2) || t == "*" || t == "<all_urls>" { return t }
        if let slash = t.firstIndex(of: "/") { t = String(t[..<slash]) }
        while t.hasPrefix("*.") { t.removeFirst(2) }
        if t.lowercased().hasPrefix("www.") { t.removeFirst(4) }
        return "*://*." + t + "/*"
    }

    // MARK: 改写 ==UserScript== 头

    /// 用脚本当前的名称、网站、运行时机重写代码里的 ==UserScript== 头（没有头就原样返回）
    static func rewriteHeader(_ s: UserScript) -> String {
        var lines = s.code.components(separatedBy: "\n")
        guard let a = lines.firstIndex(where: { $0.contains("==UserScript==") && !$0.contains("==/UserScript==") }),
              let b = lines[(a + 1)...].firstIndex(where: { $0.contains("==/UserScript==") }) else { return s.code }
        let managed: Set<String> = ["@name", "@match", "@include", "@exclude", "@exclude-match", "@run-at", "@noframes"]
        var kept: [String] = []
        for line in lines[(a + 1)..<b] {
            var t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("//") { t = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            let key = String(t.prefix { !$0.isWhitespace }).lowercased()
            if managed.contains(key) || key.hasPrefix("@name:") { continue }
            kept.append(line)
        }
        func meta(_ k: String, _ v: String) -> String {
            "// " + k.padding(toLength: max(13, k.count + 1), withPad: " ", startingAt: 0) + v
        }
        var block = [meta("@name", s.name)]
        block += kept
        block += s.matches.map { meta("@match", $0) }
        block += s.excludes.map { meta("@exclude", $0) }
        block.append(meta("@run-at", s.runAt.rawValue))
        if !s.allFrames { block.append("// @noframes") }
        lines.replaceSubrange((a + 1)..<b, with: block)
        return lines.joined(separator: "\n")
    }

    // MARK: 解析 ==UserScript== 头

    static func parseMeta(_ code: String) -> ScriptMeta? {
        guard let start = code.range(of: "==UserScript=="),
              let end = code.range(of: "==/UserScript==", range: start.upperBound..<code.endIndex) else { return nil }
        var m = ScriptMeta()
        let block = code[start.upperBound..<end.lowerBound]
        for line in block.split(whereSeparator: \.isNewline) {
            var t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("//") else { continue }
            t = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("@") else { continue }
            let parts = t.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            let key = String(parts[0]).lowercased()
            let val = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "@name": if m.name == nil { m.name = val }
            case "@name:zh-cn", "@name:zh": m.name = val
            case "@namespace": m.namespace = val
            case "@version": m.version = val
            case "@description": if m.desc == nil { m.desc = val }
            case "@description:zh-cn", "@description:zh": m.desc = val
            case "@match", "@include": if !val.isEmpty { m.matches.append(val) }
            case "@exclude", "@exclude-match": if !val.isEmpty { m.excludes.append(val) }
            case "@run-at":
                if val.contains("start") { m.runAt = .start }
                else if val.contains("idle") { m.runAt = .idle }
                else if val.contains("end") || val.contains("body") { m.runAt = .end }
            case "@noframes": m.noframes = true
            default: break
            }
        }
        return m
    }

    // MARK: 生成注入代码

    static func jsString(_ s: String) -> String {
        if let d = try? JSONEncoder().encode(s), let str = String(data: d, encoding: .utf8) { return str }
        return "\"\""
    }

    static func jsArray(_ a: [String]) -> String {
        "[" + a.map(jsString).joined(separator: ",") + "]"
    }

    /// 包装成可注入的代码：检查网址是否匹配、提供 GM_* 接口、按 run-at 时机运行
    func wrapperSource(_ s: UserScript, runNow: Bool = false) -> String {
        let id = s.id.uuidString
        let include = ScriptStore.jsArray(s.matches.map(ScriptStore.regex(for:)))
        let exclude = ScriptStore.jsArray(s.excludes.map(ScriptStore.regex(for:)))
        let info = "{script:{name:\(ScriptStore.jsString(s.name)),namespace:\(ScriptStore.jsString(s.namespace)),version:\(ScriptStore.jsString(s.version)),description:\(ScriptStore.jsString(s.desc))},scriptHandler:'K专用',version:'1.0'}"
        let runAt = runNow ? "now" : s.runAt.rawValue
        return """
        (function(){
        var __id=\(ScriptStore.jsString(id)), __name=\(ScriptStore.jsString(s.name));
        var __inc=\(include), __exc=\(exclude);
        var __href=String(location.href).split('#')[0];
        function __t(a){for(var i=0;i<a.length;i++){try{if(new RegExp(a[i],'i').test(__href))return true;}catch(e){}}return false;}
        if(__t(__exc))return;
        if(__inc.length&&!__t(__inc))return;
        function __post(m){try{window.webkit.messageHandlers.evgm.postMessage(m);}catch(e){}}
        window.__evGMcbs=window.__evGMcbs||{};
        window.__evGMcb=window.__evGMcb||function(cb,r){var d=window.__evGMcbs[cb];delete window.__evGMcbs[cb];if(!d)return;
          var resp={readyState:4,status:r.status,statusText:r.statusText||'',responseText:r.text||'',response:r.text||'',responseHeaders:r.headers||'',finalUrl:r.url||d.url,context:d.context};
          if(d.responseType==='json'){try{resp.response=JSON.parse(r.text);}catch(e){resp.response=null;}}
          try{if(r.error){(d.onerror||function(){})(resp);}else{(d.onload||function(){})(resp);}(d.onloadend||function(){})(resp);}catch(e){console.error(e);}};
        var __vals=\(valuesObjectLiteral(s.id));
        var GM_info=\(info);
        var unsafeWindow=window;
        function GM_getValue(k,d){return Object.prototype.hasOwnProperty.call(__vals,k)?__vals[k]:d;}
        function GM_setValue(k,v){__vals[k]=v;__post({op:'setValue',id:__id,key:String(k),value:JSON.stringify(v===undefined?null:v)});}
        function GM_deleteValue(k){delete __vals[k];__post({op:'deleteValue',id:__id,key:String(k)});}
        function GM_listValues(){return Object.keys(__vals);}
        function GM_addStyle(css){var st=document.createElement('style');st.textContent=css;(document.head||document.documentElement).appendChild(st);return st;}
        function GM_addElement(a,b,c){var parent=a,tag=b,attrs=c;if(typeof a==='string'){parent=document.head||document.body||document.documentElement;tag=a;attrs=b;}var el=document.createElement(tag);for(var k in (attrs||{})){if(k==='textContent')el.textContent=attrs[k];else el.setAttribute(k,attrs[k]);}parent.appendChild(el);return el;}
        function GM_xmlhttpRequest(d){var cb='cb'+Date.now()+Math.random().toString(36).slice(2);window.__evGMcbs[cb]=d;
          var data=d.data;if(data!=null&&typeof data!=='string'){try{data=(data instanceof URLSearchParams)?data.toString():JSON.stringify(data);}catch(e){data=String(data);}}
          __post({op:'xhr',cb:cb,method:(d.method||'GET').toUpperCase(),url:new URL(d.url,location.href).href,headers:d.headers||{},data:data==null?null:data,timeout:d.timeout||0,anonymous:!!d.anonymous});
          return {abort:function(){delete window.__evGMcbs[cb];}};}
        function GM_openInTab(u){__post({op:'open',url:new URL(u,location.href).href});return {close:function(){}};}
        function GM_setClipboard(t){__post({op:'clipboard',text:String(t)});}
        function GM_notification(t,title){var text=typeof t==='string'?t:((t&&t.text)||'');__post({op:'notify',text:(title?title+'：':'')+text});}
        function GM_log(){try{console.log.apply(console,arguments);}catch(e){}}
        function GM_registerMenuCommand(){return 0;}
        function GM_unregisterMenuCommand(){}
        function GM_getResourceText(){return '';}
        function GM_getResourceURL(){return '';}
        var GM={info:GM_info,getValue:function(k,d){return Promise.resolve(GM_getValue(k,d));},setValue:function(k,v){GM_setValue(k,v);return Promise.resolve();},
          deleteValue:function(k){GM_deleteValue(k);return Promise.resolve();},listValues:function(){return Promise.resolve(GM_listValues());},
          addStyle:GM_addStyle,addElement:GM_addElement,setClipboard:GM_setClipboard,notification:GM_notification,openInTab:GM_openInTab,registerMenuCommand:GM_registerMenuCommand,
          xmlHttpRequest:function(d){return new Promise(function(res,rej){var o=Object.assign({},d,{onload:function(r){d.onload&&d.onload(r);res(r);},onerror:function(r){d.onerror&&d.onerror(r);rej(r);}});GM_xmlhttpRequest(o);});}};
        function __run(){try{(function(){
        \(s.code)
        }).call(window);}catch(e){console.error('[脚本 '+__name+']',e);__post({op:'error',id:__id,message:String((e&&e.stack)||e)});}}
        var __at=\(ScriptStore.jsString(runAt));
        if(__at==='document-idle'){if(document.readyState==='complete'){setTimeout(__run,0);}else{window.addEventListener('load',function(){setTimeout(__run,0);});}}
        else{__run();}
        })();
        """
    }
}

// MARK: - 原生网络请求（GM_xmlhttpRequest 和 AI 抓取网页用，可跨域、带上网页里的登录 Cookie）

struct NativeResponse {
    var status: Int = 0
    var statusText = ""
    var headers: [String: String] = [:]
    var text = ""
    var finalURL = ""
    var error: String?

    var headerText: String {
        headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
    }
}

enum NativeHTTP {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static func cookies(for url: URL, store: WKHTTPCookieStore?) async -> [HTTPCookie] {
        guard let store = store, let host = url.host?.lowercased() else { return [] }
        let all: [HTTPCookie] = await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                store.getAllCookies { cont.resume(returning: $0) }
            }
        }
        return all.filter { c in
            var d = c.domain.lowercased()
            if d.hasPrefix(".") { d.removeFirst() }
            let domainOK = host == d || host.hasSuffix("." + d)
            let pathOK = url.path.isEmpty || url.path.hasPrefix(c.path)
            let secureOK = !c.isSecure || url.scheme == "https"
            let notExpired = c.expiresDate.map { $0 > Date() } ?? true
            return domainOK && pathOK && secureOK && notExpired
        }
    }

    static func request(_ urlString: String, method: String = "GET", headers: [String: String] = [:],
                        body: String? = nil, timeout: Double = 30,
                        cookieStore: WKHTTPCookieStore? = nil, referer: String? = nil) async -> NativeResponse {
        guard let url = URL(string: urlString) else { return NativeResponse(error: "网址不正确") }
        var req = URLRequest(url: url, timeoutInterval: timeout > 0 ? timeout : 30)
        req.httpMethod = method
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let r = referer { req.setValue(r, forHTTPHeaderField: "Referer") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let b = body { req.httpBody = b.data(using: .utf8) }
        let jar = await cookies(for: url, store: cookieStore)
        if !jar.isEmpty, req.value(forHTTPHeaderField: "Cookie") == nil {
            for (k, v) in HTTPCookie.requestHeaderFields(with: jar) { req.setValue(v, forHTTPHeaderField: k) }
        }
        do {
            let (data, resp) = try await SSHManager.urlSession.data(for: req, delegate: TLSTrust.Delegate())
            var r = NativeResponse()
            if let h = resp as? HTTPURLResponse {
                r.status = h.statusCode
                r.statusText = HTTPURLResponse.localizedString(forStatusCode: h.statusCode)
                for (k, v) in h.allHeaderFields { r.headers["\(k)".lowercased()] = "\(v)" }
            }
            r.finalURL = resp.url?.absoluteString ?? urlString
            r.text = decodeText(data, contentType: r.headers["content-type"])
            return r
        } catch {
            return NativeResponse(error: TLSTrust.describe(error))
        }
    }

    /// 按 charset 解码（国内很多网站是 GBK）
    static func decodeText(_ data: Data, contentType: String?) -> String {
        if let ct = contentType?.lowercased(), let r = ct.range(of: "charset=") {
            let name = ct[r.upperBound...].split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: enc) { return s }
            }
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb)) { return s }
        return String(decoding: data, as: UTF8.self)
    }
}

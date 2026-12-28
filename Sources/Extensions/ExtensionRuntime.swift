import Foundation
import WebKit

// MARK: - kzext:// 资源加载（chrome.runtime.getURL 用）

final class ExtensionSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "kzext"

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let host = url.host else { task.didFailWithError(err("bad url")); return }
        let path = String(url.path.dropFirst())   // 去掉开头的 /
        guard let data = ExtensionStore.shared.resourceData(ext: host, path: path) else {
            task.didFailWithError(err("not found")); return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mime(path),
                                                  "Access-Control-Allow-Origin": "*",
                                                  "Cache-Control": "no-cache"])!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    private func err(_ s: String) -> Error { NSError(domain: "kzext", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

    private func mime(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - chrome API 垫片 + 内容脚本包装

enum ExtensionRuntime {
    /// chrome.storage 的持久化（跨网站全局，存在 UserDefaults）
    static func storageDict(_ id: String) -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: "extstore." + id) as? [String: String]) ?? [:]
    }
    static func setStorage(_ id: String, key: String, json: String?) {
        var d = storageDict(id)
        if let json { d[key] = json } else { d.removeValue(forKey: key) }
        UserDefaults.standard.set(d, forKey: "extstore." + id)
    }

    static func jsString(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\\": o += "\\\\"
            case "\"": o += "\\\""
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\u{2028}": o += "\\u2028"
            case "\u{2029}": o += "\\u2029"
            case "<": o += "\\u003c"
            default:
                if u.value < 0x20 { o += String(format: "\\u%04x", u.value) }
                else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }

    static func matchRegexes(_ matches: [String]) -> [String] {
        // <all_urls> / *://*/* / * 视为匹配所有
        if matches.isEmpty || matches.contains(where: { $0 == "<all_urls>" || $0 == "*" || $0 == "*://*/*" }) { return [] }
        return matches.map { ScriptStore.regex(for: $0) }
    }

    /// 生成注入到页面的脚本
    static func wrapper(ext: InstalledExtension, script s: ExtScript) -> String {
        let inc = "[" + matchRegexes(s.matches).map(jsString).joined(separator: ",") + "]"
        let exc = "[" + matchRegexes(s.excludeMatches).map(jsString).joined(separator: ",") + "]"
        let base = "kzext://\(ext.id)/"
        var storeObj = "{"
        storeObj += storageDict(ext.id).map { "\(jsString($0.key)):\(jsString($0.value))" }.joined(separator: ",")
        storeObj += "}"
        let i18nObj = "{" + ext.i18n.map { "\(jsString($0.key.lowercased())):\(jsString($0.value))" }.joined(separator: ",") + "}"
        let css = s.css.isEmpty ? "" : "try{var __s=document.createElement('style');__s.textContent=\(jsString(s.css));(document.head||document.documentElement).appendChild(__s);}catch(e){}"
        return """
        (function(){
        try{
        var __inc=\(inc),__exc=\(exc),__href=String(location.href);
        function __t(a){for(var i=0;i<a.length;i++){try{if(new RegExp(a[i],'i').test(__href))return true;}catch(e){}}return false;}
        if(__t(__exc))return;
        if(__inc.length&&!__t(__inc))return;
        }catch(e){return;}
        \(css)
        var __extId=\(jsString(ext.id)),__base=\(jsString(base));
        var __store=\(storeObj),__msgs=\(i18nObj);
        function __post(m){try{window.webkit.messageHandlers.evext.postMessage(m);}catch(e){}}
        function __getURL(p){p=String(p||'');if(p.charAt(0)==='/')p=p.slice(1);return __base+p;}
        function __area(){var mem={};return {
          get:function(keys,cb){var out={};
            if(keys==null){for(var k in __store){try{out[k]=JSON.parse(__store[k]);}catch(e){}}}
            else{var list=(typeof keys==='string')?[keys]:(Array.isArray(keys)?keys:Object.keys(keys));
              for(var i=0;i<list.length;i++){var kk=list[i];
                if(Object.prototype.hasOwnProperty.call(__store,kk)){try{out[kk]=JSON.parse(__store[kk]);}catch(e){}}
                else if(keys&&typeof keys==='object'&&!Array.isArray(keys))out[kk]=keys[kk];}}
            if(cb){cb(out);return;}return Promise.resolve(out);},
          set:function(obj,cb){for(var k in obj){var v=JSON.stringify(obj[k]);__store[k]=v;__post({op:'set',id:__extId,key:k,value:v});}
            if(cb){cb();return;}return Promise.resolve();},
          remove:function(keys,cb){var list=(typeof keys==='string')?[keys]:keys;for(var i=0;i<list.length;i++){delete __store[list[i]];__post({op:'set',id:__extId,key:list[i],value:null});}
            if(cb){cb();return;}return Promise.resolve();},
          clear:function(cb){for(var k in __store){delete __store[k];__post({op:'set',id:__extId,key:k,value:null});}if(cb){cb();return;}return Promise.resolve();},
          onChanged:{addListener:function(){},removeListener:function(){}}
        };}
        var __storage={local:__area(),sync:__area(),session:__area(),onChanged:{addListener:function(){},removeListener:function(){}}};
        function __noop(){}
        var __evt={addListener:__noop,removeListener:__noop,hasListener:function(){return false;}};
        var chrome=window.chrome||{};
        chrome.runtime=chrome.runtime||{};
        chrome.runtime.getURL=__getURL;chrome.runtime.id=__extId;
        chrome.runtime.getManifest=function(){return {name:'',version:''};};
        chrome.runtime.sendMessage=function(){var cb=arguments[arguments.length-1];if(typeof cb==='function')cb(undefined);return Promise.resolve(undefined);};
        chrome.runtime.onMessage=__evt;chrome.runtime.onInstalled=__evt;chrome.runtime.onConnect=__evt;
        chrome.runtime.connect=function(){return {postMessage:__noop,onMessage:__evt,onDisconnect:__evt,disconnect:__noop};};
        chrome.runtime.getPlatformInfo=function(cb){var i={os:'ios',arch:'arm64'};if(cb){cb(i);return;}return Promise.resolve(i);};
        chrome.runtime.lastError=null;chrome.runtime.openOptionsPage=function(cb){if(cb)cb();};
        chrome.extension=chrome.extension||{};chrome.extension.getURL=__getURL;
        chrome.storage=__storage;
        chrome.i18n=chrome.i18n||{};
        chrome.i18n.getMessage=function(k){var v=__msgs[String(k).toLowerCase()];return v==null?'':v;};
        chrome.i18n.getUILanguage=function(){return navigator.language||'zh-CN';};
        chrome.action=chrome.action||{onClicked:__evt,setIcon:__noop,setBadgeText:__noop,setTitle:__noop};
        chrome.browserAction=chrome.action;chrome.pageAction=chrome.action;
        chrome.tabs=chrome.tabs||{query:function(q,cb){var t=[{id:0,active:true,url:location.href,title:document.title}];if(cb){cb(t);return;}return Promise.resolve(t);},
          sendMessage:function(){var cb=arguments[arguments.length-1];if(typeof cb==='function')cb(undefined);return Promise.resolve(undefined);},
          create:function(o,cb){try{if(o&&o.url)window.open(o.url,'_blank');}catch(e){}if(cb)cb({});},onUpdated:__evt,onActivated:__evt};
        chrome.permissions=chrome.permissions||{contains:function(p,cb){if(cb){cb(true);return;}return Promise.resolve(true);},request:function(p,cb){if(cb){cb(true);return;}return Promise.resolve(true);}};
        chrome.scripting=chrome.scripting||{executeScript:function(){return Promise.resolve([]);},insertCSS:function(){return Promise.resolve();}};
        chrome.declarativeNetRequest=chrome.declarativeNetRequest||{};
        chrome.contextMenus=chrome.contextMenus||{create:function(){return 0;},remove:__noop,removeAll:function(cb){if(cb)cb();},onClicked:__evt};
        chrome.notifications=chrome.notifications||{create:function(){var cb=arguments[arguments.length-1];if(typeof cb==='function')cb('');},clear:__noop,onClicked:__evt};
        chrome.alarms=chrome.alarms||{create:__noop,clear:function(n,cb){if(cb)cb(true);},clearAll:function(cb){if(cb)cb(true);},get:function(n,cb){if(cb)cb(null);},getAll:function(cb){if(cb)cb([]);},onAlarm:__evt};
        chrome.webRequest=chrome.webRequest||{onBeforeRequest:__evt,onBeforeSendHeaders:__evt,onHeadersReceived:__evt,onCompleted:__evt,onErrorOccurred:__evt};
        window.chrome=chrome;
        if(typeof window.browser==='undefined'){try{window.browser=chrome;}catch(e){}}
        function __run(){try{(function(){
        \(s.code)
        }).call(window);}catch(e){try{console.error('[扩展 \(ext.name)]',e);}catch(_){}}}
        var __at=\(jsString(s.runAt));
        if(__at==='document_idle'){if(document.readyState==='complete'||document.readyState==='interactive'){__run();}else{window.addEventListener('DOMContentLoaded',__run);}}
        else{__run();}
        })();
        """
    }
}

import Foundation
import WebKit
import ExtensionImport

/// 安全防护（强化模式）：不改内核，而是砍掉漏洞利用链常用的能力 + 挡恶意域名。
/// 真正修 WebKit 内核漏洞只能靠把 iOS 更新到最新版本。
@MainActor
final class Hardening: ObservableObject {
    static let shared = Hardening()

    @Published var lockdown: Bool {   // 总开关
        didSet { UserDefaults.standard.set(lockdown, forKey: "sec.lockdown"); changed() }
    }
    @Published var blockMalware: Bool {  // 内置恶意/挂马域名拦截
        didSet { UserDefaults.standard.set(blockMalware, forKey: "sec.malware"); ExtensionStore.shared.compileBlockers() }
    }
    @Published var fraudWarning: Bool {  // 系统欺诈网站警告
        didSet { UserDefaults.standard.set(fraudWarning, forKey: "sec.fraud") }
    }
    weak var web: WebController?

    private init() {
        let d = UserDefaults.standard
        lockdown = d.bool(forKey: "sec.lockdown")
        blockMalware = d.object(forKey: "sec.malware") == nil ? true : d.bool(forKey: "sec.malware")
        fraudWarning = d.object(forKey: "sec.fraud") == nil ? true : d.bool(forKey: "sec.fraud")
    }

    private func changed() {
        web?.reinstallExtensionScripts()
        ExtensionStore.shared.compileBlockers()
    }

    /// 配置 WKWebView 的安全相关开关（在 makeWebView 里调）
    func configure(_ prefs: WKPreferences) {
        prefs.isFraudulentWebsiteWarningEnabled = fraudWarning
    }

    /// 文档开始时注入的强化脚本：禁用漏洞利用常用原语
    var injectedJS: String? {
        guard lockdown else { return nil }
        return """
        (function(){
        'use strict';
        function hardDelete(o,k){try{Object.defineProperty(o,k,{get:function(){return undefined;},configurable:false});}catch(e){try{delete o[k];}catch(_){}}}
        try{
        // 1) WebAssembly：堆喷射/JIT 利用常用，禁用
        hardDelete(window,'WebAssembly');
        // 2) 共享内存 + 原子操作：高精度计时/竞态利用，禁用
        hardDelete(window,'SharedArrayBuffer');
        hardDelete(window,'Atomics');
        // 3) performance.now 加抖动，削弱时间侧信道（Spectre 类）
        try{var _p=window.performance,_n=_p&&_p.now?_p.now.bind(_p):null;
          if(_n){var round=function(t){return Math.floor(t/1)*1 + (Math.random()<0.5?0:0.5);};
          Object.defineProperty(_p,'now',{value:function(){return Math.round(_n());},configurable:false});}}catch(e){}
        // 4) 关闭 WebGL（ANGLE/驱动层漏洞、也用于指纹和堆操作）
        try{var _gc=HTMLCanvasElement.prototype.getContext;
          HTMLCanvasElement.prototype.getContext=function(type){
            if(typeof type==='string'&&type.toLowerCase().indexOf('webgl')>=0)return null;
            if(typeof type==='string'&&type.toLowerCase().indexOf('webgpu')>=0)return null;
            return _gc.apply(this,arguments);};}catch(e){}
        hardDelete(window,'OffscreenCanvas');
        hardDelete(navigator,'gpu'); // WebGPU
        // 5) 降低计时器精度上限
        try{var _dn=Date.now;Date.now=function(){return Math.floor(_dn()/2)*2;};}catch(e){}
        }catch(e){}
        })();
        """
    }

    /// 内置的恶意 / 挂马 / 漏洞工具包域名拦截（转成内容拦截规则）。保守起见只挡高风险模式。
    var malwareBlockerJSON: String? {
        guard lockdown || blockMalware else { return nil }
        let list = """
        ! 已知高风险：挂马/漏洞工具包/恶意广告常用域名与路径模式
        ||exploit.*^$subdocument
        ||exploitkit.*^
        /gootloader*/
        /angler_ek*/
        /rig_ek*/
        ||malvertising.*^
        ||coinhive.com^
        ||coin-hive.com^
        ||cryptonight.*^
        ||webminepool.com^
        ||crypto-loot.com^
        ||jsecoin.com^
        ||*.ssl-fake-*^
        ||browser-exploit*^
        """
        let r = FilterListConverter.convert(list)
        return r.json.isEmpty || r.count == 0 ? nil : r.json
    }
}

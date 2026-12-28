import Foundation
import Security

/// HTTPS 证书处理：默认和 Safari 一样校验证书；可以对某个网站「仍然访问」，或在设置里全部忽略（测试、抓包证书、自签名证书）
enum TLSTrust {
    private static let lock = NSLock()
    private static var _exceptions: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "tls.exceptions") ?? [])

    /// 忽略所有证书错误
    static var allowAll: Bool {
        get { UserDefaults.standard.bool(forKey: "tls.allowInvalid") }
        set { UserDefaults.standard.set(newValue, forKey: "tls.allowInvalid") }
    }

    static var exceptions: [String] {
        lock.lock(); defer { lock.unlock() }
        return _exceptions.sorted()
    }

    static func addException(_ host: String) {
        lock.lock()
        _exceptions.insert(host.lowercased())
        UserDefaults.standard.set(Array(_exceptions), forKey: "tls.exceptions")
        lock.unlock()
    }

    static func removeException(_ host: String) {
        lock.lock()
        _exceptions.remove(host.lowercased())
        UserDefaults.standard.set(Array(_exceptions), forKey: "tls.exceptions")
        lock.unlock()
    }

    static func clearExceptions() {
        lock.lock()
        _exceptions = []
        UserDefaults.standard.removeObject(forKey: "tls.exceptions")
        lock.unlock()
    }

    static func isAllowed(_ host: String) -> Bool {
        if allowAll { return true }
        lock.lock(); defer { lock.unlock() }
        return _exceptions.contains(host.lowercased())
    }

    /// 处理服务器证书校验
    static func evaluate(_ challenge: URLAuthenticationChallenge, force: Bool = false) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        if SecTrustEvaluateWithError(trust, nil) { return (.performDefaultHandling, nil) }
        if force || isAllowed(challenge.protectionSpace.host) {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }

    static let certErrorCodes: Set<Int> = [
        NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired,
    ]

    static func isTLSError(_ e: Error) -> Bool {
        let ns = e as NSError
        return ns.domain == NSURLErrorDomain && certErrorCodes.contains(ns.code)
    }

    static func failingURL(_ e: Error) -> URL? {
        let ns = e as NSError
        return ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            ?? (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
    }

    /// 网络错误的中文说明
    static func describe(_ e: Error) -> String {
        let ns = e as NSError
        guard ns.domain == NSURLErrorDomain else { return e.localizedDescription }
        switch ns.code {
        case NSURLErrorSecureConnectionFailed:
            return "HTTPS 握手失败（TLS 错误）：通常是证书无效（自签名、过期、域名不符、抓包工具的证书），或服务器只支持很旧的 TLS 版本"
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot:
            return "服务器证书不受信任（自签名或未知的根证书）"
        case NSURLErrorServerCertificateHasBadDate: return "服务器证书已过期"
        case NSURLErrorServerCertificateNotYetValid: return "服务器证书还没到生效时间（也可能是手机时间不对）"
        case NSURLErrorClientCertificateRequired: return "服务器要求客户端证书"
        case NSURLErrorClientCertificateRejected: return "服务器拒绝了客户端证书"
        case NSURLErrorTimedOut: return "连接超时"
        case NSURLErrorCannotFindHost: return "找不到服务器（域名解析失败）"
        case NSURLErrorCannotConnectToHost: return "连不上服务器（端口没开或被拒绝）"
        case NSURLErrorNetworkConnectionLost: return "网络连接中断"
        case NSURLErrorNotConnectedToInternet: return "没有网络"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: return "系统要求使用 HTTPS"
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL: return "网址不对"
        case NSURLErrorDNSLookupFailed: return "域名解析失败"
        default: return e.localizedDescription
        }
    }

    /// 给 URLSession 用的任务代理
    final class Delegate: NSObject, URLSessionTaskDelegate {
        let force: Bool
        init(force: Bool = false) { self.force = force }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let r = TLSTrust.evaluate(challenge, force: force)
            completionHandler(r.0, r.1)
        }
    }
}

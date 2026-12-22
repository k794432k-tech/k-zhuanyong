import SwiftUI
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

/// 可选的目标语言
struct TranslateLanguage: Identifiable, Hashable {
    let id: String
    let name: String
    init(_ id: String, _ name: String) { self.id = id; self.name = name }
}

enum TranslateLanguages {
    static let all: [TranslateLanguage] = [
        TranslateLanguage("zh-Hans", "简体中文"),
        TranslateLanguage("zh-Hant", "繁體中文"),
        TranslateLanguage("en", "English"),
        TranslateLanguage("ja", "日本語"),
        TranslateLanguage("ko", "한국어"),
        TranslateLanguage("fr", "Français"),
        TranslateLanguage("de", "Deutsch"),
        TranslateLanguage("es", "Español"),
        TranslateLanguage("ru", "Русский"),
        TranslateLanguage("th", "ไทย"),
        TranslateLanguage("vi", "Tiếng Việt"),
    ]

    static func name(_ id: String) -> String {
        all.first { $0.id == id }?.name ?? id
    }
}

enum TranslateStatus: Equatable {
    case off, translating, on
}

/// 翻译状态（网页里的原文/译文替换由注入脚本完成，这里负责取文字、调用系统翻译、写回）
final class PageTranslator: ObservableObject {
    @Published var status: TranslateStatus = .off
    @Published var target: String {
        didSet { UserDefaults.standard.set(target, forKey: "ev.trTarget") }
    }
    /// 变化时触发一次系统翻译任务
    @Published var requestToken = 0
    @Published var message: String?

    /// 检测到的网页语言（NLLanguage 的 rawValue，例如 en / ja / zh-Hans）
    var source: String?

    weak var web: WebController?

    var queue: [(id: Int, text: String)] = []
    var busy = false
    /// 每次重新开始/显示原文/换页都会变，旧任务看到后自动停止
    var generation = 0

    init() {
        target = UserDefaults.standard.string(forKey: "ev.trTarget") ?? "zh-Hans"
    }

    static var isSupported: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    // MARK: - 对外

    /// 翻译整页（可指定目标语言）
    func start(target newTarget: String? = nil) {
        guard PageTranslator.isSupported else {
            message = "网页翻译使用系统自带翻译，需要 iOS 18 或更新的系统"
            return
        }
        let changed = newTarget != nil && newTarget != target
        if let t = newTarget { target = t }
        if status != .off && !changed { return }

        generation += 1
        busy = false
        queue = []
        source = nil
        status = .translating
        // 换目标语言时先还原再翻
        web?.webView.evaluateJavaScript("window.__ev && (__ev.trRestore(), __ev.trStart());", completionHandler: nil)
        collectAndRun(first: true)
    }

    /// 显示原文
    func showOriginal() {
        generation += 1
        busy = false
        queue = []
        status = .off
        web?.webView.evaluateJavaScript("window.__ev && __ev.trRestore();", completionHandler: nil)
    }

    /// 打开新页面时
    func pageWillChange() {
        generation += 1
        busy = false
        queue = []
        source = nil
    }

    /// 切换标签页：停止正在进行的翻译，新标签页默认显示原文
    func tabSwitched() {
        generation += 1
        busy = false
        queue = []
        source = nil
        status = .off
    }

    /// 新页面加载完：之前在翻译就继续翻（和 Safari 一样）
    func pageDidLoad() {
        guard status != .off else { return }
        status = .translating
        web?.webView.evaluateJavaScript("window.__ev && __ev.trStart();", completionHandler: nil)
        collectAndRun(first: true)
    }

    /// 网页里出现了新文字
    func pageHasNewText() {
        guard status != .off, !busy else { return }
        collectAndRun(first: false)
    }

    // MARK: - 收集文字

    func collectAndRun(first: Bool) {
        guard let web = web else { return }
        let gen = generation
        busy = true
        web.webView.evaluateJavaScript("window.__ev ? (__ev.trStart(), __ev.trCollect(400)) : '[]'") { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self = self, gen == self.generation else { return }
                var items: [(id: Int, text: String)] = []
                if let str = result as? String,
                   let data = str.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for d in arr {
                        if let id = d["id"] as? Int, let t = d["text"] as? String, !t.isEmpty {
                            items.append((id, t))
                        }
                    }
                }
                self.handleCollected(items, first: first)
            }
        }
    }

    private func handleCollected(_ items: [(id: Int, text: String)], first: Bool) {
        guard !items.isEmpty else {
            // 没有（更多）要翻的文字：保持翻译开启，等页面出现新文字
            busy = false
            status = .on
            return
        }

        // 检测网页语言
        if source == nil {
            let sample = items.prefix(150).map { $0.text }.joined(separator: "\n")
            let rec = NLLanguageRecognizer()
            rec.processString(String(sample.prefix(4000)))
            source = rec.dominantLanguage?.rawValue
            if first, let s = source, s == target {
                busy = false
                web?.webView.evaluateJavaScript("window.__ev && __ev.trRestore();", completionHandler: nil)
                status = .off
                message = "这个页面已经是\(TranslateLanguages.name(target))"
                return
            }
        }

        // 已经是目标语言的句子不用翻
        let rec = NLLanguageRecognizer()
        let todo = items.filter { item in
            guard item.text.count >= 6 else { return true }
            rec.reset()
            rec.processString(item.text)
            return rec.dominantLanguage?.rawValue != target
        }

        guard !todo.isEmpty else {
            // 这批都不用翻，继续看还有没有
            collectAndRun(first: false)
            return
        }
        queue = todo
        requestToken += 1   // 触发 translationTask
    }

    /// 写回网页
    func apply(_ pairs: [[String: Any]]) {
        guard !pairs.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: pairs),
              let json = String(data: data, encoding: .utf8) else { return }
        web?.webView.evaluateJavaScript("window.__ev && __ev.trApply(\(json));", completionHandler: nil)
    }

    func clearPending() {
        web?.webView.evaluateJavaScript("window.__ev && __ev.trClearPending();", completionHandler: nil)
    }
}

// MARK: - 系统翻译（iOS 18+）

#if canImport(Translation)
@available(iOS 18.0, *)
extension PageTranslator {
    @MainActor
    func run(session: TranslationSession) async {
        let gen = generation
        let items = queue
        queue = []
        guard !items.isEmpty else { busy = false; return }
        busy = true

        var failure: Error?
        var index = 0
        let chunkSize = 60
        while index < items.count {
            if gen != generation || Task.isCancelled { break }
            let chunk = items[index..<min(index + chunkSize, items.count)]
            index += chunkSize
            let requests = chunk.map {
                TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id))
            }
            do {
                let responses = try await session.translations(from: requests)
                guard gen == generation else { break }
                let pairs: [[String: Any]] = responses.compactMap { r -> [String: Any]? in
                    guard let s = r.clientIdentifier, let id = Int(s) else { return nil }
                    return ["id": id, "t": r.targetText]
                }
                apply(pairs)
                if status == .translating { status = .on }   // 第一批出来就算翻译好了
            } catch {
                failure = error
                break
            }
        }

        guard gen == generation else { return }   // 已经换页/显示原文，旧任务作废
        busy = false

        if let e = failure {
            clearPending()
            if status == .translating {
                status = .off
                web?.webView.evaluateJavaScript("window.__ev && __ev.trRestore();", completionHandler: nil)
            }
            if !(e is CancellationError) {
                message = "翻译失败：\(e.localizedDescription)\n\n如果提示需要下载语言，请在弹出的窗口里下载，或到「设置 → 通用 → 语言与地区 → 翻译语言」下载。"
            }
            return
        }
        if Task.isCancelled { clearPending(); return }

        status = .on
        // 继续翻剩下的（一次最多收集 400 段）
        collectAndRun(first: false)
    }
}

@available(iOS 18.0, *)
private struct TranslationHost18: ViewModifier {
    @ObservedObject var translator: PageTranslator
    @State private var config: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .translationTask(config) { session in
                await translator.run(session: session)
            }
            .onChange(of: translator.requestToken) { _ in
                let src = translator.source.map { Locale.Language(identifier: $0) }
                let tgt = Locale.Language(identifier: translator.target)
                if var c = config, c.source == src, c.target == tgt {
                    c.invalidate()   // 同样的语言对：让任务再跑一次
                    config = c
                } else {
                    config = TranslationSession.Configuration(source: src, target: tgt)
                }
            }
    }
}
#endif

/// 挂在主界面上，系统翻译需要依附一个视图（下载语言的弹窗也从这里弹出）
struct TranslationHost: ViewModifier {
    @ObservedObject var translator: PageTranslator

    @ViewBuilder
    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(TranslationHost18(translator: translator))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

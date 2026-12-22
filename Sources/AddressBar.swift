import SwiftUI
import UIKit

/// 顶部地址栏：显示当前网址，点一下全选可直接改，回车/前往打开
struct AddressBar: View {
    @ObservedObject var store: ConfigStore
    @ObservedObject var web: WebController
    @ObservedObject var translator: PageTranslator
    @ObservedObject var bookmarks: BookmarkStore
    var onOpenSettings: () -> Void
    var onBookmark: () -> Void

    @State private var text = ""
    @State private var editing = false
    @State private var toast: String?
    @ObservedObject private var ssh = SSHManager.shared

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                if !editing {
                    Image(systemName: isSecure ? "lock.fill" : "globe")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }

                if ssh.browserProxied && !editing {
                    Text("SSH").font(.caption2.weight(.bold)).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.green))
                }

                if web.currentTab.isPrivate && !editing {
                    Text("无痕").font(.caption2.weight(.bold)).foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.gray))
                }

                AddressTextField(
                    text: $text,
                    isEditing: $editing,
                    placeholder: "输入网址或搜索（\(BrowserPrefs.searchEngine.name)）",
                    focusToken: web.focusAddressToken,
                    onCommit: go
                )
                .frame(height: 32)

                if !editing && web.currentURL != nil {
                    translateMenu
                }

                if !editing {
                    Button {
                        if web.isLoading { web.webView.stopLoading() } else { web.reload() }
                    } label: {
                        Image(systemName: web.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, editing ? 4 : 2)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if editing {
                Button("取消") {
                    text = displayText
                    editing = false
                }
                .font(.subheadline)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                // 收藏到网址列表
                Button {
                    onBookmark()
                } label: {
                    Image(systemName: isBookmarked ? "star.fill" : "star")
                        .font(.system(size: 18))
                        .foregroundColor(isBookmarked ? .orange : .accentColor)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .disabled(web.currentURL == nil)
                .accessibilityLabel(isBookmarked ? "已收藏" : "收藏")

                SettingsGearButton(capture: web.capture, action: onOpenSettings)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: editing)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .onAppear { text = displayText }
        .onChange(of: web.currentURL) { _ in
            if !editing { text = displayText }
        }
        .onChange(of: editing) { e in
            if !e && text.trimmed.isEmpty { text = displayText }
        }
        .overlay(alignment: .bottom) {
            // 输入时的建议：收藏和历史记录
            if editing && !suggestions.isEmpty {
                SuggestionsList(items: suggestions) { url in
                    editing = false
                    text = url
                    web.load(url)
                }
                .alignmentGuide(.bottom) { d in d[.top] }
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t)
                    .font(.footnote)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .offset(y: 34)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .zIndex(1)
    }

    // MARK: - 翻译按钮（和 Safari 一样在地址栏里）

    private var translateMenu: some View {
        Menu {
            if translator.status == .off {
                Button {
                    translator.start()
                } label: {
                    Label("翻译为\(TranslateLanguages.name(translator.target))", systemImage: "translate")
                }
            } else {
                Button {
                    translator.showOriginal()
                } label: {
                    Label("显示原文", systemImage: "arrow.uturn.backward")
                }
            }
            Menu {
                ForEach(TranslateLanguages.all) { lang in
                    Button {
                        translator.start(target: lang.id)
                    } label: {
                        if lang.id == translator.target {
                            Label(lang.name, systemImage: "checkmark")
                        } else {
                            Text(lang.name)
                        }
                    }
                }
            } label: {
                Label("翻译为其他语言", systemImage: "globe")
            }
        } label: {
            ZStack {
                if translator.status == .translating {
                    ProgressView()
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: "translate")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(translator.status == .on ? .white : .secondary)
                }
            }
            .frame(width: 28, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(translator.status == .on ? Color.accentColor : Color.clear)
            )
            .frame(width: 30, height: 28)
        }
        .accessibilityLabel(translator.status == .off ? "翻译" : "翻译中，点击显示原文")
    }

    // MARK: -

    private var displayText: String {
        web.currentURL?.absoluteString ?? ""
    }

    private var isSecure: Bool {
        web.currentURL?.scheme?.lowercased() == "https"
    }

    /// 当前网址是否已经单独在列表里（完全相同的网址）
    private var isBookmarked: Bool { bookmarks.find(url: web.currentURL) != nil }

    private var inList: Bool {
        guard let u = web.currentURL else { return false }
        let norm = ConfigStore.normalizedURLString(u.absoluteString)
        return store.configs.contains { ConfigStore.normalizedURLString($0.url) == norm }
    }

    private var suggestions: [AddressSuggestion] {
        let q = text.trimmed
        guard !q.isEmpty, q != displayText else { return [] }
        var out: [AddressSuggestion] = []
        var seen = Set<String>()
        for b in bookmarks.bookmarks where b.title.localizedCaseInsensitiveContains(q) || b.url.localizedCaseInsensitiveContains(q) {
            if seen.insert(b.url).inserted { out.append(AddressSuggestion(title: b.title.isEmpty ? b.host : b.title, url: b.url, isBookmark: true)) }
            if out.count >= 3 { break }
        }
        for e in web.history.search(q, limit: 12) where seen.insert(e.url).inserted {
            out.append(AddressSuggestion(title: e.title.isEmpty ? e.host : e.title, url: e.url, isBookmark: false))
            if out.count >= 7 { break }
        }
        return out
    }

    private func go() {
        guard let url = ConfigStore.resolveInput(text) else { return }
        editing = false
        text = url.absoluteString
        web.load(url.absoluteString)
    }

    private func addCurrentToList() {
        guard let u = web.currentURL else { return }
        if inList {
            onOpenSettings()
            return
        }
        let name = web.pageTitle.isEmpty ? (u.host ?? "新网址") : web.pageTitle
        store.addSite(name: name, url: u.absoluteString)
        show("已加入网址列表")
    }

    private func show(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { if toast == s { toast = nil } }
        }
    }
}

/// 用 UITextField 实现：开始编辑时自动全选、键盘带「前往」键
struct AddressTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isEditing: Bool
    var placeholder: String
    var focusToken: Int = 0
    var onCommit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.placeholder = placeholder
        tf.font = .systemFont(ofSize: 15)
        tf.keyboardType = .webSearch
        tf.returnKeyType = .go
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.spellCheckingType = .no
        tf.smartDashesType = .no
        tf.smartQuotesType = .no
        tf.clearButtonMode = .whileEditing
        tf.textContentType = .URL
        tf.delegate = context.coordinator
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ tf: UITextField, context: Context) {
        context.coordinator.parent = self
        if tf.text != text { tf.text = text }
        if tf.placeholder != placeholder { tf.placeholder = placeholder }
        // 新建空白标签页时自动弹出键盘
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { tf.becomeFirstResponder() }
        }
        // 只有用户点了「取消」/前往（isEditing 由 true 变 false）才收起键盘
        if !isEditing && tf.isFirstResponder {
            tf.resignFirstResponder()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AddressTextField
        var lastFocusToken: Int
        init(_ p: AddressTextField) { parent = p; lastFocusToken = p.focusToken }

        @objc func changed(_ tf: UITextField) {
            parent.text = tf.text ?? ""
        }

        func textFieldDidBeginEditing(_ tf: UITextField) {
            // 同步设置，避免页面加载进度刷新时把键盘收起
            parent.isEditing = true
            DispatchQueue.main.async {
                tf.selectAll(nil)   // 全选，直接输入就替换
            }
        }

        func textFieldDidEndEditing(_ tf: UITextField) {
            if parent.isEditing { parent.isEditing = false }
        }

        func textFieldShouldReturn(_ tf: UITextField) -> Bool {
            parent.onCommit()
            tf.resignFirstResponder()
            return false
        }
    }
}


/// 设置按钮（抓包进行中时带红点）
struct SettingsGearButton: View {
    @ObservedObject var capture: CaptureStore
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "gearshape")
                    .font(.system(size: 19))
                    .frame(width: 30, height: 30)
                if capture.recording {
                    Circle().fill(Color.red).frame(width: 8, height: 8).offset(x: -2, y: 3)
                }
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(capture.recording ? "设置（抓包中）" : "设置")
    }
}

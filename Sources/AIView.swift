import SwiftUI
import UIKit

struct AIView: View {
    @ObservedObject var agent: AIAgent
    @ObservedObject var settings: AISettings
    @Environment(\.dismiss) private var dismiss

    @State private var input = ""
    @State private var showSettings = false
    @FocusState private var inputFocused: Bool

    private let suggestions = [
        "总结一下这个网页",
        "写个脚本去掉这个网站的广告和弹窗",
        "这个页面里的视频地址是什么？",
        "只显示这个页面的正文",
        "抓包看看这个页面调用了哪些接口",
        "列出页面里所有图片的地址",
    ]

    init(agent: AIAgent) {
        self.agent = agent
        self.settings = agent.settings
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                messages
                Divider()
                inputBar
            }
            .navigationTitle("AI 助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        agent.reset()
                    } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("新对话")
                    Button {
                        showSettings = true
                    } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("AI 设置")
                }
            }
            .sheet(isPresented: $showSettings) {
                AISettingsView(settings: settings)
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 消息列表

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if agent.items.isEmpty { welcome }
                    ForEach(agent.items) { item in
                        ChatBubble(item: item)
                            .id(item.id)
                    }
                    if agent.running {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("思考中…").font(.footnote).foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .id("running")
                    }
                    Color.clear.frame(height: 4).id("bottom")
                }
                .padding(.vertical, 12)
            }
            .onChange(of: agent.items.count) { _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: agent.running) { _ in
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("可以让我读网页源码、运行 JS、写用户脚本、设置显示/隐藏元素、抓包分析。")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if !settings.isReady {
                Button {
                    showSettings = true
                } label: {
                    Label("先设置 AI 服务商和 API Key", systemImage: "key.fill")
                }
                .buttonStyle(.borderedProminent)
            }
            ForEach(suggestions, id: \.self) { s in
                Button {
                    agent.send(s)
                } label: {
                    Text(s)
                        .font(.subheadline)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Capsule().fill(Color(.secondarySystemBackground)))
                }
                .buttonStyle(.plain)
                .disabled(!settings.isReady)
            }
        }
        .padding(.horizontal, 14)
    }

    // MARK: 输入框

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("让 AI 帮你操作网页…", text: $input)
                .focused($inputFocused)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemBackground)))
                .submitLabel(.send)
                .onSubmit(send)
            if agent.running {
                Button {
                    agent.stop()
                } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 30))
                }
                .tint(Color.red)
            } else {
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                }
                .disabled(input.trimmed.isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func send() {
        let t = input.trimmed
        guard !t.isEmpty, !agent.running else { return }
        input = ""
        agent.send(t)
    }
}

// MARK: - 气泡

struct ChatBubble: View {
    let item: ChatItem
    @State private var expanded = false

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .foregroundColor(.white)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color.accentColor))
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 12)

        case .assistant:
            Text(markdown(item.text))
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .contextMenu {
                    Button("复制") { UIPasteboard.general.string = item.text }
                }

        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundColor(.red)
                .padding(.horizontal, 14)

        case .tool:
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        if item.running {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Image(systemName: "wrench.and.screwdriver.fill").font(.caption)
                        }
                        Text(item.text).font(.caption).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                    }
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)

                if expanded {
                    if item.toolArgs != "{}" && !item.toolArgs.isEmpty {
                        Text(String(item.toolArgs.prefix(3000)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                    if !item.toolResult.isEmpty {
                        Text(String(item.toolResult.prefix(4000)))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemBackground)))
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
            .padding(.horizontal, 12)
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

// MARK: - AI 设置

struct AISettingsView: View {
    @ObservedObject var settings: AISettings
    @Environment(\.dismiss) private var dismiss
    @State private var testing = false
    @State private var testResult: String?

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Picker("服务商", selection: $settings.providerID) {
                        ForEach(AISettings.presets) { p in
                            Text(p.name).tag(p.id)
                        }
                    }
                    if let p = settings.preset, !p.keyPage.isEmpty, let u = URL(string: p.keyPage) {
                        Link("去 \(p.name) 官网申请 API Key", destination: u)
                    }
                } footer: {
                    Text("需要你自己在服务商官网注册并申请 API Key（按用量付费）。国内推荐 DeepSeek 或通义千问，不用 VPN。")
                }

                Section("API Key") {
                    SecureField("粘贴 API Key", text: $settings.apiKey)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    if settings.apiKey.isEmpty {
                        Button("从剪贴板粘贴") {
                            settings.apiKey = (UIPasteboard.general.string ?? "").trimmed
                        }
                    }
                }

                Section {
                    TextField("接口地址", text: $settings.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    TextField("模型名称", text: $settings.model)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                    Button("恢复默认地址和模型") { settings.resetToPreset() }
                } header: {
                    Text("接口（OpenAI 兼容）")
                } footer: {
                    Text("需要支持工具调用（function calling）的模型。地址填到 /v1 为止，App 会自动加上 /chat/completions。")
                }

                Section {
                    Stepper("每次最多连续操作 \(settings.maxSteps) 步", value: $settings.maxSteps, in: 5...60, step: 5)
                }

                Section {
                    Button {
                        test()
                    } label: {
                        HStack {
                            Text("测试连接")
                            if testing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(testing || !settings.isReady)
                    if let r = testResult {
                        Text(r).font(.footnote).foregroundColor(r.hasPrefix("✅") ? .green : .red)
                    }
                } footer: {
                    Text("API Key 保存在手机的钥匙串里，只会发送给你选择的服务商。")
                }
            }
            .navigationTitle("AI 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func test() {
        testing = true
        testResult = nil
        Task { @MainActor in
            do {
                let m = try await AIClient.chat(settings: settings,
                                                messages: [["role": "user", "content": "只回复两个字：你好"]],
                                                tools: nil)
                let reply = (m["content"] as? String ?? "").trimmed
                testResult = "✅ 连接成功：" + String(reply.prefix(50))
            } catch {
                testResult = "❌ " + error.localizedDescription
            }
            testing = false
        }
    }
}

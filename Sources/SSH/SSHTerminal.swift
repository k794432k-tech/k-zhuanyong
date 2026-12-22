import SwiftUI
import UIKit
import SwiftTerm
import SSHCore

/// 一个终端窗口：SwiftTerm 视图 + 远程 shell（PTY）
@MainActor
final class SSHTerminal: NSObject, ObservableObject, Identifiable, TerminalViewDelegate {
    let id = UUID()
    @Published var title: String
    @Published var running = false
    @Published var fontSize: CGFloat = UserDefaults.standard.object(forKey: "ssh.fontSize") as? CGFloat ?? 13 {
        didSet {
            UserDefaults.standard.set(fontSize, forKey: "ssh.fontSize")
            view.font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
    }
    let view: TerminalView
    private var input: AsyncStream<SSHConnection.ShellInput>.Continuation?
    private var task: Task<Void, Never>?
    private var finished = false

    init(title: String) {
        self.title = title
        let size = UserDefaults.standard.object(forKey: "ssh.fontSize") as? CGFloat ?? 13
        view = TerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600),
                            font: UIFont.monospacedSystemFont(ofSize: size, weight: .regular))
        super.init()
        view.terminalDelegate = self
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        view.backgroundColor = .black
    }

    private var cols: Int { max(view.getTerminal().cols, 20) }
    private var rows: Int { max(view.getTerminal().rows, 5) }

    /// 打开交互式 shell
    func start(on c: SSHConnection, onExit: @escaping @MainActor () -> Void) {
        let (stream, cont) = AsyncStream<SSHConnection.ShellInput>.makeStream()
        input = cont
        running = true
        let cols = self.cols, rows = self.rows
        let v = view
        task = Task { [weak self] in
            do {
                try await c.runShell(cols: cols, rows: rows, input: stream) { bytes in
                    DispatchQueue.main.async { v.feed(byteArray: bytes[...]) }
                }
                self?.finish(note: "会话已结束")
            } catch {
                self?.finish(note: "终端出错：\(SSHConnection.describe(error))")
            }
            onExit()
        }
    }

    /// ssh host 命令：执行一次命令，输出显示在终端里
    func runCommand(_ cmd: String, on c: SSHConnection, onExit: @escaping @MainActor (Int) -> Void) {
        running = true
        let v = view
        task = Task { [weak self] in
            var code = -1
            do {
                code = try await c.execStream(cmd) { bytes, _ in
                    // 没有 PTY 时换行只有 \n，终端需要 \r\n
                    var out: [UInt8] = []
                    out.reserveCapacity(bytes.count + 16)
                    var prev: UInt8 = 0
                    for b in bytes {
                        if b == 10 && prev != 13 { out.append(13) }
                        out.append(b)
                        prev = b
                    }
                    DispatchQueue.main.async { v.feed(byteArray: out[...]) }
                }
                self?.finish(note: "命令结束，退出码 \(code)")
            } catch {
                self?.finish(note: "命令出错：\(SSHConnection.describe(error))")
            }
            onExit(code)
        }
    }

    func finish(note: String) {
        guard !finished else { return }
        finished = true
        running = false
        input?.finish()
        input = nil
        view.feed(text: "\r\n\u{1b}[90m[\(note)]\u{1b}[0m\r\n")
    }

    func stop() {
        task?.cancel()
        finish(note: "已关闭")
    }

    func sendText(_ s: String) { send(Array(s.utf8)) }

    func send(_ bytes: [UInt8]) {
        guard running else { return }
        input?.yield(.data(bytes))
    }

    func paste() {
        if let s = UIPasteboard.general.string { sendText(s) }
    }

    func copyAll() {
        let data = view.getTerminal().getBufferAsData()
        var text = String(decoding: data, as: UTF8.self)
        while text.hasSuffix("\n") || text.hasSuffix(" ") { text.removeLast() }
        UIPasteboard.general.string = text
    }

    // MARK: TerminalViewDelegate

    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated { input?.yield(.resize(cols: newCols, rows: newRows)) }
    }
    nonisolated func setTerminalTitle(source: TerminalView, title: String) {
        MainActor.assumeIsolated { if !title.isEmpty { self.title = title } }
    }
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        MainActor.assumeIsolated { send(bytes) }
    }
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let u = URL(string: link) {
            DispatchQueue.main.async { UIApplication.shared.open(u) }
        }
    }
    nonisolated func bell(source: TerminalView) {
        DispatchQueue.main.async { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        if let s = String(data: content, encoding: .utf8) {
            DispatchQueue.main.async { UIPasteboard.general.string = s }
        }
    }
    nonisolated func clipboardRead(source: TerminalView) -> Data? {
        MainActor.assumeIsolated { UIPasteboard.general.string?.data(using: .utf8) }
    }
    nonisolated func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// 把终端视图放进 SwiftUI
struct TerminalHost: UIViewRepresentable {
    let terminal: SSHTerminal

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        let v = terminal.view
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            v.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            v.topAnchor.constraint(equalTo: container.topAnchor),
            v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        DispatchQueue.main.async { _ = v.becomeFirstResponder() }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct SSHTerminalScreen: View {
    @ObservedObject var terminal: SSHTerminal
    @ObservedObject var session: SSHSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TerminalHost(terminal: terminal)
            .ignoresSafeArea(.container, edges: .bottom)
            .background(Color.black)
            .navigationTitle(terminal.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button { terminal.paste() } label: { Label("粘贴", systemImage: "doc.on.clipboard") }
                        Button { terminal.copyAll() } label: { Label("复制全部输出", systemImage: "doc.on.doc") }
                        Button { terminal.send([3]) } label: { Label("发送 Ctrl-C", systemImage: "xmark.octagon") }
                        Button { terminal.send([4]) } label: { Label("发送 Ctrl-D", systemImage: "eject") }
                        Divider()
                        Button { terminal.fontSize = min(terminal.fontSize + 1, 24) } label: { Label("字体放大", systemImage: "textformat.size.larger") }
                        Button { terminal.fontSize = max(terminal.fontSize - 1, 8) } label: { Label("字体缩小", systemImage: "textformat.size.smaller") }
                        Divider()
                        Button(role: .destructive) {
                            SSHManager.shared.closeTerminal(terminal, in: session)
                            dismiss()
                        } label: { Label("关闭这个终端", systemImage: "xmark") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
    }
}

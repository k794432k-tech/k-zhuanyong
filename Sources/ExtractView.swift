import SwiftUI
import AVKit

struct PlayableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct ExtractView: View {
    let item: PickedElement
    let referer: URL?
    let onOpen: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var playing: PlayableURL?
    @State private var toast: String?

    var body: some View {
        NavigationView {
            List {
                if !item.media.isEmpty {
                    Section("音频 / 视频（\(item.media.count)）") {
                        ForEach(item.media, id: \.self) { m in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(m.kind == "audio" ? "音频" : (m.kind == "iframe" ? "嵌入的播放页" : "视频"),
                                      systemImage: m.kind == "audio" ? "music.note" : (m.kind == "iframe" ? "rectangle.on.rectangle" : "film"))
                                    .font(.subheadline.weight(.semibold))
                                Text(m.url).font(.caption).foregroundColor(.secondary).lineLimit(3)
                                HStack {
                                    Button {
                                        if m.kind == "iframe" {
                                            onOpen(m.url)
                                            dismiss()
                                        } else if m.url.hasPrefix("blob:") {
                                            show("这是网页内部流（blob），请在「浏览」模式下直接点网页里的播放")
                                        } else if let u = URL(string: m.url) {
                                            playing = PlayableURL(url: u)
                                        }
                                    } label: {
                                        Label("播放", systemImage: "play.fill")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    Button { copy(m.url) } label: {
                                        Label("复制地址", systemImage: "doc.on.doc")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                if !item.text.isEmpty {
                    Section {
                        Text(item.text)
                            .font(.body)
                            .textSelection(.enabled)
                            .lineLimit(40)
                        Button { copy(item.text) } label: {
                            Label("复制全部文字", systemImage: "doc.on.doc")
                        }
                    } header: {
                        Text("文字（\(item.text.count) 字）")
                    }
                }

                if !item.links.isEmpty {
                    Section("链接（\(item.links.count)）") {
                        ForEach(item.links, id: \.self) { l in
                            VStack(alignment: .leading, spacing: 4) {
                                if !l.title.isEmpty {
                                    Text(l.title).font(.subheadline).lineLimit(2)
                                }
                                Text(l.url).font(.caption).foregroundColor(.secondary).lineLimit(2)
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                Button("在本 App 中打开") { onOpen(l.url); dismiss() }
                                Button("复制链接") { copy(l.url) }
                                Button("用 Safari 打开") {
                                    if let u = URL(string: l.url) { UIApplication.shared.open(u) }
                                }
                            }
                            .swipeActions {
                                Button("复制") { copy(l.url) }.tint(.blue)
                                Button("打开") { onOpen(l.url); dismiss() }.tint(.green)
                            }
                        }
                        Button { copy(item.links.map(\.url).joined(separator: "\n")) } label: {
                            Label("复制全部链接", systemImage: "doc.on.doc")
                        }
                    }
                }

                if !item.images.isEmpty {
                    Section("图片（\(item.images.count)）") {
                        ForEach(item.images, id: \.self) { src in
                            HStack(spacing: 12) {
                                AsyncImage(url: URL(string: src)) { phase in
                                    if let img = phase.image {
                                        img.resizable().scaledToFill()
                                    } else {
                                        Color.gray.opacity(0.15)
                                    }
                                }
                                .frame(width: 64, height: 64)
                                .clipped()
                                .cornerRadius(6)

                                Text(src).font(.caption).foregroundColor(.secondary).lineLimit(3)
                            }
                            .contextMenu {
                                Button("复制图片地址") { copy(src) }
                                Button("保存到相册") { saveImage(src) }
                            }
                            .swipeActions {
                                Button("复制") { copy(src) }.tint(.blue)
                                Button("保存") { saveImage(src) }.tint(.green)
                            }
                        }
                    }
                }

                Section("元素信息") {
                    infoRow("标签", "<\(item.tag)>")
                    infoRow("选择器", item.selector)
                    if !item.classSelector.isEmpty { infoRow("同类选择器", item.classSelector) }
                    if !item.href.isEmpty { infoRow("所在链接", item.href) }
                }
            }
            .navigationTitle("提取结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let t = toast {
                    Text(t)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
        }
        .fullScreenCover(item: $playing) { p in
            PlayerContainer(url: p.url, referer: referer)
        }
    }

    private func infoRow(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(k).font(.caption).foregroundColor(.secondary)
            Text(v).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
        }
        .contextMenu { Button("复制") { copy(v) } }
    }

    private func copy(_ s: String) {
        UIPasteboard.general.string = s
        show("已复制")
    }

    private func show(_ s: String) {
        withAnimation { toast = s }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation { if toast == s { toast = nil } }
        }
    }

    private func saveImage(_ src: String) {
        guard let u = URL(string: src) else { return }
        URLSession.shared.dataTask(with: u) { data, _, _ in
            DispatchQueue.main.async {
                if let d = data, let img = UIImage(data: d) {
                    UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                    show("已保存到相册")
                } else {
                    show("图片下载失败")
                }
            }
        }.resume()
    }
}

struct PlayerScreen: View {
    let url: URL
    let referer: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            MediaPlayerView(url: url, referer: referer)
                .ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, Color.black.opacity(0.5))
            }
            .padding(.top, 50)
            .padding(.trailing, 16)
        }
    }
}

/// 原生播放器：支持音频/视频/m3u8、全屏、画中画、后台播放
struct MediaPlayerView: UIViewControllerRepresentable {
    let url: URL
    let referer: URL?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        var headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        ]
        if let r = referer { headers["Referer"] = r.absoluteString }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))

        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.entersFullScreenWhenPlaybackBegins = true
        player.play()
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: ()) {
        vc.player?.pause()
    }
}

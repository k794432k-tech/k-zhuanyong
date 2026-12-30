import SwiftUI
import WebKit

struct SniffedMedia: Identifiable {
    let id = UUID()
    var url: String
    var kind: String       // image / video / audio
    var from: String       // 页面 / 网络
    var width: Int = 0
    var height: Int = 0
    var note: String = ""

    var rank: Int {
        let l = url.lowercased()
        if kind == "video" && (l.contains(".m3u8") || l.contains(".mp4")) { return 0 }
        if kind == "video" { return 1 }
        if kind == "audio" { return 2 }
        return 3
    }
    var isBlob: Bool { url.hasPrefix("blob:") }
    var host: String { URL(string: url)?.host ?? "" }
    var filename: String {
        let p = URL(string: url)?.lastPathComponent ?? ""
        return p.isEmpty ? url : p
    }
}

enum SnifferJS {
    static let scan = """
    (function(){
      var out=[],seen={};
      function add(u,k,ex){if(!u)return;if(u.indexOf('data:')===0)return;try{u=new URL(u,location.href).href;}catch(e){}
        var key=k+'|'+u;if(seen[key])return;seen[key]=1;var o={url:u,kind:k};if(ex){for(var p in ex)o[p]=ex[p];}out.push(o);}
      try{document.querySelectorAll('img').forEach(function(im){add(im.currentSrc||im.src,'image',{w:im.naturalWidth||0,h:im.naturalHeight||0});
        if(im.srcset)im.srcset.split(',').forEach(function(s){add(s.trim().split(' ')[0],'image');});});}catch(e){}
      try{document.querySelectorAll('picture source').forEach(function(s){if(s.srcset)s.srcset.split(',').forEach(function(x){add(x.trim().split(' ')[0],'image');});});}catch(e){}
      try{document.querySelectorAll('video').forEach(function(vd){add(vd.currentSrc||vd.src,'video');if(vd.poster)add(vd.poster,'image');
        vd.querySelectorAll('source').forEach(function(s){add(s.src,'video');});});}catch(e){}
      try{document.querySelectorAll('audio').forEach(function(a){add(a.currentSrc||a.src,'audio');
        a.querySelectorAll('source').forEach(function(s){add(s.src,'audio');});});}catch(e){}
      try{var n=0;document.querySelectorAll('*').forEach(function(el){if(n>600)return;var bg=getComputedStyle(el).backgroundImage;
        if(bg&&bg.indexOf('url(')>=0){n++;var m=bg.match(/url\\(["']?([^"')]+)["']?\\)/);if(m)add(m[1],'image');}});}catch(e){}
      try{document.querySelectorAll('meta[property="og:image"],meta[property="og:video"],meta[property="og:video:url"],meta[name="twitter:image"]').forEach(function(m){
        var c=m.content;if(c)add(c,(m.getAttribute('property')||'').indexOf('video')>=0?'video':'image');});}catch(e){}
      try{document.querySelectorAll('a[href]').forEach(function(a){var h=a.href;
        if(/\\.(mp4|m3u8|webm|mkv|flv|mov|ts)(\\?|#|$)/i.test(h))add(h,'video');
        else if(/\\.(mp3|m4a|wav|ogg|aac)(\\?|#|$)/i.test(h))add(h,'audio');
        else if(/\\.(jpg|jpeg|png|gif|webp|bmp)(\\?|#|$)/i.test(h))add(h,'image');});}catch(e){}
      return JSON.stringify(out);
    })();
    """
}

struct SnifferView: View {
    @ObservedObject var web: WebController
    @Environment(\.dismiss) private var dismiss
    @State private var media: [SniffedMedia] = []
    @State private var loading = true
    @State private var filter = "all"
    @State private var playing: PlayableURL?
    @State private var previewImage: SniffedMedia?

    private var shown: [SniffedMedia] {
        switch filter {
        case "video": return media.filter { $0.kind == "video" }
        case "image": return media.filter { $0.kind == "image" }
        case "audio": return media.filter { $0.kind == "audio" }
        default: return media
        }
    }

    var body: some View {
        NavigationView {
            Group {
                if loading {
                    VStack(spacing: 10) { ProgressView(); Text("正在扫描页面媒体…").font(.footnote).foregroundColor(.secondary) }
                } else if media.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "wand.and.stars").font(.system(size: 40)).foregroundColor(.secondary)
                        Text("没有嗅探到媒体").foregroundColor(.secondary)
                        Text("有些视频要先点开始播放，边播边抓才能嗅探到真正的地址。").font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center).padding(.horizontal, 30)
                    }
                } else {
                    List {
                        Picker("", selection: $filter) {
                            Text("全部 \(media.count)").tag("all")
                            Text("视频 \(media.filter { $0.kind == "video" }.count)").tag("video")
                            Text("图片 \(media.filter { $0.kind == "image" }.count)").tag("image")
                            Text("音频 \(media.filter { $0.kind == "audio" }.count)").tag("audio")
                        }
                        .pickerStyle(.segmented)
                        .listRowSeparator(.hidden)

                        ForEach(shown) { m in row(m) }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("媒体嗅探")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) { Button { scan() } label: { Image(systemName: "arrow.clockwise") } }
            }
            .onAppear(perform: scan)
            .fullScreenCover(item: $playing) { p in PlayerContainer(url: p.url, referer: web.currentURL) }
            .sheet(item: $previewImage) { m in
                NavigationView {
                    ScrollView { CaptureImageView(urlString: m.url, base64Body: nil, referer: web.currentURL?.absoluteString).padding() }
                        .navigationTitle(m.filename).navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("关闭") { previewImage = nil } }
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button { if let u = URL(string: m.url) { web.downloadURL(u) }; previewImage = nil } label: { Image(systemName: "arrow.down.circle") }
                            }
                        }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ m: SniffedMedia) -> some View {
        HStack(spacing: 10) {
            Image(systemName: m.kind == "video" ? "film" : (m.kind == "audio" ? "music.note" : "photo"))
                .foregroundColor(m.kind == "video" ? .pink : (m.kind == "audio" ? .purple : .blue))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(m.filename).font(.footnote.weight(.medium)).lineLimit(1)
                Text(m.host + "  ·  " + m.from + (m.width > 0 ? "  ·  \(m.width)×\(m.height)" : "") + (m.isBlob ? "  ·  blob" : ""))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
                if !m.note.isEmpty { Text(m.note).font(.caption2).foregroundColor(.orange).lineLimit(2) }
            }
            Spacer(minLength: 4)
        }
        .contentShape(Rectangle())
        .onTapGesture { open(m) }
        .swipeActions(edge: .trailing) {
            if !m.isBlob, let u = URL(string: m.url) {
                Button { web.downloadURL(u); web.showToast("开始下载") } label: { Label("下载", systemImage: "arrow.down") }.tint(.green)
            }
            Button { UIPasteboard.general.string = m.url } label: { Label("复制", systemImage: "doc.on.doc") }.tint(.blue)
        }
        .contextMenu {
            Button { open(m) } label: { Label(m.kind == "image" ? "查看" : "播放", systemImage: "play") }
            Button { UIPasteboard.general.string = m.url } label: { Label("复制地址", systemImage: "doc.on.doc") }
            if !m.isBlob, let u = URL(string: m.url) {
                Button { web.downloadURL(u); web.showToast("开始下载") } label: { Label("下载", systemImage: "arrow.down.circle") }
                Button { _ = web.newTab(url: m.url); dismiss() } label: { Label("在新标签页打开", systemImage: "plus.square.on.square") }
            }
        }
    }

    private func open(_ m: SniffedMedia) {
        guard let u = URL(string: m.url) else { return }
        if m.kind == "image" { previewImage = m }
        else { playing = PlayableURL(url: u) }
    }

    private func scan() {
        loading = true
        web.sniffMedia { list in
            media = list
            loading = false
        }
    }
}

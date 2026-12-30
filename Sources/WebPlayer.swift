import SwiftUI
import WebKit

/// 根据设置选择播放器：内置（网页版，不走系统 AVKit）或系统播放器
struct PlayerContainer: View {
    let url: URL
    var referer: URL?

    var body: some View {
        if BrowserPrefs.webPlayer {
            WebPlayerScreen(url: url, referer: referer)
        } else {
            PlayerScreen(url: url, referer: referer)
        }
    }
}

/// 内置网页播放器：用 <video> + hls.js/flv.js，自定义控制条，不使用系统 AVPlayer 界面
struct WebPlayerScreen: View {
    let url: URL
    var referer: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var showSource = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            WebPlayerView(url: url, referer: referer).ignoresSafeArea()
            HStack(spacing: 14) {
                Button { UIPasteboard.general.string = url.absoluteString } label: {
                    Image(systemName: "doc.on.doc.fill").font(.system(size: 20))
                        .symbolRenderingMode(.palette).foregroundStyle(Color.white, Color.black.opacity(0.5))
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 30))
                        .symbolRenderingMode(.palette).foregroundStyle(Color.white, Color.black.opacity(0.5))
                }
            }
            .padding(.top, 50).padding(.trailing, 16)
        }
    }
}

struct WebPlayerView: UIViewRepresentable {
    let url: URL
    let referer: URL?

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsPictureInPictureMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.backgroundColor = .black
        // baseURL 设成来源页，<video> 的请求会带上该来源的 Referer，方便防盗链站点
        let base = referer ?? url
        wv.loadHTMLString(Self.html(url: url), baseURL: base)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {
        uiView.evaluateJavaScript("try{document.querySelector('video').pause()}catch(e){}")
        uiView.loadHTMLString("", baseURL: nil)
    }

    static func html(url: URL) -> String {
        let u = url.absoluteString
        let lower = u.lowercased()
        let isHLS = lower.contains(".m3u8")
        let isFLV = lower.contains(".flv")
        let esc = u.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <meta name="referrer" content="origin-when-cross-origin">
        <style>
        *{margin:0;padding:0;box-sizing:border-box;-webkit-user-select:none;user-select:none;-webkit-tap-highlight-color:transparent}
        html,body{width:100%;height:100%;background:#000;overflow:hidden;font-family:-apple-system,sans-serif}
        #wrap{position:fixed;inset:0;display:flex;align-items:center;justify-content:center}
        video{width:100%;height:100%;background:#000}
        #bar{position:fixed;left:0;right:0;bottom:0;padding:10px 12px calc(10px + env(safe-area-inset-bottom));
             background:linear-gradient(transparent,rgba(0,0,0,.75));transition:opacity .3s;z-index:10}
        #bar.hidden{opacity:0;pointer-events:none}
        #seek{width:100%;height:28px;-webkit-appearance:none;background:transparent}
        #seek::-webkit-slider-runnable-track{height:4px;border-radius:2px;background:rgba(255,255,255,.3)}
        #seek::-webkit-slider-thumb{-webkit-appearance:none;width:14px;height:14px;border-radius:50%;background:#fff;margin-top:-5px}
        #row{display:flex;align-items:center;gap:16px;color:#fff;font-size:14px}
        .btn{background:none;border:none;color:#fff;font-size:22px;line-height:1}
        #time{font-variant-numeric:tabular-nums;font-size:12px;opacity:.9}
        .sp{font-size:13px;padding:3px 8px;border:1px solid rgba(255,255,255,.4);border-radius:6px}
        #big{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;z-index:5}
        #big button{background:rgba(0,0,0,.4);color:#fff;border:none;border-radius:50%;width:70px;height:70px;font-size:34px}
        #err{position:fixed;inset:0;display:none;align-items:center;justify-content:center;color:#fff;
             text-align:center;padding:30px;font-size:15px;line-height:1.6;z-index:20}
        #spin{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;color:#fff;z-index:4}
        </style></head><body>
        <div id="wrap"><video id="v" playsinline webkit-playsinline x5-playsinline></video></div>
        <div id="spin">加载中…</div>
        <div id="big"><button id="bigbtn">▶</button></div>
        <div id="err"></div>
        <div id="bar" class="hidden">
          <input id="seek" type="range" min="0" max="1000" value="0">
          <div id="row">
            <button class="btn" id="play">▶</button>
            <span id="time">0:00 / 0:00</span>
            <span style="flex:1"></span>
            <button class="sp" id="speed">1x</button>
            <button class="btn" id="mute">🔊</button>
            <button class="btn" id="pip">⧉</button>
            <button class="btn" id="fs">⛶</button>
          </div>
        </div>
        <script src="https://cdn.jsdelivr.net/npm/hls.js@1.5.17/dist/hls.min.js"></script>
        <script src="https://cdn.jsdelivr.net/npm/flv.js@1.6.2/dist/flv.min.js"></script>
        <script>
        var SRC="\(esc)",HLS=\(isHLS ? "true" : "false"),FLV=\(isFLV ? "true" : "false");
        var v=document.getElementById('v'),bar=document.getElementById('bar'),spin=document.getElementById('spin');
        function fail(m){spin.style.display='none';var e=document.getElementById('err');e.style.display='flex';
          e.innerHTML=m+'<br><br>地址：<br><span style=\\"font-size:12px;opacity:.7;word-break:break-all\\">'+SRC+'</span>';}
        function hideSpin(){spin.style.display='none';}
        try{
        if(HLS && window.Hls && Hls.isSupported() && !v.canPlayType('application/vnd.apple.mpegurl')){
          var h=new Hls({maxBufferLength:30});h.loadSource(SRC);h.attachMedia(v);
          h.on(Hls.Events.MANIFEST_PARSED,function(){hideSpin();v.play().catch(function(){});});
          h.on(Hls.Events.ERROR,function(_,d){if(d.fatal)fail('这个 m3u8 播放失败：'+(d.details||d.type));});
        }else if(FLV && window.flvjs && flvjs.isSupported()){
          var f=flvjs.createPlayer({type:'flv',url:SRC,isLive:false});f.attachMediaElement(v);f.load();
          f.on(flvjs.Events.ERROR,function(a,b){fail('这个 FLV 播放失败：'+a+' '+b);});
          v.addEventListener('loadeddata',hideSpin);v.play().catch(function(){});
        }else{
          v.src=SRC;v.addEventListener('loadeddata',hideSpin);
          v.addEventListener('error',function(){fail('无法播放这个视频（格式可能不支持，或是 blob: 页面内部地址，需要从网络请求里找到真正的 .m3u8/.mp4 地址）。');});
          v.play().catch(function(){});
        }
        }catch(e){fail('播放器出错：'+e);}

        // 自定义控制条
        var fmt=function(t){t=Math.max(0,t|0);var m=(t/60)|0,s=t%60;return m+':'+(s<10?'0':'')+s;};
        var seek=document.getElementById('seek'),timeEl=document.getElementById('time'),playBtn=document.getElementById('play');
        var big=document.getElementById('big'),seeking=false;
        function sync(){playBtn.textContent=v.paused?'▶':'⏸';document.getElementById('bigbtn').textContent='▶';big.style.display=v.paused?'flex':'none';}
        v.addEventListener('play',sync);v.addEventListener('pause',sync);v.addEventListener('playing',hideSpin);
        v.addEventListener('timeupdate',function(){if(seeking)return;
          if(v.duration){seek.value=Math.round(v.currentTime/v.duration*1000);}
          timeEl.textContent=fmt(v.currentTime)+' / '+fmt(v.duration||0);});
        seek.addEventListener('input',function(){seeking=true;});
        seek.addEventListener('change',function(){if(v.duration)v.currentTime=seek.value/1000*v.duration;seeking=false;});
        function toggle(){if(v.paused)v.play();else v.pause();}
        playBtn.onclick=toggle;document.getElementById('bigbtn').onclick=toggle;
        document.getElementById('mute').onclick=function(){v.muted=!v.muted;this.textContent=v.muted?'🔇':'🔊';};
        var speeds=[1,1.25,1.5,2,0.5],si=0;
        document.getElementById('speed').onclick=function(){si=(si+1)%speeds.length;v.playbackRate=speeds[si];this.textContent=speeds[si]+'x';};
        document.getElementById('pip').onclick=function(){try{if(v.webkitSetPresentationMode)v.webkitSetPresentationMode(v.webkitPresentationMode==='picture-in-picture'?'inline':'picture-in-picture');else if(v.requestPictureInPicture)v.requestPictureInPicture();}catch(e){}};
        document.getElementById('fs').onclick=function(){try{if(v.webkitEnterFullscreen)v.webkitEnterFullscreen();else if(v.requestFullscreen)v.requestFullscreen();}catch(e){}};
        // 点击画面显示/隐藏控制条
        var hideTimer;function showBar(){bar.classList.remove('hidden');clearTimeout(hideTimer);hideTimer=setTimeout(function(){if(!v.paused)bar.classList.add('hidden');},3500);}
        document.getElementById('wrap').addEventListener('click',function(){if(bar.classList.contains('hidden'))showBar();else bar.classList.add('hidden');});
        showBar();
        </script></body></html>
        """
    }
}

import Foundation

/// 抓包脚本：注入到所有框架（含 iframe），在网页脚本运行前接管 fetch / XHR / WebSocket，
/// 并通过 PerformanceObserver 记录图片、JS、CSS、媒体等资源加载。
enum CaptureJS {
    static func config(on: Bool) -> String {
        "window.__evCap = window.__evCap || {}; window.__evCap.on = \(on ? "true" : "false");"
    }

    static let core = #"""
(function () {
  if (window.__evCapInstalled) return;
  window.__evCapInstalled = true;
  var cap = window.__evCap = window.__evCap || { on: false };
  var MAX = 1048576;            // 单个内容最多 1MB
  var seq = 0;
  var pfx = Math.random().toString(36).slice(2, 8);
  var frame = (window.top === window) ? 'main' : 'iframe';

  function post(m) {
    if (!cap.on) return;
    try { window.webkit.messageHandlers.evcap.postMessage(m); } catch (e) {}
  }
  function nid() { return pfx + '-' + (++seq); }
  function abs(u) { try { return new URL(String(u), location.href).href; } catch (e) { return String(u); } }
  function clip(s) {
    if (s == null) return null;
    s = String(s);
    return s.length > MAX ? s.slice(0, MAX) + '\n…（已截断，原长 ' + s.length + ' 字符）' : s;
  }
  function binDesc(b) {
    var n = (b && (b.byteLength != null ? b.byteLength : b.size)) || 0;
    return '[二进制 ' + n + ' 字节]';
  }
  function bodyToString(b) {
    if (b == null) return null;
    try {
      if (typeof b === 'string') return b;
      if (typeof URLSearchParams !== 'undefined' && b instanceof URLSearchParams) return b.toString();
      if (typeof FormData !== 'undefined' && b instanceof FormData) {
        var a = [];
        b.forEach(function (v, k) {
          a.push(k + '=' + (typeof v === 'string' ? v : '[文件 ' + (v.name || '') + ' ' + v.size + ' 字节]'));
        });
        return a.join('&');
      }
      if (typeof Blob !== 'undefined' && b instanceof Blob) return '[Blob ' + b.type + ' ' + b.size + ' 字节]';
      if (b instanceof ArrayBuffer || ArrayBuffer.isView(b)) return binDesc(b);
      if (typeof Document !== 'undefined' && b instanceof Document) return b.documentElement.outerHTML;
      return JSON.stringify(b);
    } catch (e) { return String(b); }
  }
  function isText(ct) {
    if (/event-stream/i.test(ct || '')) return false;
    return !ct || /text|json|javascript|ecmascript|xml|html|x-www-form-urlencoded|mpegurl|csv|graphql|plain/i.test(ct);
  }
  function hdrObj(h) {
    var o = {};
    try { h.forEach(function (v, k) { o[k] = v; }); } catch (e) {}
    return o;
  }
  function plainHeaders(h) {
    if (!h) return {};
    try { return hdrObj(new Headers(h)); } catch (e) { return {}; }
  }
  function parseRaw(raw) {
    var o = {};
    (raw || '').trim().split(/[\r\n]+/).forEach(function (line) {
      var i = line.indexOf(':');
      if (i > 0) o[line.slice(0, i).trim().toLowerCase()] = line.slice(i + 1).trim();
    });
    return o;
  }

  // ---------- fetch ----------
  var origFetch = window.fetch;
  if (origFetch) {
    window.fetch = function (input, init) {
      if (!cap.on) return origFetch.apply(this, arguments);
      var id = nid(), t0 = Date.now();
      var url = '', method = 'GET', reqH = {}, body = null;
      try {
        if (typeof Request !== 'undefined' && input instanceof Request) {
          url = input.url; method = input.method; reqH = hdrObj(input.headers);
        } else {
          url = abs(input);
        }
        if (init) {
          if (init.method) method = String(init.method).toUpperCase();
          if (init.headers) reqH = plainHeaders(init.headers);
          if (init.body != null) body = bodyToString(init.body);
        }
      } catch (e) {}
      post({ k: 'req', id: id, type: 'fetch', method: method, url: url, reqHeaders: reqH,
             reqBody: clip(body), frame: frame, t: t0 });
      var p = origFetch.apply(this, arguments);
      return p.then(function (res) {
        var ct = res.headers.get('content-type') || '';
        var m = { k: 'res', id: id, status: res.status, statusText: res.statusText,
                  resHeaders: hdrObj(res.headers), mime: ct, url: res.url || url, dur: Date.now() - t0 };
        var len = res.headers.get('content-length');
        if (len) m.size = +len;
        if (isText(ct) && res.type !== 'opaque') {
          try {
            res.clone().text().then(function (txt) {
              m.size = m.size || txt.length; m.body = clip(txt); m.dur = Date.now() - t0; post(m);
            }, function () { post(m); });
          } catch (e) { post(m); }
        } else {
          m.body = res.type === 'opaque' ? '[跨域 no-cors 请求，内容不可读]' : '[非文本内容 ' + ct + ']';
          post(m);
        }
        return res;
      }, function (err) {
        post({ k: 'err', id: id, error: String((err && err.message) || err), dur: Date.now() - t0 });
        throw err;
      });
    };
  }

  // ---------- XMLHttpRequest ----------
  var XP = XMLHttpRequest.prototype;
  var xOpen = XP.open, xSend = XP.send, xSet = XP.setRequestHeader;
  XP.open = function (m, u) {
    this.__evc = { id: nid(), method: String(m || 'GET').toUpperCase(), url: abs(u), h: {} };
    return xOpen.apply(this, arguments);
  };
  XP.setRequestHeader = function (k, v) {
    if (this.__evc) this.__evc.h[k] = v;
    return xSet.apply(this, arguments);
  };
  XP.send = function (b) {
    var x = this, e = x.__evc;
    if (e && cap.on) {
      e.t0 = Date.now();
      post({ k: 'req', id: e.id, type: 'xhr', method: e.method, url: e.url, reqHeaders: e.h,
             reqBody: clip(bodyToString(b)), frame: frame, t: e.t0 });
      x.addEventListener('loadend', function () {
        var rh = parseRaw(x.getAllResponseHeaders());
        var ct = rh['content-type'] || '';
        var m = { k: 'res', id: e.id, status: x.status, statusText: x.statusText, resHeaders: rh,
                  mime: ct, url: x.responseURL || e.url, dur: Date.now() - e.t0 };
        try {
          var rt = x.responseType;
          if (rt === '' || rt === 'text') { m.body = clip(x.responseText); m.size = x.responseText.length; }
          else if (rt === 'json') { var s = JSON.stringify(x.response); m.body = clip(s); m.size = s ? s.length : 0; }
          else if (rt === 'document' && x.response) { m.body = clip(x.response.documentElement.outerHTML); }
          else if (x.response) { m.body = binDesc(x.response); m.size = x.response.byteLength || x.response.size || 0; }
        } catch (err) {}
        if (x.status === 0) m.error = '请求失败、被拦截或被取消';
        post(m);
      });
    }
    return xSend.apply(this, arguments);
  };

  // ---------- sendBeacon ----------
  if (navigator.sendBeacon) {
    var origBeacon = navigator.sendBeacon.bind(navigator);
    navigator.sendBeacon = function (u, d) {
      post({ k: 'req', id: nid(), type: 'beacon', method: 'POST', url: abs(u), reqHeaders: {},
             reqBody: clip(bodyToString(d)), frame: frame, t: Date.now(), done: true });
      return origBeacon(u, d);
    };
  }

  // ---------- WebSocket ----------
  var OWS = window.WebSocket;
  if (OWS) {
    var W = function (url, protocols) {
      var ws = protocols !== undefined ? new OWS(url, protocols) : new OWS(url);
      var id = nid(), u = abs(url);
      post({ k: 'req', id: id, type: 'websocket', method: 'WS', url: u, reqHeaders: {}, frame: frame, t: Date.now() });
      function msg(dir, data) {
        post({ k: 'ws', id: id, url: u, dir: dir, frame: frame, t: Date.now(),
               data: clip(typeof data === 'string' ? data : binDesc(data)) });
      }
      ws.addEventListener('open', function () {
        post({ k: 'res', id: id, status: 101, statusText: 'Switching Protocols', url: u });
      });
      ws.addEventListener('message', function (ev) { msg('in', ev.data); });
      ws.addEventListener('error', function () { msg('error', '连接出错'); });
      ws.addEventListener('close', function (ev) {
        msg('close', '连接关闭 code=' + ev.code + (ev.reason ? ' ' + ev.reason : ''));
      });
      var origSend = ws.send;
      ws.send = function (d) { msg('out', d); return origSend.apply(ws, arguments); };
      return ws;
    };
    W.prototype = OWS.prototype;
    W.CONNECTING = 0; W.OPEN = 1; W.CLOSING = 2; W.CLOSED = 3;
    try { window.WebSocket = W; } catch (e) {}
  }

  // ---------- 其他资源（图片 / JS / CSS / 媒体 / 字体 / iframe） ----------
  var SKIP_INIT = { xmlhttprequest: 1, fetch: 1, beacon: 1 };
  var reported = {};
  function report(en) {
    if (SKIP_INIT[en.initiatorType]) return;
    if (/^(data|blob|about):/i.test(en.name)) return;
    var key = en.name + '|' + Math.round(en.startTime);
    if (reported[key]) return;
    reported[key] = 1;
    post({ k: 'res-only', id: nid(), initiator: en.initiatorType, url: en.name, frame: frame,
           size: en.transferSize || en.encodedBodySize || en.decodedBodySize || 0,
           dur: Math.round(en.duration), status: en.responseStatus || 0,
           t: Math.round((performance.timeOrigin || Date.now()) + en.startTime) });
  }
  try {
    new PerformanceObserver(function (list) {
      if (!cap.on) return;
      list.getEntries().forEach(report);
    }).observe({ type: 'resource', buffered: true });
  } catch (e) {}

  /// App 打开/关闭抓包时调用；打开时补报本页已加载的资源
  cap.setOn = function (on) {
    cap.on = !!on;
    if (cap.on) {
      try { performance.getEntriesByType('resource').forEach(report); } catch (e) {}
    }
  };
})();
"""#
}

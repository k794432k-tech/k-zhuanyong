import Foundation

/// 注入网页的脚本：负责“只显示指定元素”、“点选元素”、“点击提取”
enum InjectedJS {
    static let core = #"""
(function () {
  if (window.__ev) return;
  var cfg = window.__evCfg || { selectors: [], mode: 'browse', filter: true };
  var ev = window.__ev = { selectors: cfg.selectors || [], mode: cfg.mode || 'browse', filter: cfg.filter !== false, multi: !!cfg.multi, hidden: cfg.hidden || [], last: null, selected: [] };
  var STYLE_ID = '__ev_style';
  // 翻译状态：nodes[id] = 文本节点；节点上 __evTr = {id, orig, t, done}
  var tr = ev.tr = { on: false, nodes: {}, next: 1, timer: null };
  var lastCSS = '';

  function post(m) {
    try { window.webkit.messageHandlers.ev.postMessage(m); } catch (e) {}
  }

  function ensureStyle() {
    var s = document.getElementById(STYLE_ID);
    if (!s) {
      s = document.createElement('style');
      s.id = STYLE_ID;
      (document.head || document.documentElement).appendChild(s);
    }
    return s;
  }

  function clearMarks() {
    var list = document.querySelectorAll('.__ev_keep, .__ev_anc, .__ev_hide');
    for (var i = 0; i < list.length; i++) list[i].classList.remove('__ev_keep', '__ev_anc', '__ev_hide');
  }

  var applying = false;
  ev.apply = function () {
    if (!document.documentElement) return;
    applying = true;
    clearMarks();
    var css = '.__ev_hl{outline:3px solid #ff3b30 !important;outline-offset:-2px !important;background-color:rgba(255,59,48,.12) !important;}';
    css += '.__ev_sel{outline:3px solid #007aff !important;outline-offset:-2px !important;background-color:rgba(0,122,255,.14) !important;}';
    var count = 0;
    if (ev.filter && ev.selectors.length && document.body) {
      ev.selectors.forEach(function (sel) {
        var list = [];
        try { list = document.querySelectorAll(sel); } catch (e) {}
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (el.classList.contains('__ev_keep')) continue;
          el.classList.add('__ev_keep');
          count++;
          var p = el.parentElement;
          while (p && p !== document.documentElement) {
            p.classList.add('__ev_anc');
            p = p.parentElement;
          }
        }
      });
      if (count > 0) {
        css += 'body *:not(.__ev_keep):not(.__ev_anc):not(.__ev_keep *){display:none !important;}';
        // 只隐藏无关元素，不改动保留元素和它的上级容器的布局，避免播放器高度变 0 / 错位
        css += 'html.__ev_on, html.__ev_on body{overflow:auto !important;height:auto !important;}';
      }
    }
    if (ev.mode !== 'browse') {
      // iOS 只有“可点击”的元素才会派发 click，所以给所有元素加 cursor:pointer
      css += 'body, body *{cursor:pointer !important;-webkit-touch-callout:none !important;-webkit-user-select:none !important;}';
      css += 'iframe, embed, object{pointer-events:none !important;}';
    }
    // 要隐藏（去掉）的元素
    var hiddenCount = 0;
    if (ev.filter && ev.hidden.length && document.body) {
      ev.hidden.forEach(function (sel) {
        var list = [];
        try { list = document.querySelectorAll(sel); } catch (e) {}
        for (var i = 0; i < list.length; i++) {
          if (!list[i].classList.contains('__ev_hide')) { list[i].classList.add('__ev_hide'); hiddenCount++; }
        }
      });
      if (hiddenCount > 0) css += '.__ev_hide{display:none !important;}';
    }
    if (count > 0) document.documentElement.classList.add('__ev_on');
    else document.documentElement.classList.remove('__ev_on');
    var s = ensureStyle();
    if (css !== lastCSS) { s.textContent = css; lastCSS = css; }
    applying = false;
    post({ type: 'applied', count: count, hiddenCount: hiddenCount });
    // 显示/隐藏变化后，新露出来的文字也要翻译
    if (tr.on) trSchedule();
  };

  ev.set = function (selectors, mode, filter, multi, hidden) {
    ev.selectors = selectors || [];
    if (hidden) ev.hidden = hidden;
    ev.mode = mode || 'browse';
    ev.filter = filter !== false;
    if (typeof multi === 'boolean') ev.multi = multi;
    if (ev.mode === 'browse' || !ev.multi) ev.clearSelection(true);
    ev.apply();
  };

  // ---------- 多选 ----------
  function postSelection() {
    post({ type: 'selection', count: ev.selected.length });
  }

  ev.clearSelection = function (silent) {
    ev.selected.forEach(function (el) { el.classList.remove('__ev_sel'); });
    var rest = document.querySelectorAll('.__ev_sel');
    for (var i = 0; i < rest.length; i++) rest[i].classList.remove('__ev_sel');
    var had = ev.selected.length > 0;
    ev.selected = [];
    if (!silent || had) postSelection();
  };

  function toggleSelect(el) {
    // 点在已选中的元素（或它里面）上 = 取消选中
    var hit = el.closest ? el.closest('.__ev_sel') : null;
    if (hit) {
      hit.classList.remove('__ev_sel');
      ev.selected = ev.selected.filter(function (x) { return x !== hit; });
    } else {
      el.classList.add('__ev_sel');
      ev.selected.push(el);
    }
    postSelection();
  }

  /// 返回所有已选元素的信息（JSON 字符串），按点选顺序
  ev.collect = function () {
    ev.selected = ev.selected.filter(function (x) { return x.isConnected; });
    return JSON.stringify(ev.selected.map(function (el) { return info(el); }));
  };

  // ---------- 生成选择器 ----------
  function validIdent(s) { return /^[A-Za-z_][\w-]*$/.test(s); }

  function uniq(sel) {
    try { return document.querySelectorAll(sel).length === 1; } catch (e) { return false; }
  }

  function cssPath(el) {
    var parts = [];
    while (el && el.nodeType === 1 && el !== document.body && el !== document.documentElement) {
      if (el.id && validIdent(el.id) && document.querySelectorAll('#' + el.id).length === 1) {
        parts.unshift('#' + el.id);
        return parts.join(' > ');
      }
      var tag = el.tagName.toLowerCase();
      var cs = classSelector(el);
      if (cs && uniq(cs)) {
        parts.unshift(cs);
        return parts.join(' > ');
      }
      var part = tag;
      var parent = el.parentElement;
      if (parent) {
        var same = 0, idx = 0;
        for (var i = 0; i < parent.children.length; i++) {
          var c = parent.children[i];
          if (c.tagName === el.tagName) {
            same++;
            if (c === el) idx = same;
          }
        }
        if (same > 1) part += ':nth-of-type(' + idx + ')';
      }
      parts.unshift(part);
      el = parent;
    }
    parts.unshift('body');
    return parts.join(' > ');
  }

  function classSelector(el) {
    var tag = el.tagName.toLowerCase();
    var cls = [];
    for (var i = 0; i < el.classList.length; i++) {
      var c = el.classList[i];
      if (c.indexOf('__ev') === 0) continue;
      // 跳过看起来是动态生成/状态类的 class
      if (!validIdent(c)) continue;
      if (/(^|[-_])(active|hover|focus|show|hide|hidden|playing|paused|open|on|off|selected|current)($|[-_])/i.test(c)) continue;
      if (/[0-9a-f]{6,}/i.test(c)) continue;
      cls.push(c);
    }
    if (!cls.length) return '';
    return tag + '.' + cls.slice(0, 3).join('.');
  }

  // ---------- 播放器识别 ----------
  var PLAYER_SEL = 'video, iframe, embed, object, audio';

  function findPlayerMedia(el) {
    if (el.matches && el.matches(PLAYER_SEL)) return el;
    var inner = el.querySelector(PLAYER_SEL);
    if (inner) return inner;
    // 点到了播放器上的覆盖层：向上找几层，看哪层里有媒体且和点击元素重叠
    var p = el.parentElement, depth = 0;
    var r0 = el.getBoundingClientRect();
    while (p && p !== document.body && depth < 8) {
      var m = p.querySelector(PLAYER_SEL);
      if (m) {
        var r = m.getBoundingClientRect();
        var overlap = !(r.right < r0.left || r.left > r0.right || r.bottom < r0.top || r.top > r0.bottom);
        if (overlap || m.tagName === 'AUDIO') return m;
      }
      p = p.parentElement; depth++;
    }
    return null;
  }

  function playerRoot(media) {
    var r = media.getBoundingClientRect();
    var w = Math.max(r.width, 1), h = Math.max(r.height, 1);
    var root = media;
    var p = media.parentElement;
    while (p && p !== document.body && p !== document.documentElement) {
      var pr = p.getBoundingClientRect();
      // 外层比媒体大太多就停（说明已经到页面布局层了）
      if (pr.width > w * 1.2 + 40 || pr.height > h * 1.5 + 120) break;
      root = p;
      p = p.parentElement;
    }
    return root;
  }

  // ---------- 提取信息 ----------
  function abs(u) {
    try { return new URL(u, location.href).href; } catch (e) { return u || ''; }
  }

  function mediaSrc(m) {
    var u = m.currentSrc || m.src || '';
    if (!u) {
      var s = m.querySelector('source[src]');
      if (s) u = s.getAttribute('src');
    }
    return u ? abs(u) : '';
  }

  function info(el) {
    var root = el;
    // 点在媒体附近时，向上找包含媒体的容器
    if (!root.querySelector('video,audio') && root.tagName !== 'VIDEO' && root.tagName !== 'AUDIO') {
      var up = root.closest('div,section,article,li,figure');
      if (up && up.querySelector('video,audio')) root = up;
    }

    var media = [];
    var mlist = [];
    if (el.tagName === 'VIDEO' || el.tagName === 'AUDIO') mlist.push(el);
    var found = root.querySelectorAll('video,audio');
    for (var i = 0; i < found.length; i++) mlist.push(found[i]);
    mlist.forEach(function (m) {
      var u = mediaSrc(m);
      if (u && !media.some(function (x) { return x.url === u; })) {
        media.push({ kind: m.tagName.toLowerCase(), url: u });
      }
    });
    // 链接本身指向媒体文件
    var mediaRe = /\.(mp4|m4v|mov|webm|m3u8|mp3|m4a|aac|wav|flac|ogg)(\?|#|$)/i;

    var links = [];
    var a0 = el.closest('a[href]');
    var alist = a0 ? [a0] : [];
    var inner = el.querySelectorAll('a[href]');
    for (var j = 0; j < inner.length && alist.length < 60; j++) alist.push(inner[j]);
    alist.forEach(function (a) {
      var u = abs(a.getAttribute('href'));
      if (!u || u.indexOf('javascript:') === 0) return;
      if (links.some(function (x) { return x.url === u; })) return;
      links.push({ title: (a.innerText || a.title || '').trim().slice(0, 120), url: u });
      if (mediaRe.test(u) && !media.some(function (x) { return x.url === u; })) {
        media.push({ kind: /\.(mp3|m4a|aac|wav|flac|ogg)/i.test(u) ? 'audio' : 'video', url: u });
      }
    });

    var images = [];
    var ilist = [];
    if (el.tagName === 'IMG') ilist.push(el);
    var imgs = el.querySelectorAll('img');
    for (var k = 0; k < imgs.length && ilist.length < 60; k++) ilist.push(imgs[k]);
    ilist.forEach(function (img) {
      var u = img.currentSrc || img.src || img.getAttribute('data-src') || '';
      if (u) { u = abs(u); if (images.indexOf(u) < 0) images.push(u); }
    });
    // 背景图
    try {
      var bg = getComputedStyle(el).backgroundImage;
      var mm = bg && bg.match(/url\(["']?(.*?)["']?\)/);
      if (mm && mm[1]) { var bu = abs(mm[1]); if (images.indexOf(bu) < 0) images.push(bu); }
    } catch (e) {}

    var playerSel = '', playerDesc = '';
    var pm = findPlayerMedia(el);
    if (pm) {
      var pr = playerRoot(pm);
      playerSel = cssPath(pr);
      playerDesc = '<' + pm.tagName.toLowerCase() + '>';
      if (pm.tagName === 'IFRAME' || pm.tagName === 'EMBED') {
        var fu = abs(pm.getAttribute('src') || pm.getAttribute('data-src') || '');
        if (fu && !media.some(function (x) { return x.url === fu; })) {
          media.push({ kind: 'iframe', url: fu });
        }
      } else if (media.length === 0) {
        var mu = mediaSrc(pm);
        if (mu) media.push({ kind: pm.tagName.toLowerCase(), url: mu });
      }
    }

    return {
      type: 'picked',
      playerSelector: playerSel,
      playerDesc: playerDesc,
      tag: el.tagName.toLowerCase(),
      selector: cssPath(el),
      classSelector: classSelector(el),
      text: (el.innerText || el.textContent || '').trim().slice(0, 20000),
      href: a0 ? abs(a0.getAttribute('href')) : '',
      media: media,
      images: images,
      links: links
    };
  }

  function flash(el) {
    var old = document.querySelectorAll('.__ev_hl');
    for (var i = 0; i < old.length; i++) old[i].classList.remove('__ev_hl');
    if (el) el.classList.add('__ev_hl');
  }

  ev.unhighlight = function () { flash(null); };

  ev.parent = function () {
    if (!ev.last) return;
    var p = ev.last.parentElement;
    if (!p || p === document.body || p === document.documentElement) return;
    ev.last = p;
    flash(p);
    post(info(p));
  };

  function onTap(e) {
    if (ev.mode === 'browse') return;
    e.preventDefault();
    e.stopPropagation();
    if (e.stopImmediatePropagation) e.stopImmediatePropagation();
    var el = e.target;
    if (el.nodeType !== 1) el = el.parentElement;
    if (!el) return;
    if (ev.multi) {
      toggleSelect(el);
      return;
    }
    ev.last = el;
    flash(el);
    post(info(el));
  }
  window.addEventListener('click', onTap, true);

  // 页面内容变化（动态加载/单页应用）时重新应用
  var timer = null;
  function schedule() {
    if (timer) return;
    timer = setTimeout(function () { timer = null; ev.apply(); }, 300);
  }
  // ---------- 网页翻译（像 Safari 一样原地替换文字） ----------
  var TR_SKIP = 'script,style,noscript,textarea,code,pre,kbd,samp,svg,math,template,iframe,canvas,select,' +
                '[translate="no"],.notranslate,[contenteditable=""],[contenteditable="true"]';
  var WORD_RE = /[A-Za-z\u00C0-\u024F\u0370-\u03FF\u0400-\u04FF\u0590-\u06FF\u0E00-\u0E7F\u3040-\u30FF\u3400-\u9FFF\uAC00-\uD7AF]/;

  function trAccept(n) {
    if (n.__evTr) return false;
    var v = n.nodeValue;
    if (!v || !WORD_RE.test(v)) return false;
    var p = n.parentElement;
    if (!p) return false;
    if (p.closest(TR_SKIP)) return false;
    // 只翻译看得见的（被过滤隐藏的跳过，显示出来时再翻）
    if (!p.getClientRects().length) return false;
    return true;
  }

  function trWalker() {
    return document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
      acceptNode: function (n) { return trAccept(n) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT; }
    });
  }

  ev.trStart = function () { tr.on = true; };

  /// 收集还没翻译的文字（按页面顺序，最多 max 条），返回 JSON 字符串
  ev.trCollect = function (max) {
    var out = [];
    if (!document.body) return '[]';
    var w = trWalker(), n;
    while ((n = w.nextNode()) && out.length < (max || 400)) {
      var id = tr.next++;
      tr.nodes[id] = n;
      n.__evTr = { id: id, orig: n.nodeValue, t: null, done: false };
      out.push({ id: id, text: n.nodeValue.trim().slice(0, 4000) });
    }
    return JSON.stringify(out);
  };

  /// 写回译文：[{id, t}]，保留原来前后的空白
  ev.trApply = function (list) {
    (list || []).forEach(function (x) {
      var n = tr.nodes[x.id];
      if (!n || !n.__evTr || n.__evTr.done) return;
      var o = n.__evTr.orig;
      var lead = o.match(/^\s*/)[0], tail = o.match(/\s*$/)[0];
      var v = lead + x.t + tail;
      n.__evTr.t = v;
      n.__evTr.done = true;
      n.nodeValue = v;
    });
  };

  /// 翻译失败/中断时，把收集了但没翻的放回去，下次还能再收集
  ev.trClearPending = function () {
    for (var id in tr.nodes) {
      var n = tr.nodes[id];
      if (n.__evTr && !n.__evTr.done) { delete n.__evTr; delete tr.nodes[id]; }
    }
  };

  /// 显示原文
  ev.trRestore = function () {
    tr.on = false;
    for (var id in tr.nodes) {
      var n = tr.nodes[id];
      if (n.__evTr) {
        if (n.__evTr.done && n.nodeValue === n.__evTr.t) n.nodeValue = n.__evTr.orig;
        delete n.__evTr;
      }
    }
    tr.nodes = {};
  };

  // 页面有新文字出现时通知 App 继续翻译
  function trSchedule() {
    if (tr.timer) return;
    tr.timer = setTimeout(function () {
      tr.timer = null;
      if (!tr.on || !document.body) return;
      if (trWalker().nextNode()) post({ type: 'trNew' });
    }, 600);
  }

  // ---------- 监听页面变化 ----------
  var mo = new MutationObserver(function (muts) {
    var needApply = false, needTr = false;
    for (var i = 0; i < muts.length; i++) {
      var m = muts[i], t = m.target;
      if (m.type === 'characterData') {
        // 网站自己改了已翻译的文字：标记为未翻译，重新翻
        if (tr.on && t.__evTr && t.__evTr.done && t.nodeValue !== t.__evTr.t) {
          delete t.__evTr;
          needTr = true;
        }
        continue;
      }
      if (t && t.id === STYLE_ID) continue;
      if (t && t.parentNode && t.parentNode.id === STYLE_ID) continue;
      if (tr.on) needTr = true;
      if (needApply) continue;
      if (!ev.hidden.length) {
        if (t && t.nodeType === 1 && t.closest && t.closest('.__ev_keep')) continue;
        if (t && t.nodeType === 3 && t.parentElement && t.parentElement.closest('.__ev_keep')) continue;
      }
      needApply = true;
    }
    if (needApply && !applying) schedule();
    if (needTr) trSchedule();
  });
  mo.observe(document.documentElement, { childList: true, subtree: true, characterData: true });

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', function () { ev.apply(); });
  } else {
    ev.apply();
  }
  window.addEventListener('load', function () { ev.apply(); });
})();
"""#

    /// 生成在页面最开始就写入的配置脚本
    static func configScript(selectors: [String], hidden: [String], mode: String, filter: Bool, multi: Bool) -> String {
        let obj: [String: Any] = ["selectors": selectors, "hidden": hidden, "mode": mode, "filter": filter, "multi": multi]
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return "window.__evCfg = \(json);"
    }

    static func setCall(selectors: [String], hidden: [String], mode: String, filter: Bool, multi: Bool) -> String {
        func js(_ a: [String]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: a)) ?? Data("[]".utf8)
            return String(data: data, encoding: .utf8) ?? "[]"
        }
        return "window.__ev && window.__ev.set(\(js(selectors)), '\(mode)', \(filter ? "true" : "false"), \(multi ? "true" : "false"), \(js(hidden)));"
    }
}

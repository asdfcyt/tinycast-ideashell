import AppKit
import WebKit

// 阅读器：书里的脚注。点「注」「①」「[1]」这类注释标记时，在原地弹出浮框显示注释，不再直接跳到页面底部
extension ReaderController {
    static let footnoteScript = #"""
    (function () {
      if (window.__syFn) { return; }
      var R = window.__syReader;
      if (!R || location.protocol !== 'file:') { return; }
      var T = { paper: ['#f4eee0', '#2c2a24', '#8a5a14'], white: ['#ffffff', '#1d1d1f', '#a8560a'], dark: ['#1b1b1d', '#d6d2c9', '#e9a84c'] };
      var card = null, seq = 0, ctx = null, bypass = false, openY = 0;
      var MARK = /^[\[\(（【〔]?\s*(?:\d{1,3}|[\u2460-\u2473\u24ea\u2776-\u277f\u3251-\u325f]|[a-zA-Z]|注|\*+|†|‡)\s*[\]\)）】〕]?$/;
      var BACK = /^[\s\u21a9\u21b5\u2191\u23ce\u2934\ufe0e\ufe0f←↑返回回到]+$/;
      function post(o) { try { window.webkit.messageHandlers.reader.postMessage(o); } catch (e) {} }
      function close() { if (card) { card.remove(); card = null; ctx = null; } }
      function fragOf(a) {
        var h = a.getAttribute('href') || '', i = h.indexOf('#');
        if (i < 0) { return ''; }
        var f = h.slice(i + 1);
        try { return decodeURIComponent(f); } catch (e) { return f; }
      }
      function isNote(a) {
        if (!a || !fragOf(a) || a.closest('nav,[epub\\:type="toc"],.toc,#toc')) { return false; }
        var t = (a.textContent || '').trim();
        if (BACK.test(t) && !a.querySelector('img')) { return false; }
        var im = a.querySelector('img');
        if (im) { var r = im.getBoundingClientRect(); return r.height < 48 && r.width < 80; }
        var cls = (a.className || '') + ' ' + (a.getAttribute('epub:type') || '') + ' ' + (a.getAttribute('role') || '');
        if (/foot|note|noteref|fnref|endnote|annot/i.test(cls)) { return true; }
        if (a.closest('sup,sub')) { return t.length <= 12; }
        return MARK.test(t);
      }
      function clean(s) {
        return String(s || '').replace(/[\u21a9\u21b5\u2191\u23ce\u2934\ufe0e\ufe0f]/g, '').replace(/\s+/g, ' ').trim();
      }
      function cut(s) { return s.length > 700 ? s.slice(0, 700) + '…' : s; }
      // 从页面里取出注释文字：目标可能是整块（li / p / div），也可能只是个空锚点（<a id="fn1"></a>）后面跟着文字
      function grab(t) {
        var BL = 'li,dd,aside,blockquote,p,td,div,section';
        var own = clean(t.textContent);
        if (t.tagName !== 'A' && t.tagName !== 'SPAN' && own.length >= 2) { return cut(own); }
        var b = t.parentElement ? t.parentElement.closest(BL) : null;
        if (!b) { b = t.parentElement; }
        if (!b) { return ''; }
        var all = clean(b.textContent);
        if (all.length <= 1200) { return cut(all); }
        var rg = document.createRange();
        rg.setStartAfter(t);
        var nxt = null, els = b.querySelectorAll('[id],a[name]');
        for (var i = 0; i < els.length; i++) {
          var e = els[i];
          if (e === t || t.contains(e)) { continue; }
          if (t.compareDocumentPosition(e) & Node.DOCUMENT_POSITION_FOLLOWING) { nxt = e; break; }
        }
        if (nxt) { rg.setEndBefore(nxt); } else { rg.setEndAfter(b.lastChild); }
        return cut(clean(rg.toString()));
      }
      function place(a) {
        var r = a.getBoundingClientRect(), vw = window.innerWidth, vh = window.innerHeight;
        var w = Math.min(380, vw - 28);
        card.style.width = w + 'px';
        var left = Math.max(14, Math.min(r.left + r.width / 2 - w / 2, vw - w - 14));
        card.style.left = left + 'px';
        var h = card.offsetHeight, below = vh - r.bottom - 14, above = r.top - 14;
        var top = (below >= h || below >= above) ? r.bottom + 8 : r.top - h - 8;
        card.style.top = Math.max(10, Math.min(top, vh - h - 10)) + 'px';
      }
      function show(a, text) {
        close();
        var th = T[R.theme] || T.paper, dark = R.theme === 'dark';
        card = document.createElement('div');
        card.id = 'sy-fn';
        card.setAttribute('data-sy-fn', '1');
        card.style.cssText = 'position:fixed;z-index:2147483000;box-sizing:border-box;max-height:min(46vh,320px);overflow:auto;padding:12px 14px 10px;border-radius:12px;' +
          'background:' + th[0] + ';color:' + th[1] + ';border:1px solid ' + (dark ? 'rgba(255,255,255,.16)' : 'rgba(0,0,0,.12)') + ';' +
          'box-shadow:0 10px 32px rgba(0,0,0,' + (dark ? '.5' : '.2') + ');font:13.5px/1.75 -apple-system,"PingFang SC","Helvetica Neue",sans-serif;' +
          '-webkit-user-select:text;user-select:text;text-align:left;text-indent:0;letter-spacing:0';
        var body = document.createElement('div');
        body.textContent = text;
        body.style.cssText = 'white-space:pre-wrap;word-break:break-word';
        var foot = document.createElement('div');
        foot.style.cssText = 'display:flex;justify-content:space-between;align-items:center;margin-top:8px;font-size:12px;opacity:.75';
        var tag = document.createElement('span');
        tag.textContent = '注释';
        var go = document.createElement('a');
        go.textContent = '跳到注释处 ›';
        go.href = '#';
        go.style.cssText = 'color:' + th[2] + ';text-decoration:none;cursor:pointer';
        go.addEventListener('click', function (e) {
          e.preventDefault(); e.stopPropagation();
          var src = a; close();
          bypass = true; try { src.click(); } finally { bypass = false; }
        });
        foot.appendChild(tag); foot.appendChild(go);
        card.appendChild(body); card.appendChild(foot);
        document.body.appendChild(card);
        ctx = a; openY = window.scrollY;
        place(a);
      }
      window.__syFn = {
        reply: function (id, text) {
          var a = pending && pending.id === id ? pending.a : null;
          if (!a || id !== seq) { return; }
          pending = null;
          if (text && String(text).trim()) { show(a, String(text)); }
          else { bypass = true; try { a.click(); } finally { bypass = false; } }
        }
      };
      var pending = null;
      document.addEventListener('click', function (e) {
        if (bypass) { return; }
        if (card && card.contains(e.target)) { return; }
        var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (!a || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || a.closest('[data-sy-fn]')) { close(); return; }
        if (!isNote(a)) { close(); return; }
        e.preventDefault(); e.stopImmediatePropagation();
        if (ctx === a && card) { close(); return; }
        var f = fragOf(a);
        var t = document.getElementById(f) || document.getElementsByName(f)[0];
        // 注释标记自己（目标就在标记里 / 标记的祖先）：当成普通链接
        if (t && (t === a || t.contains(a))) { bypass = true; try { a.click(); } finally { bypass = false; } return; }
        if (t) {
          var txt = grab(t);
          if (txt) { show(a, txt); return; }
        }
        seq += 1;
        pending = { id: seq, a: a };
        post({ fnRef: a.href, fnId: seq });
      }, true);
      document.addEventListener('keydown', function (e) { if (e.key === 'Escape') { close(); } }, true);
      window.addEventListener('scroll', function () { if (card && Math.abs(window.scrollY - openY) > 160) { close(); } }, true);
      window.addEventListener('resize', close);
    })();
    """#
}

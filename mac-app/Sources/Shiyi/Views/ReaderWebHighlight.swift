import AppKit
import SwiftUI
import WebKit

// 阅读器：划线与批注
extension ReaderController {
    /// 划线在页面里的实现：把选中的文字用 <mark> 包起来；按「全文纯文本 + 前后各 24 字」定位，下次打开同一篇再找回来。
    /// 翻译出来的段落（.sy-tr）、AI 条不算正文
    static let hlDefine = #"""
    (function () {
      if (window.__syHL) { return; }
      var open = false;
      function post(o) { try { window.webkit.messageHandlers.reader.postMessage(o); } catch (e) {} }
      // 阅读排版给正文里所有元素都设了 `background:none !important`（选择器带 id，样式表压不过），
      // 所以高亮用行内样式 + !important
      function paint(m, note, flash) {
        m.style.setProperty('background-color', flash ? 'rgba(255,150,30,.8)' : 'rgba(255,200,40,.45)', 'important');
        m.style.setProperty('border-radius', '2px', 'important');
        m.style.setProperty('cursor', 'pointer', 'important');
        m.style.setProperty('border-bottom', note ? '2px solid #e8892b' : 'none', 'important');
      }
      function root() { return document.querySelector('.sy-root') || document.getElementById('Main_Content_Val') || document.querySelector('article') || document.body; }
      function skip(n) { var p = n.parentElement; return !p || !!p.closest('.sy-tr,.sy-ai,script,style,noscript'); }
      function flat() {
        var w = document.createTreeWalker(root(), NodeFilter.SHOW_TEXT), n, list = [], t = '', pos = 0;
        while ((n = w.nextNode())) {
          if (skip(n)) { continue; }
          list.push({ n: n, s: pos });
          t += n.nodeValue; pos += n.nodeValue.length;
        }
        return { list: list, text: t };
      }
      function offsetOf(f, node, off) {
        var i, x;
        if (node.nodeType === 3) {
          for (i = 0; i < f.list.length; i++) { if (f.list[i].n === node) { return f.list[i].s + off; } }
          return -1;
        }
        var ch = node.childNodes[off];
        if (ch) {
          for (i = 0; i < f.list.length; i++) { x = f.list[i]; if (x.n === ch || (ch.contains && ch.contains(x.n))) { return x.s; } }
          for (i = 0; i < f.list.length; i++) { x = f.list[i]; if (ch.compareDocumentPosition(x.n) & 4) { return x.s; } }
          return f.text.length;
        }
        for (i = f.list.length - 1; i >= 0; i--) { x = f.list[i]; if (node.contains(x.n)) { return x.s + x.n.nodeValue.length; } }
        return -1;
      }
      function wrap(s, e, id, note) {
        var f = flat(), i, x, segs = [], first = null;
        for (i = 0; i < f.list.length; i++) {
          x = f.list[i];
          var a = Math.max(s, x.s), b = Math.min(e, x.s + x.n.nodeValue.length);
          if (b > a) { segs.push([x.n, a - x.s, b - x.s]); }
        }
        for (i = 0; i < segs.length; i++) {
          var g = segs[i];
          if (!g[0].nodeValue.slice(g[1], g[2]).trim()) { continue; }
          var r = document.createRange();
          r.setStart(g[0], g[1]); r.setEnd(g[0], g[2]);
          var m = document.createElement('mark');
          m.className = 'sy-hl' + (note ? ' sy-hl-n' : '');
          m.setAttribute('data-hl', id);
          paint(m, note, false);
          try { r.surroundContents(m); if (!first) { first = m; } } catch (err) {}
        }
        return first;
      }
      function marks(id) { return document.querySelectorAll('mark[data-hl="' + id + '"]'); }
      function rectOf(id) {
        var m = marks(id)[0];
        if (!m) { return null; }
        var r = m.getBoundingClientRect();
        return [r.left, r.top, r.width, r.height];
      }
      function find(h) {
        var t = flat().text, p = h.prefix || '', i = t.indexOf(p + h.text + (h.suffix || ''));
        if (i >= 0) { return i + p.length; }
        i = t.indexOf(p + h.text);
        if (i >= 0) { return i + p.length; }
        return t.indexOf(h.text);
      }
      document.addEventListener('click', function (e) {
        var m = e.target && e.target.closest && e.target.closest('mark.sy-hl');
        if (!m) { if (open) { open = false; post({ hlClose: true }); } return; }
        var sel = window.getSelection();
        if (sel && !sel.isCollapsed) { return; }
        var id = m.getAttribute('data-hl'), r = rectOf(id);
        if (!r) { return; }
        open = true;
        post({ hl: id, rect: r, w: window.innerWidth });
      }, true);
      window.addEventListener('scroll', function () { if (open) { open = false; post({ hlClose: true }); } }, { passive: true });
      window.__syHL = {
        add: function (id) {
          var sel = window.getSelection();
          if (!sel || sel.rangeCount === 0 || sel.isCollapsed) { return ''; }
          var rg = sel.getRangeAt(0), f = flat();
          var s = offsetOf(f, rg.startContainer, rg.startOffset), e = offsetOf(f, rg.endContainer, rg.endOffset), t = f.text;
          if (s < 0 || e <= s) { return ''; }
          while (s < e && /\s/.test(t.charAt(s))) { s++; }
          while (e > s && /\s/.test(t.charAt(e - 1))) { e--; }
          if (e - s < 2 || e - s > 3000) { return ''; }
          var h = { id: id, text: t.slice(s, e), prefix: t.slice(Math.max(0, s - 24), s), suffix: t.slice(e, e + 24) };
          if (!wrap(s, e, id, false)) { return ''; }
          sel.removeAllRanges();
          open = true;
          h.rect = rectOf(id); h.w = window.innerWidth;
          return JSON.stringify(h);
        },
        apply: function (list) {
          for (var k = 0; k < list.length; k++) {
            var h = list[k];
            if (marks(h.id).length) { continue; }
            var i = find(h);
            if (i >= 0) { wrap(i, i + h.text.length, h.id, !!h.note); }
          }
        },
        remove: function (id) {
          var ms = marks(id);
          for (var i = 0; i < ms.length; i++) {
            var m = ms[i], p = m.parentNode;
            while (m.firstChild) { p.insertBefore(m.firstChild, m); }
            p.removeChild(m);
            p.normalize();
          }
        },
        setNote: function (id, has) {
          var ms = marks(id);
          for (var i = 0; i < ms.length; i++) { ms[i].classList.toggle('sy-hl-n', !!has); paint(ms[i], !!has, false); }
        },
        locate: function (id) {
          var ms = marks(id);
          if (!ms.length) { return; }
          ms[0].scrollIntoView({ block: 'center', behavior: 'smooth' });
          for (var i = 0; i < ms.length; i++) { paint(ms[i], ms[i].classList.contains('sy-hl-n'), true); }
          setTimeout(function () { for (var j = 0; j < ms.length; j++) { paint(ms[j], ms[j].classList.contains('sy-hl-n'), false); } }, 1400);
        }
      };
    })();
    """#

    func viewRect(_ a: [Double], width vw: Double) -> CGRect? {
        guard a.count == 4, vw > 0 else { return nil }
        let k = Double(webView.bounds.width) / vw
        return CGRect(x: a[0] * k, y: a[1] * k, width: a[2] * k, height: a[3] * k)
    }

    /// 把选中的文字划线；`thenNote` 为真就接着弹出批注小卡片
    func addHighlight(thenNote: Bool) async {
        guard article, let key = positionKey else { return }
        let id = UUID().uuidString
        let r = try? await webView.evaluateJavaScript(Self.hlDefine + ";window.__syHL.add('\(id)')")
        guard let s = r as? String, !s.isEmpty, let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let text = o["text"] as? String else {
            AppModel.current?.showNotice("这段文字没法划线，换个选法试试")
            return
        }
        let h = Highlight(id: id, text: text, prefix: (o["prefix"] as? String) ?? "", suffix: (o["suffix"] as? String) ?? "", created: Date())
        var title = ReadingLog.shared.currentTitle
        if title.isEmpty { title = pageTitle.replacingOccurrences(of: "最新财新周刊｜", with: "") }
        HighlightStore.shared.add(key: key, title: title, link: key, h)
        selection = ""
        selectionRect = nil
        if thenNote, let a = o["rect"] as? [Double], let vw = o["w"] as? Double, let rect = viewRect(a, width: vw) {
            hlEdit = HLEdit(id: id, rect: rect)
        }
    }

    /// 页面加载完：把这篇已有的划线画回去（页面还在重排，隔几次再补一次，已经画好的会跳过）
    func applyHighlights() {
        guard let key = positionKey, webView.url?.path == URL(string: key)?.path else { return }
        let list = HighlightStore.shared.items(key)
        guard !list.isEmpty else { return }
        let arr = list.map { ["id": $0.id, "text": $0.text, "prefix": $0.prefix, "suffix": $0.suffix, "note": $0.note.isEmpty ? "" : "1"] }
        guard let d = try? JSONSerialization.data(withJSONObject: arr), let json = String(data: d, encoding: .utf8) else { return }
        let js = Self.hlDefine + ";window.__syHL.apply(" + json + ")"
        for delay in [0.0, 1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.positionKey == key else { return }
                self.webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func setHighlightNote(_ id: String, _ note: String) {
        guard let key = positionKey else { return }
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        HighlightStore.shared.setNote(key: key, id: id, note: n)
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.setNote('\(id)',\(n.isEmpty ? "false" : "true"))", completionHandler: nil)
    }

    func removeHighlight(_ id: String) {
        guard let key = positionKey else { return }
        HighlightStore.shared.remove(key: key, id: id)
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.remove('\(id)')", completionHandler: nil)
        if hlEdit?.id == id { hlEdit = nil }
    }

    func locateHighlight(_ id: String) {
        webView.evaluateJavaScript("window.__syHL&&window.__syHL.locate('\(id)')", completionHandler: nil)
    }
}

import AppKit
import SwiftUI
import WebKit

/*
 * 阅读辅助（思路和脚本改自 SeekRead 手机端的「语义聚焦 / 行级渐变 / 阅读尺」，纯本地、不依赖 AI）：
 * · 逐句聚焦：当前读到的那一句清晰（带荧光底），其余句子淡下去；跟随滚动（阅读线上的那句是当前句），或用方向键 / 点击推进
 * · 段落阅读尺：只亮当前这一段，其余段落压暗；↑ ↓ 换段，点段落选中，滚动时自动跟随
 * · 自动领读：在逐句聚焦的基础上，一道光按语速（字 / 分钟）逐字滑过当前句，读完自动换句并滚动；底部有迷你播放条
 * · 行级渐变：每一行文字从行首到行尾渐变着色，相邻行方向相反，帮视线换行
 * · 句读辅助：按标点切子句，每个子句首字放大、整句由深到浅渐变
 * 页面里只加样式和包一层 <span>（不改文字），关掉时原样还原。
 */
extension ReaderController {
    /// 传给网页的阅读辅助设置（和排版设置一起推给页面）
    var assistJSON: [String: Any] {
        ["mode": assistMode, "line": lineGuide, "clause": clauseAid, "strength": assistStrength, "dim": rulerDim,
         "fade": lineFade, "theme": lineTheme, "move": sentenceMove, "cpm": pacerCPM]
    }

    /// 有没有开着任何一项阅读辅助（工具栏图标着色用）
    var assistOn: Bool { assistMode != "off" || lineGuide || clauseAid }

    static let assistScript = #"""
    (function () {
      if (window.__syAssist) { return; }
      var R = window.__syReader;
      if (!R) { return; }
      var T = { paper: ['#f4eee0', '#2c2a24', '#8a5a14'], white: ['#ffffff', '#1d1d1f', '#a8560a'], dark: ['#1b1b1d', '#d6d2c9', '#e9a84c'] };
      var CJK = /[\u4e00-\u9fff\u3400-\u4dbf\uf900-\ufaff]/;
      var SKIP = { SCRIPT: 1, STYLE: 1, SVG: 1, MATH: 1, CODE: 1, PRE: 1, TEXTAREA: 1, INPUT: 1, RT: 1, RP: 1, NOSCRIPT: 1 };
      var NEST = 'p,li,blockquote,dd,div,ul,ol,table,section,pre,figure,h1,h2,h3,h4,h5,h6';
      var LINE_THEMES = {
        classic: [[59, 130, 246], [239, 68, 68]], ocean: [[6, 182, 212], [244, 63, 94]], aurora: [[99, 102, 241], [245, 158, 11]],
        forest: [[16, 185, 129], [236, 72, 153]], dusk: [[139, 92, 246], [234, 88, 12]], ember: [[220, 38, 38], [37, 99, 235]]
      };
      function post(o) { try { window.webkit.messageHandlers.reader.postMessage(o); } catch (e) {} }
      function rgbOf(hex) {
        var h = hex.replace('#', '');
        var n = parseInt(h, 16);
        return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
      }
      var S = { root: null, key: '', gen: 0, cfg: null, N: 0, cur: 0, blocks: [], ridx: -1, P: null, lg: null, own: 0 };

      // ── 配置 ──
      function config() {
        var a = R.assist || {};
        var mode = a.mode || 'off';
        var sent = mode === 'sentence' || mode === 'pacer';
        return {
          mode: mode, sent: sent,
          line: !!a.line && !sent, clause: !!a.clause && !sent,
          strength: Math.max(0, Math.min(100, a.strength == null ? 50 : a.strength)),
          dim: Math.max(0.08, Math.min(0.75, a.dim == null ? 0.3 : a.dim)),
          fade: Math.max(0, Math.min(100, a.fade == null ? 70 : a.fade)),
          theme: LINE_THEMES[a.theme] ? a.theme : 'classic',
          move: a.move === 'tap' ? 'tap' : 'scroll',
          cpm: Math.max(120, Math.min(3000, Math.round(a.cpm || 300)))
        };
      }
      function findRoot() { return document.querySelector('.sy-root') || document.getElementById('Main_Content_Val'); }
      function prefix() { return S.root && S.root.id === 'Main_Content_Val' ? 'html.sy-r #Main_Content_Val' : 'html.sy-r .sy-root'; }
      function skipNode(p) {
        return !p || SKIP[p.tagName] || !!p.closest('[data-sf],.sy-tr,.sy-ai');
      }

      // ── 样式 ──
      // 选中文字时，WebKit 会把「行尾换行」的高亮一路填到选择根（默认是整个窗口）的边缘；
      // 把正文容器设成选择根，高亮就只在正文栏内，不会溢到左右留白里
      (function () {
        if (document.getElementById('sy-selroot')) { return; }
        var el = document.createElement('style'); el.id = 'sy-selroot';
        el.textContent = 'html.sy-r .sy-root,html.sy-r #Main_Content_Val{position:relative}';
        document.head.appendChild(el);
      })();
      function ensureStyle(css) {
        var el = document.getElementById('sy-assist-style');
        if (!el) { el = document.createElement('style'); el.id = 'sy-assist-style'; document.head.appendChild(el); }
        el.textContent = css;
      }
      function buildCss(c) {
        var th = T[R.theme] || T.paper, fg = rgbOf(th[1]).join(','), ac = rgbOf(th[2]).join(',');
        var dark = R.theme === 'dark', P = prefix(), o = [], I = c.strength / 100;
        if (c.sent) {
          var dim = (0.64 - 0.44 * I).toFixed(2);
          var curBg = dark ? 'rgba(255,196,64,0.26)' : 'rgba(255,196,0,0.38)';
          var edge = dark ? 'rgba(255,210,100,0.55)' : 'rgba(217,140,0,0.55)';
          o.push(P + ' [data-sf-sent]{-webkit-text-fill-color:rgba(' + fg + ',' + dim + ') !important;' + (c.mode === 'pacer' ? '' : 'transition:-webkit-text-fill-color .16s ease-out;') + '}');
          if (c.mode === 'pacer') {
            o.push(P + ' [data-sf-sent][data-sf-cur]{-webkit-text-fill-color:rgb(' + fg + ') !important;background-color:rgba(' + ac + ',.07) !important;border-radius:3px;-webkit-box-decoration-break:clone;box-decoration-break:clone}');
            o.push('::highlight(sf-read){background-color:' + (dark ? 'rgba(255,170,30,.40)' : 'rgba(255,150,0,.32)') + ';}');
            o.push('::highlight(sf-head){background-color:' + (dark ? 'rgba(255,190,70,.85)' : 'rgba(255,140,0,.70)') + ';}');
          } else {
            o.push(P + ' [data-sf-sent][data-sf-cur]{-webkit-text-fill-color:rgb(' + fg + ') !important;background-color:' + curBg + ' !important;border-radius:3px;box-shadow:0 1.5px 0 ' + edge + ';-webkit-box-decoration-break:clone;box-decoration-break:clone}');
          }
        }
        if (c.mode === 'ruler') {
          var a1 = (1 - c.dim).toFixed(2);
          // 与移动端一致：当前段落外围一张细边卡片（上下沿强调色细线、左右极淡、轻阴影），卡片顶部一排刻度；其余段落压暗
          var cardBg = dark ? 'rgba(30,30,40,.5)' : 'rgba(255,255,255,.4)';
          var bSide = dark ? 'rgba(255,255,255,.05)' : 'rgba(0,0,0,.04)';
          var bAcc = dark ? 'rgba(99,102,241,.4)' : 'rgba(165,180,252,.6)';
          var hi = dark ? 'rgba(255,255,255,.02)' : 'rgba(255,255,255,.8)';
          var shIn = dark ? 'rgba(0,0,0,.4)' : 'rgba(0,0,0,.03)';
          var sh = dark ? 'rgba(0,0,0,.3)' : 'rgba(0,0,0,.04)';
          var tick = dark ? 'rgba(255,255,255,.15)' : 'rgba(0,0,0,.10)';
          var tickM = dark ? 'rgba(255,255,255,.3)' : 'rgba(0,0,0,.20)';
          o.push(P + ' [data-sr]{transition:-webkit-text-fill-color .16s ease-out}');
          // 行级渐变 / 句读辅助的文字是渐变底色 + 透明填充，改文字填充色压不暗，只能给整块降不透明度
          if (c.line || c.clause) {
            o.push(P + ' [data-sr]{transition:opacity .16s ease-out}');
            o.push(P + ' [data-sr]:not([data-sr-active]){opacity:' + a1 + '}');
          } else {
            o.push(P + ' [data-sr]:not([data-sr-active]){-webkit-text-fill-color:rgba(' + fg + ',' + a1 + ') !important}');
          }
          // isolation 造一个层叠上下文，让 z-index:-1 的卡片落在文字后面、页面底色前面
          o.push(P + ' [data-sr][data-sr-active]{-webkit-text-fill-color:rgb(' + fg + ') !important;position:relative !important;isolation:isolate}');
          o.push(P + ' [data-sr][data-sr-active]::before{content:"";position:absolute;top:-8px;bottom:-8px;left:calc(50% - 50vw + 6px);right:calc(50% - 50vw + 6px);background:' + cardBg + ';'
            + 'border-top:1px solid ' + bAcc + ';border-bottom:1px solid ' + bAcc + ';border-left:1px solid ' + bSide + ';border-right:1px solid ' + bSide + ';border-radius:4px;'
            + 'box-shadow:inset 0 1px 0 ' + hi + ',inset 0 -1px 0 ' + shIn + ',0 8px 16px ' + sh + ';pointer-events:none;z-index:-1}');
          o.push(P + ' [data-sr][data-sr-active]::after{content:"";position:absolute;top:-8px;bottom:-8px;left:calc(50% - 50vw + 6px);right:calc(50% - 50vw + 6px);border-radius:4px;pointer-events:none;z-index:-1;opacity:.8;'
            + 'background-image:repeating-linear-gradient(to right,' + tick + ' 0,' + tick + ' 1px,transparent 1px,transparent 8px),repeating-linear-gradient(to right,' + tickM + ' 0,' + tickM + ' 1.5px,transparent 1.5px,transparent 40px);'
            + 'background-position:top left,top left;background-size:100% 4px,100% 8px;background-repeat:no-repeat,no-repeat}');
        }
        if (c.clause) {
          var weak = Math.max(0.2, 0.65 - I * 0.45).toFixed(2), scale = (1.12 + I * 0.12).toFixed(2);
          var strong = 'rgba(' + fg + ',1)';
          if (c.line) {
            o.push(P + ' [data-sf-clause]{display:inline}');
            o.push(P + ' [data-sf-first]{font-size:' + scale + 'em;font-weight:800}');
          } else {
            o.push(P + ' [data-sf-clause]{display:inline;background-image:linear-gradient(to right,' + strong + ',rgba(' + fg + ',' + weak + ')) !important;-webkit-background-clip:text !important;background-clip:text !important;-webkit-text-fill-color:transparent !important;-webkit-box-decoration-break:clone;box-decoration-break:clone}');
            o.push(P + ' [data-sf-first]{font-size:' + scale + 'em;font-weight:800;-webkit-text-fill-color:' + strong + ' !important}');
          }
        }
        // 划线（<mark>）里的字不跟着透明，不然高亮色底下看不见字
        o.push(P + ' .adhd-line-fragment mark,' + P + ' [data-sf-clause] mark{-webkit-text-fill-color:rgb(' + fg + ') !important}');
        o.push(P + ' .adhd-line-fragment{-webkit-box-decoration-break:clone;box-decoration-break:clone}');
        if (c.mode === 'pacer') { o.push('html.sy-r body{padding-bottom:120px !important}'); }
        return o.join('\n');
      }

      // ── 块（段落）──
      function blocks() {
        var list = S.root.querySelectorAll('p,li,blockquote,dd,div,h1,h2,h3,h4,h5,h6'), out = [];
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (el.querySelector(NEST)) { continue; }
          if (el.closest('pre,figure,nav,[data-sf="ui"],.sy-tr,.sy-ai')) { continue; }
          if (!(el.textContent || '').trim()) { continue; }
          if (el.querySelector('a[href^="shiyi-book"]')) { continue; }
          out.push(el);
        }
        return out;
      }
      // ── 还原 ──
      function unwrapAll() {
        var root = S.root;
        if (!root) { return; }
        var list = root.querySelectorAll('span[data-sf-sent],span[data-sf-clause],span[data-sf-first],span.adhd-line-fragment'), parents = [];
        for (var i = 0; i < list.length; i++) {
          var sp = list[i], p = sp.parentNode;
          if (!p) { continue; }
          while (sp.firstChild) { p.insertBefore(sp.firstChild, sp); }
          p.removeChild(sp);
          if (parents.indexOf(p) < 0) { parents.push(p); }
        }
        for (var k = 0; k < parents.length; k++) { try { parents[k].normalize(); } catch (e) {} }
        var rs = root.querySelectorAll('[data-sr],[data-sf-blk]');
        for (var j = 0; j < rs.length; j++) {
          rs[j].removeAttribute('data-sr'); rs[j].removeAttribute('data-sr-active'); rs[j].removeAttribute('data-sf-blk');
        }
      }
      function teardown() {
        S.gen++;
        pacerKill();
        clearHl('sf-read'); clearHl('sf-head');
        var ui = document.getElementById('sf-pacer');
        if (ui) { ui.remove(); }
        unwrapAll();
        var st = document.getElementById('sy-assist-style');
        if (st) { st.textContent = ''; }
        S.N = 0; S.cur = 0; S.blocks = []; S.ridx = -1; S.P = null; S.lg = null;
      }

      // ── 文字模型（逐句 / 领读）──
      function modelOf(el) {
        var w = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, {
          acceptNode: function (n) {
            if (!n.nodeValue) { return NodeFilter.FILTER_REJECT; }
            return skipNode(n.parentElement) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
          }
        });
        var nodes = [], starts = [], text = '', n;
        while ((n = w.nextNode())) { starts.push(text.length); text += n.nodeValue; nodes.push(n); }
        return { nodes: nodes, starts: starts, text: text };
      }
      function sentenceSpans(text) {
        var spans = [], start = 0, re = /[。！？!?…]+[”’」』）)"']*|\.+(?=\s)[”’"')）]*/g, m;
        while ((m = re.exec(text))) {
          var end = m.index + m[0].length;
          while (start < end && /\s/.test(text.charAt(start))) { start++; }
          if (end > start) { spans.push([start, end]); }
          start = end;
        }
        while (start < text.length && /\s/.test(text.charAt(start))) { start++; }
        if (start < text.length) { spans.push([start, text.length]); }
        return spans;
      }
      function wrapSentences(model, ids) {
        for (var ni = 0; ni < model.nodes.length; ni++) {
          var node = model.nodes[ni], base = model.starts[ni], val = node.nodeValue, len = val.length, any = false, k;
          for (k = 0; k < len; k++) { if (ids[base + k]) { any = true; break; } }
          if (!any || !node.parentNode) { continue; }
          var frag = document.createDocumentFragment(), i = 0;
          while (i < len) {
            var f = ids[base + i], j = i + 1;
            while (j < len && ids[base + j] === f) { j++; }
            var piece = val.slice(i, j);
            if (!f) { frag.appendChild(document.createTextNode(piece)); }
            else {
              var span = document.createElement('span');
              span.setAttribute('data-sf', 'sent');
              span.setAttribute('data-sf-sent', String(f));
              span.textContent = piece;
              frag.appendChild(span);
            }
            i = j;
          }
          node.parentNode.replaceChild(frag, node);
        }
      }
      function buildSentences() {
        var bs = blocks();
        for (var i = 0; i < bs.length; i++) {
          var model = modelOf(bs[i]);
          if (!model.text.trim()) { continue; }
          var spans = sentenceSpans(model.text);
          if (!spans.length) { continue; }
          var ids = new Int32Array(model.text.length);
          for (var s = 0; s < spans.length; s++) {
            var id = ++S.N;
            for (var c = spans[s][0]; c < spans[s][1]; c++) { ids[c] = id; }
          }
          wrapSentences(model, ids);
        }
      }
      function sentEls(id) { return S.root.querySelectorAll('[data-sf-sent="' + id + '"]'); }
      function setCur(id) {
        if (id === S.cur) { return; }
        var els, i;
        if (S.cur > 0) { els = sentEls(S.cur); for (i = 0; i < els.length; i++) { els[i].removeAttribute('data-sf-cur'); } }
        S.cur = id;
        if (id > 0) { els = sentEls(id); for (i = 0; i < els.length; i++) { els[i].setAttribute('data-sf-cur', '1'); } }
      }
      function sentRect(id) {
        var els = sentEls(id), all = null;
        for (var i = 0; i < els.length; i++) {
          var rs = els[i].getClientRects();
          for (var j = 0; j < rs.length; j++) {
            var rc = rs[j];
            if (rc.height < 1) { continue; }
            if (!all) { all = { top: rc.top, bottom: rc.bottom }; }
            else { all.top = Math.min(all.top, rc.top); all.bottom = Math.max(all.bottom, rc.bottom); }
          }
        }
        return all;
      }
      // 阅读线（约 40% 屏高）上的元素：先用 elementFromPoint 探测，再在附近找最近的
      function probeAt(selector) {
        var vh = window.innerHeight || 600, vw = window.innerWidth || 800, y0 = vh * 0.4;
        var xs = [0.5, 0.4, 0.6, 0.3, 0.7], dys = [0, 14, -14, 28, -28, 44, -44];
        for (var a = 0; a < dys.length; a++) {
          for (var b = 0; b < xs.length; b++) {
            var el = document.elementFromPoint(vw * xs[b], y0 + dys[a]);
            if (!el || !el.closest) { continue; }
            var hit = el.closest(selector);
            if (hit) { return hit; }
          }
        }
        return null;
      }
      function sentAtLine() {
        var hit = probeAt('[data-sf-sent]');
        if (hit) { return parseInt(hit.getAttribute('data-sf-sent'), 10) || 0; }
        var all = S.root.querySelectorAll('[data-sf-sent]'), vh = window.innerHeight || 600, best = 0, bd = 1e9;
        for (var i = 0; i < all.length; i++) {
          var r = all[i].getBoundingClientRect();
          if (r.bottom < 0 || r.top > vh) { continue; }
          var d = Math.abs((r.top + r.bottom) / 2 - vh * 0.4);
          if (d < bd) { bd = d; best = parseInt(all[i].getAttribute('data-sf-sent'), 10) || 0; }
        }
        return best;
      }
      function scrollTo(top) {
        S.own = Date.now() + 900;
        window.scrollTo({ top: top, behavior: 'smooth' });
      }
      function reveal(r) {
        if (!r) { return; }
        var vh = window.innerHeight || 600;
        if (r.bottom > vh * 0.78 || r.top < vh * 0.14) { scrollTo((window.pageYOffset || 0) + r.top - vh * 0.36); }
      }
      function sentMove(d) {
        var next = S.cur + d;
        if (next < 1 || next > S.N || !sentEls(next).length) { return; }
        setCur(next);
        reveal(sentRect(next));
      }

      // ── 段落阅读尺 ──
      function buildRuler() {
        S.blocks = blocks();
        for (var i = 0; i < S.blocks.length; i++) { S.blocks[i].setAttribute('data-sr', '1'); }
        var hit = probeAt('[data-sr]');
        rulerSet(hit ? S.blocks.indexOf(hit) : nearestBlock(), false);
      }
      function nearestBlock() {
        var vh = window.innerHeight || 600, best = 0, bd = 1e9;
        for (var i = 0; i < S.blocks.length; i++) {
          var r = S.blocks[i].getBoundingClientRect();
          if (r.height <= 0) { continue; }
          var d = Math.abs((r.top + r.bottom) / 2 - vh * 0.4);
          if (d < bd) { bd = d; best = i; }
        }
        return best;
      }
      function rulerSet(i, scroll) {
        if (!S.blocks.length) { return; }
        i = Math.max(0, Math.min(i, S.blocks.length - 1));
        if (S.ridx >= 0 && S.blocks[S.ridx]) { S.blocks[S.ridx].removeAttribute('data-sr-active'); }
        S.ridx = i;
        var el = S.blocks[i];
        el.setAttribute('data-sr-active', '1');
        if (scroll) {
          var r = el.getBoundingClientRect(), vh = window.innerHeight || 600;
          if (!(r.height < vh * 0.5 && r.top >= vh * 0.16 && r.bottom <= vh * 0.74)) {
            scrollTo((window.pageYOffset || 0) + r.top - Math.max(vh * 0.3 - r.height / 2, 60));
          }
        }
      }

      // ── 句读辅助 ──
      var CLAUSE_RE = /([，。！？；、：…]+[”’"'）)》」』】〗〉\s]*)/;
      function splitClauses(text) {
        var parts = text.split(CLAUSE_RE), out = [], cur = '';
        for (var i = 0; i < parts.length; i++) {
          cur += parts[i];
          if (i % 2 === 1) { if (cur.trim()) { out.push(cur); } cur = ''; }
        }
        if (cur.trim()) { if (out.length) { out[out.length - 1] += cur; } else { out.push(cur); } }
        return out;
      }
      function buildClauses() {
        var w = document.createTreeWalker(S.root, NodeFilter.SHOW_TEXT, {
          acceptNode: function (n) {
            if (!n.nodeValue || !n.nodeValue.trim() || !CJK.test(n.nodeValue)) { return NodeFilter.FILTER_REJECT; }
            return skipNode(n.parentElement) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
          }
        });
        var list = [], n;
        while ((n = w.nextNode())) { list.push(n); }
        for (var i = 0; i < list.length; i++) {
          var node = list[i], clauses = splitClauses(node.nodeValue);
          if (clauses.length <= 1) { continue; }
          var frag = document.createDocumentFragment();
          for (var c = 0; c < clauses.length; c++) {
            var clause = clauses[c], wrap = document.createElement('span');
            wrap.setAttribute('data-sf', 'group');
            wrap.setAttribute('data-sf-clause', '1');
            var fi = -1;
            for (var k = 0; k < clause.length; k++) { if (CJK.test(clause.charAt(k))) { fi = k; break; } }
            if (fi >= 0) {
              if (fi > 0) { wrap.appendChild(document.createTextNode(clause.slice(0, fi))); }
              var first = document.createElement('span');
              first.setAttribute('data-sf', 'first');
              first.setAttribute('data-sf-first', '1');
              first.textContent = clause.charAt(fi);
              wrap.appendChild(first);
              if (fi + 1 < clause.length) { wrap.appendChild(document.createTextNode(clause.slice(fi + 1))); }
            } else { wrap.textContent = clause; }
            frag.appendChild(wrap);
          }
          if (node.parentNode) { node.parentNode.replaceChild(frag, node); }
        }
      }

      // ── 行级渐变：按渲染后的行拆分，同一行合成一个渐变 span（background-clip:text）──
      function lineRgb(c, idx) { return LINE_THEMES[c.theme][idx % 2]; }
      function parseRgb(color) {
        var m = (color || '').match(/rgba?\(([^)]+)\)/i);
        if (!m) { return [26, 26, 26]; }
        var p = m[1].split(',').map(function (x) { return parseFloat(x.trim()); });
        return [isNaN(p[0]) ? 26 : p[0], isNaN(p[1]) ? 26 : p[1], isNaN(p[2]) ? 26 : p[2]];
      }
      function colorAt(c, base, line, progress) {
        var fade = line % 2 === 0 ? progress : (1 - progress);
        var strength = Math.max(0.12, 1 - fade * 0.85);
        var opacity = 1 - fade * (c.fade / 100);
        var acc = lineRgb(c, line), rgb = [];
        for (var i = 0; i < 3; i++) { rgb.push(Math.round(base[i] * (1 - strength) + acc[i] * strength)); }
        return 'rgba(' + rgb.join(',') + ',' + opacity.toFixed(2) + ')';
      }
      function leafBlocks() {
        var out = [], list = S.root.querySelectorAll('p,li,blockquote,dd,div,h1,h2,h3,h4,h5,h6,td');
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (el.querySelector(NEST)) { continue; }
          if (el.closest('pre,.sy-tr,.sy-ai,[data-sf="ui"]')) { continue; }
          if (!(el.textContent || '').trim()) { continue; }
          out.push(el);
        }
        return out;
      }
      function startLines(c, gen) {
        var pending = [], range = document.createRange(), bs = leafBlocks();
        for (var i = 0; i < bs.length; i++) {
          var w = document.createTreeWalker(bs[i], NodeFilter.SHOW_TEXT, {
            acceptNode: function (n) {
              if (!n.nodeValue || !n.nodeValue.trim()) { return NodeFilter.FILTER_REJECT; }
              var p = n.parentElement;
              if (!p || p.closest('script,style,pre,code,.adhd-line-fragment,.sy-tr,.sy-ai')) { return NodeFilter.FILTER_REJECT; }
              return NodeFilter.FILTER_ACCEPT;
            }
          });
          var nd;
          while ((nd = w.nextNode())) { pending.push(nd); }
        }
        var rect = S.root.getBoundingClientRect(), cs = getComputedStyle(S.root);
        var left = rect.left + (parseFloat(cs.paddingLeft) || 0);
        var width = Math.max(rect.width - (parseFloat(cs.paddingLeft) || 0) - (parseFloat(cs.paddingRight) || 0), 1);
        var lines = { map: {}, n: 0 }, colorCache = new Map(), pos = 0;
        function lineIndex(top) {
          var key = Math.round(top / 3);
          for (var d = -2; d <= 2; d++) {
            var hit = lines.map[key + d];
            if (hit && Math.abs(hit.top - top) <= 4) { return hit.index; }
          }
          var idx = lines.n++;
          lines.map[key] = { top: top, index: idx };
          return idx;
        }
        function measure(node) {
          var text = node.nodeValue || '', items = [];
          for (var i = 0; i < text.length;) {
            var code = text.charCodeAt(i), len = (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) ? 2 : 1;
            var ch = text.substr(i, len), item = { ch: ch, space: /\s/.test(ch), line: -1, progress: 0 };
            if (!item.space) {
              range.setStart(node, i); range.setEnd(node, i + len);
              var r = range.getBoundingClientRect();
              if (r.width > 0 || r.height > 0) {
                item.line = lineIndex(r.top + r.height / 2);
                item.progress = Math.max(0, Math.min(1, Math.max(0, r.left - left + r.width / 2) / width));
              }
            }
            items.push(item);
            i += len;
          }
          return items;
        }
        function apply(node, items, base) {
          var parent = node.parentNode;
          if (!parent) { return; }
          var out = document.createDocumentFragment(), group = null;
          function flush() {
            if (!group) { return; }
            var body = group.text.replace(/\s+$/, ''), tail = group.text.slice(body.length);
            var span = document.createElement('span');
            span.className = 'adhd-line-fragment';
            span.setAttribute('data-sf', 'line');
            span.textContent = body;
            var g = 'linear-gradient(90deg,' + colorAt(c, base, group.line, group.p0) + ',' + colorAt(c, base, group.line, group.p1) + ')';
            span.style.setProperty('background-image', g, 'important');
            span.style.setProperty('-webkit-background-clip', 'text', 'important');
            span.style.setProperty('background-clip', 'text', 'important');
            span.style.setProperty('-webkit-text-fill-color', 'transparent', 'important');
            out.appendChild(span);
            if (tail) { out.appendChild(document.createTextNode(tail)); }
            group = null;
          }
          for (var k = 0; k < items.length; k++) {
            var it = items[k];
            if (it.space) { if (group) { group.text += it.ch; } else { out.appendChild(document.createTextNode(it.ch)); } continue; }
            if (it.line < 0) { flush(); out.appendChild(document.createTextNode(it.ch)); continue; }
            if (group && group.line !== it.line) { flush(); }
            if (!group) { group = { line: it.line, text: '', p0: it.progress, p1: it.progress }; }
            group.text += it.ch;
            group.p1 = it.progress;
          }
          flush();
          parent.replaceChild(out, node);
        }
        function step() {
          if (gen !== S.gen) { return; }
          var batch = pending.splice(0, 40), measured = [];
          if (!batch.length) { return; }
          for (var b = 0; b < batch.length; b++) {
            var nd = batch[b];
            if (!nd.isConnected || !nd.parentElement) { continue; }
            var pe = nd.parentElement, base = colorCache.get(pe);
            if (!base) { base = parseRgb(getComputedStyle(pe).color); colorCache.set(pe, base); }
            measured.push([nd, measure(nd), base]);
          }
          for (var m = 0; m < measured.length; m++) { try { apply(measured[m][0], measured[m][1], measured[m][2]); } catch (e) {} }
          pos++;
          requestAnimationFrame(step);
        }
        requestAnimationFrame(step);
      }

      // ── CSS Custom Highlight（领读的已读部分 / 光头）──
      var HL = {}, HLR = {};
      function setHl(name, a, ao, b, bo) {
        if (!(window.CSS && CSS.highlights) || typeof Highlight === 'undefined') { return; }
        var r = null;
        try { if (typeof StaticRange !== 'undefined') { r = new StaticRange({ startContainer: a, startOffset: ao, endContainer: b, endOffset: bo }); } } catch (e) { r = null; }
        if (!r) { r = HLR[name] || (HLR[name] = document.createRange()); r.setStart(a, ao); r.setEnd(b, bo); }
        var h = HL[name];
        if (!h) { h = HL[name] = new Highlight(); CSS.highlights.set(name, h); }
        h.clear(); h.add(r);
      }
      function clearHl(name) { try { if (HL[name]) { HL[name].clear(); } } catch (e) {} }

      // ── 自动领读：一道光按语速逐字滑过当前句 ──
      function weight(ch) {
        if (CJK.test(ch)) { return 1; }
        if (/\s/.test(ch)) { return 0.3; }
        if (/[，、；：,;:。！？!?…]/.test(ch)) { return 0.5; }
        if (/[“”‘’「」『』（）()《》—\-]/.test(ch)) { return 0.2; }
        return 0.5;
      }
      function pause(ch) {
        if (/[，、；：,;:]/.test(ch)) { return 0.55; }
        if (/[。！？!?…]/.test(ch)) { return 1.4; }
        return 0;
      }
      function pacerPlan(P) {
        var unit = 60000 / P.cpm, acc = 0;
        P.cum = [];
        for (var i = 0; i < P.text.length; i++) { var ch = P.text.charAt(i); acc += (weight(ch) + pause(ch)) * unit; P.cum.push(acc); }
        P.total = acc;
      }
      function pacerCollect(P) {
        var els = sentEls(P.id);
        P.nodes = []; P.text = '';
        for (var e = 0; e < els.length; e++) {
          var w = document.createTreeWalker(els[e], NodeFilter.SHOW_TEXT), n;
          while ((n = w.nextNode())) { P.nodes.push({ node: n, start: P.text.length, len: n.nodeValue.length }); P.text += n.nodeValue; }
        }
      }
      function pacerLoc(P, idx) {
        for (var i = 0; i < P.nodes.length; i++) {
          var n = P.nodes[i];
          if (idx <= n.start + n.len) { return { node: n.node, off: Math.max(0, idx - n.start) }; }
        }
        var last = P.nodes[P.nodes.length - 1];
        return last ? { node: last.node, off: last.len } : null;
      }
      function pacerValid(P) {
        for (var i = 0; i < P.nodes.length; i++) { if (!P.nodes[i].node.isConnected) { return false; } }
        return true;
      }
      function pacerPaint(idx) {
        var P = S.P;
        if (!P || !P.nodes.length) { return; }
        try {
          if (!pacerValid(P)) { pacerCollect(P); }
          if (idx > 0) { var a = pacerLoc(P, 0), b = pacerLoc(P, idx); if (a && b) { setHl('sf-read', a.node, a.off, b.node, b.off); } } else { clearHl('sf-read'); }
          var h0 = pacerLoc(P, idx), h1 = pacerLoc(P, Math.min(idx + 1, P.text.length));
          if (h0 && h1 && idx < P.text.length) { setHl('sf-head', h0.node, h0.off, h1.node, h1.off); } else { clearHl('sf-head'); }
        } catch (e) {}
      }
      function pacerBlock(id) {
        var el = sentEls(id)[0];
        return el && el.closest ? el.closest('p,li,blockquote,dd,div') : null;
      }
      function pacerActivate(id, lead) {
        var P = S.P, els = sentEls(id);
        if (!P || !els.length) { return false; }
        var prev = P.id ? pacerBlock(P.id) : null;
        P.waitNext = false;
        setCur(id);
        P.id = id; P.idx = 0; P.nodes = []; P.text = ''; P.sc = null;
        pacerCollect(P);
        pacerPlan(P);
        P.elapsed = lead && prev && prev !== pacerBlock(id) ? -300 : 0;
        pacerPaint(0);
        reveal(sentRect(id));
        return true;
      }
      // 打字机式跟读：当前字一过屏幕中线下方，就只滚动「一行」的距离
      function pacerFollow(P, idx) {
        if (!P.nodes.length) { return; }
        try {
          var loc = pacerLoc(P, Math.min(idx, Math.max(0, P.text.length - 1)));
          if (!loc) { return; }
          var rg = document.createRange();
          rg.setStart(loc.node, Math.min(loc.off, Math.max(0, loc.node.nodeValue.length - 1)));
          rg.setEnd(loc.node, Math.min(loc.off + 1, loc.node.nodeValue.length));
          var r = rg.getBoundingClientRect();
          if (r.height < 1) { return; }
          var vh = window.innerHeight || 600, cur = window.pageYOffset || 0;
          var base = (P.sc != null && Math.abs(P.sc - cur) > 1) ? P.sc : cur;
          var over = (r.top + cur - base) - vh * 0.46;
          if (over > r.height * 0.6) { P.sc = base + over; scrollTo(P.sc); }
        } catch (e) {}
      }
      function pacerFrame(ts) {
        var P = S.P;
        if (!P || !P.playing) { if (P) { P.raf = 0; } return; }
        var dt = P.last ? Math.min(ts - P.last, 600) : 0;
        P.last = ts;
        P.elapsed += dt;
        var idx = P.idx;
        while (idx < P.cum.length && P.cum[idx] <= P.elapsed) { idx++; }
        if (idx !== P.idx) { P.idx = idx; pacerPaint(idx); pacerFollow(P, idx); }
        if (P.elapsed >= P.total) {
          var carry = Math.max(0, Math.min(P.elapsed - P.total, 150));
          if (!pacerActivate(P.id + 1, true)) { P.waitNext = true; pacerSet(false); return; }
          P.elapsed += carry;
          P.last = 0;
        }
        P.raf = requestAnimationFrame(pacerFrame);
      }
      function pacerStartId() {
        var vh = window.innerHeight || 600;
        if ((window.pageYOffset || 0) < vh * 0.3) {
          var f = S.root.querySelector('[data-sf-sent]');
          var id = f ? (parseInt(f.getAttribute('data-sf-sent'), 10) || 0) : 0;
          if (id) { return id; }
        }
        return sentAtLine() || 1;
      }
      function pacerUi() {
        var P = S.P;
        if (!P || !P.ui) { return; }
        P.ui.play.textContent = P.playing ? '❚❚' : '▶︎';
        P.ui.lbl.textContent = P.cpm + ' 字/分';
      }
      function pacerSet(play) {
        var P = S.P;
        if (!P) { return; }
        if (play && !P.id) { if (!pacerActivate(pacerStartId(), false)) { return; } }
        P.playing = !!play;
        P.last = 0;
        if (play && !P.raf) { P.raf = requestAnimationFrame(pacerFrame); }
        if (!play && P.raf) { cancelAnimationFrame(P.raf); P.raf = 0; }
        pacerUi();
      }
      function pacerStep(d) {
        var P = S.P;
        if (!P) { return; }
        var base = P.id || sentAtLine() || 1, next = P.id ? base + d : base;
        if (next < 1) { next = 1; }
        if (!pacerActivate(next, false)) { return; }
        P.last = 0;
      }
      function pacerSpeed(delta) {
        var P = S.P;
        if (!P) { return; }
        var old = P.cpm, k = old >= 1200 ? 200 / 60 : old >= 600 ? 100 / 60 : 1;
        if (delta < 0 && old > 600 && old <= 700) { k = 1; }
        P.cpm = Math.max(120, Math.min(3000, old + Math.round(delta * k / 10) * 10));
        if (P.cpm === old) { return; }
        P.elapsed = P.elapsed * (old / P.cpm);
        pacerPlan(P);
        pacerUi();
        post({ pacerSpeed: P.cpm });
      }
      function pacerKill() {
        var P = S.P;
        if (P && P.raf) { cancelAnimationFrame(P.raf); P.raf = 0; }
        if (P) { P.playing = false; }
      }
      function pacerBuild(c) {
        var th = T[R.theme] || T.paper, ac = rgbOf(th[2]).join(',');
        var P = S.P = { cpm: c.cpm, id: 0, idx: 0, nodes: [], text: '', cum: [], total: 0, elapsed: 0, playing: false, last: 0, raf: 0, ui: null, sc: null };
        var bar = document.createElement('div');
        bar.id = 'sf-pacer';
        bar.setAttribute('data-sf', 'ui');
        bar.style.cssText = 'position:fixed;left:50%;transform:translateX(-50%);bottom:26px;z-index:2147483000;display:flex;flex-wrap:nowrap;white-space:nowrap;width:max-content;max-width:calc(100vw - 16px);align-items:center;gap:2px;padding:4px 6px;border-radius:999px;background:rgba(28,26,24,.92);color:#fff;font:600 13px/1 -apple-system,system-ui,sans-serif;box-shadow:0 4px 18px rgba(0,0,0,.32);-webkit-user-select:none;user-select:none;';
        function mk(label, act, extra, tip) {
          var b = document.createElement('button');
          b.textContent = label;
          if (tip) { b.title = tip; }
          b.style.cssText = 'all:unset;box-sizing:border-box;min-width:34px;height:34px;display:flex;align-items:center;justify-content:center;border-radius:17px;font-size:17px;color:#fff;cursor:pointer;' + (extra || '');
          b.addEventListener('click', function (ev) { ev.stopPropagation(); ev.preventDefault(); act(); });
          return b;
        }
        var prev = mk('‹', function () { pacerStep(-1); }, '', '上一句（←）');
        var play = mk('▶︎', function () { pacerSet(!P.playing); }, 'background:rgba(' + ac + ',.95);font-size:15px;margin:0 2px;', '播放 / 暂停（空格）');
        var next = mk('›', function () { pacerStep(1); }, '', '下一句（→）');
        var slow = mk('−', function () { pacerSpeed(-60); }, 'font-size:20px;', '慢一点（↓）');
        var fast = mk('+', function () { pacerSpeed(60); }, 'font-size:20px;', '快一点（↑）');
        var lbl = document.createElement('span');
        lbl.style.cssText = 'min-width:76px;text-align:center;font-size:12px;opacity:.9;white-space:nowrap;flex:none;';
        var sep = document.createElement('span');
        sep.style.cssText = 'width:1px;height:18px;margin:0 4px 0 2px;background:rgba(255,255,255,.22);';
        var exit = mk('✕', function () { pacerSet(false); post({ assistExit: true }); }, 'font-size:15px;opacity:.85;', '退出自动领读');
        [prev, play, next, slow, lbl, fast, sep, exit].forEach(function (n) { bar.appendChild(n); });
        ['mousedown', 'mouseup', 'click'].forEach(function (t) { bar.addEventListener(t, function (ev) { ev.stopPropagation(); }); });
        document.body.appendChild(bar);
        P.ui = { bar: bar, play: play, lbl: lbl };
        pacerUi();
        setTimeout(function () { if (S.P === P && !P.id) { pacerActivate(pacerStartId(), false); } }, 150);
      }

      // ── 事件：滚动跟随 / 点击 / 方向键 ──
      var scTimer = 0, bound = false;
      function onScroll() {
        var c = S.cfg;
        if (!c || !S.root) { return; }
        var follow = (c.mode === 'sentence' && c.move === 'scroll') || c.mode === 'ruler' || c.mode === 'pacer';
        if (!follow) { return; }
        if (scTimer) { clearTimeout(scTimer); }
        scTimer = setTimeout(function () {
          scTimer = 0;
          if (Date.now() < S.own) { return; }
          if (c.mode === 'ruler') {
            var hit = probeAt('[data-sr]'), i = hit ? S.blocks.indexOf(hit) : nearestBlock();
            if (i >= 0 && i !== S.ridx) { rulerSet(i, false); }
          } else if (c.mode === 'pacer') {
            var P = S.P, id = sentAtLine();
            if (P && id && id !== P.id) { pacerActivate(id, false); P.last = 0; }
          } else {
            var sid = sentAtLine();
            if (sid) { setCur(sid); }
          }
        }, 160);
      }
      function onClick(e) {
        var c = S.cfg;
        if (!c || !S.root || c.mode === 'off' || e.button !== 0) { return; }
        var t = e.target;
        if (!t || !t.closest || !S.root.contains(t)) { return; }
        var sel = window.getSelection();
        if (sel && !sel.isCollapsed) { return; }
        if (t.closest('a[href],button,[data-sf="ui"],mark.sy-hl')) { return; }
        if (c.sent) {
          var s = t.closest('[data-sf-sent]');
          if (!s) { return; }
          var id = parseInt(s.getAttribute('data-sf-sent'), 10) || 0;
          if (!id) { return; }
          if (c.mode === 'pacer' && S.P) { pacerActivate(id, false); S.P.last = 0; } else { setCur(id); }
        } else if (c.mode === 'ruler') {
          var b = t.closest('[data-sr]');
          if (b) { var i = S.blocks.indexOf(b); if (i >= 0) { rulerSet(i, false); } }
        }
      }
      function onKey(e) {
        var c = S.cfg;
        if (!c || !S.root || c.mode === 'off') { return; }
        if (e.metaKey || e.ctrlKey || e.altKey) { return; }
        var t = e.target;
        if (t && (/^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName) || t.isContentEditable)) { return; }
        var k = e.key, used = true;
        if (c.mode === 'pacer' && S.P) {
          if (k === ' ') { pacerSet(!S.P.playing); }
          else if (k === 'ArrowRight') { pacerStep(1); }
          else if (k === 'ArrowLeft') { pacerStep(-1); }
          else if (k === 'ArrowUp') { pacerSpeed(60); }
          else if (k === 'ArrowDown') { pacerSpeed(-60); }
          else { used = false; }
        } else if (c.mode === 'sentence') {
          if (k === 'ArrowRight' || (c.move === 'tap' && k === 'ArrowDown')) { if (!S.cur) { setCur(sentAtLine() || 1); } else { sentMove(1); } }
          else if (k === 'ArrowLeft' || (c.move === 'tap' && k === 'ArrowUp')) { if (!S.cur) { setCur(sentAtLine() || 1); } else { sentMove(-1); } }
          else { used = false; }
        } else if (c.mode === 'ruler') {
          if (k === 'ArrowDown' || k === 'ArrowRight') { rulerSet(S.ridx + 1, true); }
          else if (k === 'ArrowUp' || k === 'ArrowLeft') { rulerSet(S.ridx - 1, true); }
          else { used = false; }
        } else { used = false; }
        if (used) { e.preventDefault(); e.stopPropagation(); }
      }
      function bindOnce() {
        if (bound) { return; }
        bound = true;
        window.addEventListener('scroll', onScroll, { passive: true });
        document.addEventListener('click', onClick, true);
        document.addEventListener('keydown', onKey, true);
        var rt = 0;
        window.addEventListener('resize', function () {
          if (!S.cfg || !S.cfg.line) { return; }
          clearTimeout(rt);
          rt = setTimeout(function () { S.key = ''; update(); }, 350);
        });
        // 自定义字体加载完 / 换了：换行位置会变，行级渐变要重算
        try {
          document.fonts.addEventListener('loadingdone', function () {
            if (!S.cfg || !S.cfg.line) { return; }
            clearTimeout(rt);
            rt = setTimeout(function () { S.key = ''; update(); }, 250);
          });
        } catch (e) {}
      }

      // ── 总控 ──
      function update() {
        var c = config(), root = findRoot();
        S.cfg = c;
        if (!root) { return; }
        var want = c.mode !== 'off' || c.line || c.clause;
        var layout = c.line ? [R.size, R.leading, R.width, R.pad, R.font, R.family, R.theme, R.indent, R.justify, Math.round(window.innerWidth / 8), c.theme, c.fade].join('|') : '';
        var key = (want ? [c.sent ? 's' : '', c.mode === 'ruler' ? 'r' : '', c.mode === 'pacer' ? 'p' : '', c.clause ? 'c' : '', c.line ? 'l' : ''].join('') + '#' + layout : 'off');
        var sameRoot = S.root === root;
        if (sameRoot && S.key === key) {
          // 结构没变：只刷新样式（强度 / 压暗 / 主题色），领读的语速立即生效
          if (want) { ensureStyle(buildCss(c)); }
          if (S.P && S.P.cpm !== c.cpm) { var old = S.P.cpm; S.P.cpm = c.cpm; S.P.elapsed = S.P.elapsed * (old / c.cpm); pacerPlan(S.P); pacerUi(); }
          return;
        }
        if (S.root) { var prevRoot = S.root; S.root = prevRoot; teardown(); }
        S.root = root;
        S.key = key;
        if (!want) { return; }
        bindOnce();
        ensureStyle(buildCss(c));
        var gen = S.gen;
        if (c.clause) { buildClauses(); }
        if (c.sent) { buildSentences(); }
        if (c.mode === 'ruler') { buildRuler(); }
        if (c.mode === 'pacer') { pacerBuild(c); }
        if (c.sent && c.mode === 'sentence') { setTimeout(function () { if (gen === S.gen && !S.cur) { var id = sentAtLine(); if (id) { setCur(id); } } }, 160); }
        if (c.line) {
          var go = function () { if (gen === S.gen) { startLines(c, gen); } };
          try { document.fonts.ready.then(function () { setTimeout(go, 120); }); } catch (e) { setTimeout(go, 300); }
        }
      }
      window.__syAssist = { update: update };
      // 正文是页面脚本稍后才标出来的（订阅页 / 单页应用）：隔一会儿看一眼
      var ticks = 0, timer = setInterval(function () {
        ticks++;
        var a = (R.assist && (R.assist.mode !== 'off' || R.assist.line || R.assist.clause));
        if (a && (S.root !== findRoot())) { update(); }
        if (ticks > 30) { clearInterval(timer); }
      }, 1000);
      update();
    })();
    """#
}

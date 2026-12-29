import Foundation

/// 在 AI 模式结果页里读回答的脚本:页面每变一次就把目前的回答文字报给原生侧。
///
/// 页面结构(2026-12-30 实测,iPhone UA,匿名):
/// - 回答在 `[data-container-id="main-col"]`,一段一个 `[data-sfc-cp]`,分几批到,长回答中间会停几秒;
/// - 文字先进 DOM 再淡入,所以直接读 DOM 比等它显示出来更早;
/// - 来源气泡是带 `data-suuid` 的 span(里面是 button);
/// - 写完以后末尾多一块 `data-xid="Gd7Hsc"`:「AI 可能会出错」+ 复制按钮(`data-ignore-copy`)。
///   它出现 = 写完了。段落上的 `data-complete` 不能当写完的标志:长回答中途停顿时它们也都是 true。
///
/// 两个可选项(编辑器用,在装脚本之前设到 window 上,见 `script(rich:findsPicture:)`):
/// - `__c2sRich`:标题 / 粗体两头带记号(`headingMark` / `boldMark` … `endMark`),给有字体层次的正文用;
/// - `__c2sFindsPicture`:多报一个 `p` = 回答里有没有生成的图。
///
/// 只读 `main-col`,不退回 `data-subtree="aimc"`:后者连提问气泡一起包着,会把指令当成译文。
enum AIModeAnswerReader {
    static let messageName = "c2sTranslation"

    static let headingMark: Character = "\u{E001}", boldMark: Character = "\u{E002}", endMark: Character = "\u{E003}"

    static func script(rich: Bool, findsPicture: Bool) -> String {
        "window.__c2sRich = \(rich); window.__c2sFindsPicture = \(findsPicture);\n" + script
    }

    /// 报给原生侧:`{t: 文字, d: 写完了没有}`。`window.__c2sReadAnswer()` 可直接调用(单测用)。
    static let script = #"""
    (function () {
      if (window.__c2sReaderInstalled) { return 'installed'; }
      window.__c2sReaderInstalled = true;
      var MARK = '\uE000';
      var SKIP = /^(SCRIPT|STYLE|TEMPLATE|NOSCRIPT|BUTTON|SVG|TEXTAREA|INPUT|SELECT|IFRAME|VIDEO|AUDIO|CANVAS)$/;
      var BLOCK = /^(DIV|P|H[1-6]|UL|OL|LI|PRE|BLOCKQUOTE|TABLE|TR|SECTION|ARTICLE|HR|DL|DT|DD|FIGURE)$/;
      var FOOTER = '[data-xid="Gd7Hsc"]';

      function answer() { return document.querySelector('[data-container-id="main-col"]'); }

      function skipped(el) {
        var tag = el.tagName.toUpperCase();
        if (SKIP.test(tag)) { return true; }
        if (el.hasAttribute('data-suuid') || el.hasAttribute('data-ignore-copy') || el.matches(FOOTER)) { return true; }
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') { return true; }
        if (/^(button|status|progressbar|menu|dialog|tooltip)$/.test(el.getAttribute('role') || '')) { return true; }
        if (el.hasAttribute('aria-live')) { return true; }
        var style = getComputedStyle(el);
        return style.display === 'none' || style.visibility === 'hidden';
      }

      function read(root) {
        var out = '', afterMark = false; // afterMark:刚写完列表符号,后面第一个块不换行
        var rich = !!window.__c2sRich, inStyle = false;
        function breakLine(count) {
          if (afterMark) { return; }
          if (rich) { // 刚开了标题 / 粗体,里面第一个块不再换行
            var before = out.replace(/[\uE001\uE002]+$/, '');
            if (before !== out && (before === '' || /\n$/.test(before))) { return; }
          }
          var have = 0;
          while (have < out.length && out[out.length - 1 - have] === '\n') { have++; }
          if (out.length === 0) { return; }
          out = out.replace(/[ \t]+$/, '');
          for (; have < count; have++) { out += '\n'; }
        }
        function walk(node, pre) {
          if (node.nodeType === 3) {
            var text = node.nodeValue;
            if (!pre) {
              text = text.replace(/[ \t\r\n]+/g, ' ');
              if (out === '' || /[ \n][\uE001-\uE003]*$/.test(out)) { text = text.replace(/^ /, ''); }
            }
            if (text) { out += text; afterMark = false; }
            return;
          }
          if (node.nodeType !== 1 || skipped(node)) { return; }
          var tag = node.tagName.toUpperCase();
          if (tag === 'BR') { out = out.replace(/ +$/, '') + '\n'; return; }
          if (tag === 'IMG') { return; }
          // 句子中间的名称是一个 display:contents 的 div:没有自己的框,不换行
          var block = BLOCK.test(tag) && getComputedStyle(node).display !== 'contents';
          var tight = tag === 'LI' || tag === 'TR' || tag === 'DT' || tag === 'DD';
          // 列表项里再套的 div / p 不另起段
          var inItem = node.parentElement && node.parentElement.closest('li,td,th') && root.contains(node.parentElement.closest('li,td,th'));
          var gap = tight || inItem ? 1 : 2;
          var before = out.length;
          if (tag === 'LI') { afterMark = false; }
          if (block) { breakLine(gap); }
          if (tag === 'LI') {
            var list = node.parentElement;
            if (list && list.tagName.toUpperCase() === 'OL') {
              var n = parseInt(node.getAttribute('value'), 10);
              if (isNaN(n)) {
                n = parseInt(list.getAttribute('start'), 10);
                if (isNaN(n)) { n = 1; }
                for (var s = node.previousElementSibling; s; s = s.previousElementSibling) {
                  if (s.tagName.toUpperCase() === 'LI') { n++; }
                }
              }
              out += MARK + n + '. ';
            } else {
              out += MARK + '• ';
            }
            afterMark = true;
          }
          var ws = pre;
          if (!ws && (block || tag === 'SPAN' || tag === 'CODE')) { ws = /^(pre|break-spaces)/.test(getComputedStyle(node).whiteSpace); }
          var style = '';
          if (rich && !inStyle) {
            if (/^H[1-6]$/.test(tag) || node.getAttribute('role') === 'heading') { style = '\uE001'; }
            else if (tag === 'B' || tag === 'STRONG' || parseInt(getComputedStyle(node).fontWeight, 10) >= 600) { style = '\uE002'; }
          }
          if (style) { out += style; inStyle = true; }
          for (var k = node.firstChild; k; k = k.nextSibling) { walk(k, ws); }
          if (style) { // 记号收在字后面;粗体末尾那个空格留在外面(「价格: 」+「189」)
            var space = !block && / $/.test(out);
            out = out.replace(/\s+$/, '') + '\uE003' + (space ? ' ' : '');
            inStyle = false;
          }
          if (tag === 'TD' || tag === 'TH') { if (node.nextElementSibling) { out += '\t'; } }
          if (block && out.length > before) { breakLine(gap); }
        }
        for (var i = root.firstChild; i; i = i.nextSibling) { walk(i, false); }
        return out.replace(/^\s+|\s+$/g, '');
      }

      // 写完了没有:末尾那一块出现;认不出它的编号时,看不在代码块里的复制按钮
      function finishedWriting(root) {
        if (root.querySelector(FOOTER)) { return true; }
        var marks = root.querySelectorAll('[data-ignore-copy]');
        for (var i = 0; i < marks.length; i++) {
          var block = marks[i].closest('[data-sfc-cp]');
          if (block && root.contains(block) && !block.querySelector('pre,code')) { return true; }
        }
        return false;
      }

      // 回答里生成的图(来源的小图标、头像不算)
      function hasPicture(root) {
        if (!window.__c2sFindsPicture) { return false; }
        var list = root.querySelectorAll('img,canvas');
        for (var i = 0; i < list.length; i++) {
          var box = list[i].getBoundingClientRect();
          if (box.width >= 160 && box.height >= 110 && !list[i].closest('a[href],[data-suuid]')) { return true; }
        }
        return false;
      }

      window.__c2sReadAnswer = function () {
        var root = answer();
        if (!root) { return { t: '', d: false, p: false }; }
        return { t: read(root), d: finishedWriting(root), p: hasPicture(root) };
      };

      var last = null, lastPicture = false, finished = false, pending = false, settle = null;
      function post(m) { try { window.webkit.messageHandlers.c2sTranslation.postMessage(m); } catch (e) {} }
      function check() {
        if (finished) { return; }
        var now = window.__c2sReadAnswer();
        if (now.t !== last || now.p !== lastPicture) {
          last = now.t;
          lastPicture = now.p;
          clearTimeout(settle);
          settle = null;
          if (now.t || now.p) { post({ t: now.t, d: false, p: now.p }); }
        }
        // 结尾标记出现后再等一小会儿,确认最后一批文字也读到了
        if (!now.t || !now.d || settle) { return; }
        settle = setTimeout(function () {
          settle = null;
          var final = window.__c2sReadAnswer();
          if (final.t !== last || !final.d) { check(); return; }
          finished = true;
          observer.disconnect();
          post({ t: final.t, d: true, p: final.p });
        }, 80);
      }
      var observer = new MutationObserver(function () {
        if (pending || finished) { return; }
        pending = true;
        setTimeout(function () { pending = false; check(); }, 30);
      });
      observer.observe(document, { childList: true, subtree: true, characterData: true, attributes: true,
                                   attributeFilter: ['data-complete', 'data-container-id'] });
      check();
      return 'ok';
    })();
    """#
}

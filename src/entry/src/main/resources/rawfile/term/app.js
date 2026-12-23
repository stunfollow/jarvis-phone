// JARVIS 手机版 · 终端视图（ArkWeb + xterm.js）
// 协议对齐 Workbench lib/terminal-ws.js：
//   客户端 → 服务端：二进制 = 键盘字节；{"type":"resize"}；{"type":"consumed","n"}
//   服务端 → 客户端：二进制 = PTY 输出；{"type":"resize"|"closed"|"error"}
(function () {
  var term = null;
  var fit = null;
  var ws = null;
  var cfg = null;
  var decoder = null;
  var retry = 0;
  var closedByUser = false;
  // 最近一次收到 PTY 输出的时间：TUI 的思考动画会持续吐字节，
  // 原生侧靠它判断「Agent 是否在干活」（supervisor 看不到 TUI 会话）
  var lastDataAt = 0;

  function encode(s) {
    return new TextEncoder().encode(s);
  }

  function send(obj) {
    if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
  }

  // 强制符号用文字形态渲染：把彩色 emoji 变体选择符改成文字变体，
  // 再给容易走 emoji 的符号补 U+FE0E（否则 ● ⏺ 之类会变成彩色小圆球）
  function textPresentation(s) {
    // Claude Code 的这几个符号没有文字字形，系统会用彩色 emoji 字体渲染
    // （⏺ 变成彩色圆球、✳✶✻✽ 变成彩色星号），直接换成等宽的普通字符
    s = s.replace(/\u23FA/g, '\u2022');
    // 思考中的转圈动画靠这一组字符轮换，全拍成 * 就静止了。
    // 映射成一组单宽的 ASCII 转动帧（/ - \ | /），保留「在转」的视觉反馈。
    s = s.replace(/\u2722/g, '/').replace(/\u2733/g, '-')
      .replace(/\u2736/g, '\\').replace(/\u273B/g, '*').replace(/\u273D/g, '/');
    s = s.replace(/\u23F5/g, '\u25B8').replace(/\u23F4/g, '\u25C2');
    s = s.replace(/\u23F8/g, '||').replace(/\u23F9/g, '\u25A0');
    s = s.replace(/\uFE0F/g, '\uFE0E');
    return s.replace(/[\u23E9-\u23FA\u25A0-\u25FF\u2600-\u27BF\u2B00-\u2BFF]/g, function (ch) {
      return ch + '\uFE0E';
    });
  }

  function connect() {
    if (!cfg || !cfg.wsUrl) return;
    // 每次连接用局部引用：旧 socket 的迟到回调不能影响新连接，也不能再拉起重连循环
    var sock = new WebSocket(cfg.wsUrl);
    ws = sock;
    sock.binaryType = 'arraybuffer';

    sock.onopen = function () {
      if (ws !== sock) return;
      retry = 0;
      fit && fit.fit();
      send({ type: 'resize', cols: term.cols, rows: term.rows });
    };

    sock.onmessage = function (ev) {
      if (ws !== sock) return;
      lastDataAt = Date.now();
      if (typeof ev.data === 'string') {
        try {
          var m = JSON.parse(ev.data);
          if (m.type === 'closed') term.write('\r\n[终端已结束]\r\n');
          if (m.type === 'error') term.write('\r\n[错误] ' + (m.message || '') + '\r\n');
        } catch (e) {}
        return;
      }
      var text = textPresentation(decoder.decode(new Uint8Array(ev.data), { stream: true }));
      if (!text) return;
      var bytes = ev.data.byteLength;
      // Workbench 是 autoCredit:false，写完必须回 consumed，否则流控窗口耗尽会卡住
      term.write(text, function () {
        send({ type: 'consumed', n: bytes });
      });
    };

    sock.onclose = function () {
      // 已经换到新 socket / 用户主动关闭：不重连
      if (ws !== sock || closedByUser) return;
      retry += 1;
      var delay = Math.min(300 * Math.pow(2, retry), 5000);
      term.write('\r\n[连接断开，' + Math.round(delay / 1000) + 's 后重连]\r\n');
      setTimeout(function () {
        if (ws !== sock || closedByUser) return;
        connect();
      }, delay);
    };

    sock.onerror = function () {};
  }

  window.initTerm = function (c) {
    // 支持同页切换到另一个会话：先把旧终端和 DOM 清掉，避免叠两层/旧 WS 残留
    if (term) {
      try {
        ws && ws.close();
      } catch (e0) {}
      try {
        term.dispose();
      } catch (e1) {}
      term = null;
    }
    var host = document.getElementById('term');
    if (host) host.innerHTML = '';
    ws = null;
    retry = 0;
    closedByUser = false;
    cfg = c;
    if (c.padTop) document.documentElement.style.setProperty('--pt', c.padTop + 'px');
    if (c.padBottom) document.documentElement.style.setProperty('--pb', c.padBottom + 'px');
    decoder = new TextDecoder('utf-8');
    term = new Terminal({
      // 明确用系统里的等宽字体，避免 ● 之类的符号被颜色 emoji 字体接走
      fontFamily: 'Noto Sans Mono, monospace',
      fontSize: c.fontSize || 12,
      lineHeight: 1.15,
      cursorBlink: true,
      scrollback: 2000,
      convertEol: true,
      theme: {
        background: '#0B0D12',
        foreground: '#D5DEEA',
        cursor: '#00F0FF',
        selectionBackground: '#1E88E566'
      }
    });
    fit = new FitAddon.FitAddon();
    term.loadAddon(fit);
    term.open(document.getElementById('term'));
    fit.fit();
    // 布局稳定后再 fit 一次，避免首次按 80x24 渲染、列数偏少
    setTimeout(function () { try { fit.fit(); } catch (e) {} }, 300);
    term.focus();

    // 键盘：xterm 的隐藏输入框负责 IME，输入直接按字节发给 PTY
    term.onData(function (d) {
      if (ws && ws.readyState === 1) ws.send(encode(d));
    });
    term.onResize(function (size) {
      send({ type: 'resize', cols: size.cols, rows: size.rows });
    });

    window.addEventListener('resize', function () {
      try { fit.fit(); } catch (e) {}
    });
    var ro = new ResizeObserver(function () {
      try { fit.fit(); } catch (e) {}
    });
    ro.observe(document.getElementById('term'));

    connect();
  };

  // 上下滑动 = 滚轮：手指下滑看更早的内容（滚轮上），上滑看更新的内容（滚轮下）。
  // TUI 是备用屏幕、没有本地回滚，只能把滚轮事件发给程序；程序没开鼠标跟踪时退回滚视口。
  // 方向键请点底部按钮。
  (function () {
    var el = document.getElementById('term');
    var lastY = 0;
    var active = false;
    // 滚轮模式：累计位移，够一格才发；未发完的格数逐帧补发
    var acc = 0;
    var pending = 0;
    var flushing = false;
    // 本地回滚模式：按行高累计，碎位移不会再被丢
    var lineAcc = 0;
    var LINE_H = 13;
    var WHEEL_STEP = 16;

    function trackingOn() {
      try {
        return term && term.modes && term.modes.mouseTrackingMode &&
          term.modes.mouseTrackingMode !== 'none';
      } catch (e) {
        return false;
      }
    }

    function sendWheel(up) {
      if (ws && ws.readyState === 1) {
        var cols = (term && term.cols) || 80;
        var rows = (term && term.rows) || 24;
        var cx = Math.max(1, Math.floor(cols / 2));
        var cy = Math.max(1, Math.floor(rows / 2));
        // SGR 鼠标协议：64 = 滚轮上（看更早），65 = 滚轮下（看更新）
        ws.send(encode('\u001b[<' + (up ? 64 : 65) + ';' + cx + ';' + cy + 'M'));
      }
    }

    // 每帧最多补发两格：一快滑不要几十个滚轮同时怼给 PTY，先排好队逐帧发，
    // 既不会排长队卡住，又有一点惯性滑行的手感。
    function flushWheel() {
      flushing = false;
      if (!pending) return;
      var up = pending > 0;
      var n = Math.min(2, Math.abs(pending));
      pending += up ? -n : n;
      for (var i = 0; i < n; i++) sendWheel(up);
      if (pending) scheduleFlush();
    }

    function scheduleFlush() {
      if (flushing) return;
      flushing = true;
      requestAnimationFrame(flushWheel);
    }

    function queueWheel(up) {
      // 最多积压 16 格（约 130ms 的补发尾巴），再多就不要了，避免长尾拖沓
      if (pending > 16) pending = 16;
      if (pending < -16) pending = -16;
      pending += up ? 1 : -1;
      scheduleFlush();
    }

    function localScroll(px) {
      lineAcc += px;
      var lines = Math.trunc(lineAcc / LINE_H);
      if (lines === 0) return;
      lineAcc -= lines * LINE_H;
      try { term && term.scrollLines(-lines); } catch (e2) {}
    }

    function inside(t) {
      return !!t && (el === t || el.contains(t));
    }

    // 挂在 window 捕获阶段：文字/选区层也会先经过这里，保证屏幕任何位置都能滑
    window.addEventListener('touchstart', function (e) {
      if (e.touches.length !== 1 || !inside(e.target)) {
        active = false;
        return;
      }
      lastY = e.touches[0].clientY;
      acc = 0;
      lineAcc = 0;
      pending = 0;
      active = true;
    }, { capture: true, passive: true });

    window.addEventListener('touchmove', function (e) {
      if (!active || e.touches.length !== 1) return;
      var t = e.touches[0];
      var dy = t.clientY - lastY;
      if (dy === 0) return;
      lastY = t.clientY;
      e.preventDefault();
      // 小位移也累计，不再按每次事件四舍五入丢掉
      if (trackingOn()) {
        acc += dy;
        while (acc >= WHEEL_STEP) {
          acc -= WHEEL_STEP;
          queueWheel(true);
        }
        while (acc <= -WHEEL_STEP) {
          acc += WHEEL_STEP;
          queueWheel(false);
        }
      } else {
        localScroll(dy);
      }
    }, { capture: true, passive: false });

    window.addEventListener('touchend', function () {
      active = false;
      acc = 0;
      lineAcc = 0;
      // pending 留着让逐帧补发把这一下走完（惯性），不要清
    }, { capture: true, passive: true });
  })();

  // 原生侧探活：WebSocket 还连着吗（回前台时用它决定要不要重建终端）
  window.termConnected = function () {
    return !!(ws && ws.readyState === 1);
  };

  // 原生侧顶栏工作指示：2 秒内有过输出 = Agent 正在跑（会一直刷思考行）
  window.termBusy = function () {
    return lastDataAt > 0 && (Date.now() - lastDataAt) < 2000;
  };

  window.focusTerm = function () {
    try { term && term.focus(); } catch (e) {}
  };

  // 原生侧特殊键：Esc / Tab / Ctrl-C / 方向键 …
  window.sendKey = function (s) {
    if (ws && ws.readyState === 1) ws.send(encode(s));
    term && term.focus();
  };

  // 原生侧退出前主动断开，避免自动重连
  window.closeTerm = function () {
    closedByUser = true;
    try { ws && ws.close(); } catch (e) {}
  };
})();

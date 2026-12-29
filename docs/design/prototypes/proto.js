// koe · 原型共享控件。旅程和各页场景可直接从 file:// 打开。
(function () {
  // Throwaway Wi-Fi opt-in: skip ALL legacy initialization/storage; normal route is unchanged.
  if (new URLSearchParams(location.search).get('prototype') === 'wifi') return;
  var root = document.documentElement;
  var RATES = ['0.75×', '1.0×', '1.25×', '1.5×', '2.0×'];

  // ---- URL 参数（供 journey-map 以缩放 iframe 嵌入各屏：?embed=1&mode=dark） ----
  // 仅影响呈现：embed 隐藏原型页外壳与悬浮切换器，mode 覆盖本次深浅色且不写 localStorage，
  // 不改变任何屏幕 .mac 窗口的布局（便于导入 Figma / Claude design）。
  var params = new URLSearchParams(location.search);
  var isEmbed = ['1', 'true'].includes(params.get('embed'));
  var memoryOnly = isEmbed || params.get('memory') === '1';
  var urlMode = ['dark', 'light'].includes(params.get('mode')) ? params.get('mode') : null;

  // One-use, same-tab handoff. Direct presets, map frames and new tabs start fresh.
  var stateKey = 'koe-demo-state';
  var standalone = /\/(empty|index|states|user-journey)\.html$/.test(location.pathname);
  window.koeDemoState = null;
  if (!memoryOnly && window.top === window) {
    try {
      var handoff = JSON.parse(sessionStorage.getItem(stateKey));
      sessionStorage.removeItem(stateKey);
      if (!standalone && handoff?.target === location.href) window.koeDemoState = handoff.state;
    } catch {}
  }
  // Discard legacy payloads rather than restoring text from the address bar.
  if (params.has('carry')) {
    params.delete('carry');
    try { history.replaceState(null, '', location.pathname + (params.size ? '?' + params : '')); } catch {}
  }
  window.koeLink = function (href, continueSession = true) {
    var url = new URL(href, location.href);
    url.searchParams.delete('carry');
    if (memoryOnly) url.searchParams.set('memory','1');
    url.searchParams.set('mode', root.dataset.mode || 'light');
    var reset = standalone || /\/(empty|index|states|user-journey)\.html$/.test(url.pathname);
    if (!memoryOnly && window.top === window && continueSession) {
      try {
        sessionStorage.removeItem(stateKey);
        var state = window.koeSnapshot ? window.koeSnapshot() : window.koeDemoState;
        if (!reset && state) sessionStorage.setItem(stateKey, JSON.stringify({target: url.href, state}));
      } catch { /* Storage-disabled previews keep independent preset navigation. */ }
    }
    return url.href;
  };
  document.addEventListener('click', function (e) {
    var link = e.target.closest('a[href]');
    if (link && link.origin === location.origin && link.pathname.endsWith('.html')) {
      var sameTab = !e.metaKey && !e.ctrlKey && !e.shiftKey && !e.altKey && !link.target;
      link.href = window.koeLink(link.getAttribute('href'), sameTab);
    }
  }, true);

  function getSaved(key, fallback) {
    if (memoryOnly) return fallback;
    try { return localStorage.getItem(key) || fallback; } catch (e) { return fallback; }
  }
  function save(key, val) {
    if (memoryOnly) return;
    try { localStorage.setItem(key, val); } catch (e) {}
  }

  // ---- 深浅色 ----
  var initMode = getSaved('koe-agy-mode',
    (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches) ? 'dark' : 'light'
  );
  function setMode(m) {
    root.dataset.mode = m;
    save('koe-agy-mode', m);
    syncControls();
  }
  function toggleMode() {
    setMode(root.dataset.mode === 'dark' ? 'light' : 'dark');
  }

  // ---- 窗口尺寸（1120x720 默认 vs 1020x560 最小） ----
  var initWin = getSaved('koe-agy-win', 'default');
  function setWin(w) {
    root.dataset.win = w;
    save('koe-agy-win', w);
    syncControls();
  }
  function toggleWin() {
    setWin(root.dataset.win === 'min' ? 'default' : 'min');
  }

  // ---- 转录字号（§4：小 13 / 中 15 / 大 18） ----
  var initFont = getSaved('koe-agy-font', 'md');
  function setFontSize(sz) {
    root.dataset.fontSize = sz;
    save('koe-agy-font', sz);
    document.querySelectorAll('[data-set-font]').forEach(function (btn) {
      var active = btn.getAttribute('data-set-font') === sz;
      btn.classList.toggle('on', active);
      btn.setAttribute('aria-pressed', active ? 'true' : 'false');
    });
  }

  // ---- 短提示条（§7.6 约 2 秒） ----
  var toastTimer = null;
  function showToast(msg) {
    var host = document.querySelector('.mac') || document.body;
    var toast = host.querySelector('.toast:not(.toast-demo)');
    if (!toast) {
      toast = document.createElement('div');
      toast.className = 'toast';
      toast.setAttribute('role', 'status');
      toast.setAttribute('aria-live', 'polite');
      host.appendChild(toast);
    }
    toast.textContent = msg;
    toast.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () {
      toast.classList.remove('show');
    }, 2000);
  }

  window.koeToast = showToast;

  // ---- 播放条交互（§7.2 / §8.1） ----
  function initPlaybar() {
    var bars = document.querySelectorAll('.playbar');
    if (!bars.length) return;

    function fmtSec(sec) {
      sec = Math.max(0, Math.round(sec));
      var h = Math.floor(sec / 3600);
      var m = Math.floor((sec % 3600) / 60);
      var s = sec % 60;
      var mm = (h > 0 && m < 10 ? '0' : '') + m;
      var ss = (s < 10 ? '0' : '') + s;
      return h > 0 ? (h + ':' + mm + ':' + ss) : ((m < 10 ? '0' : '') + m + ':' + ss);
    }

    bars.forEach(function (bar) {
      var playBtn = bar.querySelector('[data-act="toggle-play"]');
      var range = bar.querySelector('.scrub-range');
      var curEl = bar.querySelector('[data-role="cur-time"]');
      var rateBtn = bar.querySelector('[data-act="cycle-rate"]');

      function paintRange() {
        if (!range) return;
        var min = Number(range.min || 0);
        var max = Number(range.max || 100);
        var val = Number(range.value || 0);
        var pct = max > min ? ((val - min) / (max - min)) * 100 : 0;
        range.style.setProperty('--pct', pct.toFixed(1) + '%');
      }

      function setPlaying(playing) {
        if (!playBtn) return;
        playBtn.setAttribute('aria-pressed', playing ? 'true' : 'false');
        playBtn.setAttribute('aria-label', playing ? '暂停' : '播放');
        playBtn.setAttribute('title', playing ? '暂停（空格）' : '播放（空格）');
        var icoPause = playBtn.querySelector('.ico-pause');
        var icoPlay = playBtn.querySelector('.ico-play');
        if (icoPause && icoPlay) {
          icoPause.toggleAttribute('hidden', !playing);
          icoPlay.toggleAttribute('hidden', playing);
        }
      }

      if (playBtn) {
        playBtn.addEventListener('click', function () {
          var now = playBtn.getAttribute('aria-pressed') === 'true';
          setPlaying(!now);
        });
      }

      if (range) {
        paintRange();
        range.addEventListener('input', function () {
          paintRange();
          if (curEl) curEl.textContent = fmtSec(Number(range.value));
        });
      }

      bar.querySelectorAll('[data-jump-sec]').forEach(function (btn) {
        btn.addEventListener('click', function () {
          if (!range) return;
          var delta = Number(btn.getAttribute('data-jump-sec'));
          var next = Math.min(Number(range.max), Math.max(0, Number(range.value) + delta));
          range.value = String(next);
          paintRange();
          if (curEl) curEl.textContent = fmtSec(next);
        });
      });

      if (rateBtn) {
        rateBtn.addEventListener('click', function () {
          var idx = RATES.indexOf(rateBtn.textContent.trim());
          var next = RATES[(idx + 1) % RATES.length];
          rateBtn.textContent = next;
          showToast('播放倍速 ' + next);
        });
      }

      window.koeSeek = function (sec, playing) {
        range.value = String(sec);
        paintRange();
        if (curEl) curEl.textContent = fmtSec(Number(range.value));
        if (typeof playing === 'boolean') setPlaying(playing);
      };
    });

    // 空格键播放/暂停（编辑文字或输入框聚焦时不触发，§8.1）
    document.addEventListener('keydown', function (e) {
      if (e.code !== 'Space') return;
      var tag = e.target && e.target.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON' || (e.target && e.target.isContentEditable)) return;
      var activeBtn = document.querySelector('[data-act="toggle-play"]');
      if (!activeBtn || !activeBtn.getClientRects().length || activeBtn.closest('[inert]')) return;
      e.preventDefault();
      activeBtn.click();
    });
  }

  // ---- 更多浮层菜单 ----
  function initMenus() {
    document.querySelectorAll('[data-menu-toggle]').forEach(function (btn) {
      btn.addEventListener('click', function (e) {
        e.stopPropagation();
        var id = btn.getAttribute('data-menu-toggle');
        var menu = document.getElementById(id);
        if (!menu) return;
        var open = menu.classList.toggle('open');
        btn.setAttribute('aria-expanded', open ? 'true' : 'false');
      });
    });
    document.addEventListener('click', function () {
      document.querySelectorAll('.popover-menu.open').forEach(function (m) {
        m.classList.remove('open');
      });
      document.querySelectorAll('[data-menu-toggle]').forEach(function (b) {
        b.setAttribute('aria-expanded', 'false');
      });
    });
  }

  function initInteractions() {
    // 字号切换按钮
    document.querySelectorAll('[data-set-font]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        setFontSize(btn.getAttribute('data-set-font'));
      });
    });

    // 复制 / 导出 / 自定义 toast
    document.querySelectorAll('[data-toast]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        showToast(btn.getAttribute('data-toast'));
      });
    });

    // 设置页标签页
    document.querySelectorAll('.set-tab[data-tab]').forEach(function (tab) {
      tab.addEventListener('click', function () {
        var id = tab.getAttribute('data-tab');
        document.querySelectorAll('.set-tab').forEach(function (t) {
          var on = t === tab;
          t.classList.toggle('on', on);
          t.setAttribute('aria-selected', on ? 'true' : 'false');
        });
        document.querySelectorAll('.set-pane').forEach(function (p) {
          p.classList.toggle('on', p.getAttribute('data-pane') === id);
        });
      });
    });

    // 语义开关
    document.querySelectorAll('.switch[role="switch"]').forEach(function (sw) {
      sw.addEventListener('click', function () {
        var checked = sw.getAttribute('aria-checked') === 'true';
        sw.setAttribute('aria-checked', checked ? 'false' : 'true');
      });
    });

  }

  // ---- 悬浮原型控制条 ----
  function syncControls() {
    var sw = document.getElementById('sw');
    if (!sw) return;
    var modeLabel = root.dataset.mode === 'dark' ? '深色' : '浅色';
    var winLabel = root.dataset.win === 'min' ? '1020×560' : '1120×720';
    var stat = sw.querySelector('.sw-stat');
    if (stat) {
      var text = modeLabel + (document.querySelector('.mac:not(.mac-settings)') ? (' · ' + winLabel) : '');
      stat.textContent = text;
    }
  }

  function mountSwitcher() {
    if (document.getElementById('sw')) return;
    var sw = document.createElement('div');
    sw.id = 'sw';
    sw.setAttribute('aria-label', '原型预览控制');
    var isIndex = /(^|\/)index\.html?$/.test(location.pathname);
    var hasMainWin = !!document.querySelector('.mac:not(.mac-settings)');
    var html = '';
    html += '<a href="user-journey.html">旅程地图</a>';
    if (!isIndex) html += '<a href="index.html">索引</a>';
    html += '<span class="sw-stat"></span>';
    html += '<button type="button" data-sw="mode">d 切深浅</button>';
    if (hasMainWin) html += '<button type="button" data-sw="win">切 1020/1120</button>';
    sw.innerHTML = html;
    sw.addEventListener('click', function (e) {
      var act = e.target.getAttribute('data-sw');
      if (act === 'mode') toggleMode();
      else if (act === 'win') toggleWin();
    });
    document.body.appendChild(sw);
    syncControls();
  }

  // ---- 全局快捷键（§8.1） ----
  document.addEventListener('keydown', function (e) {
    var tag = e.target && e.target.tagName;
    var typing = tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';

    if (document.querySelector('.scrim:not([hidden]):not(.static-demo)')) return;
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'f') {
      var search = document.querySelector('.search-box input');
      if (search) {
        e.preventDefault();
        search.focus();
        search.select();
      }
      return;
    }
    if (typing || e.metaKey || e.ctrlKey || e.altKey) return;
    if (e.key === 'd' || e.key === 'D') toggleMode();
  });

  function init() {
    root.dataset.mode = urlMode || initMode;
    if (isEmbed) document.body.classList.add('embed');
    setWin(isEmbed ? 'default' : initWin);
    setFontSize(isEmbed ? 'md' : initFont);
    if (!isEmbed) mountSwitcher();
    initPlaybar();
    initMenus();
    initInteractions();
  }

  if (document.readyState !== 'loading') init();
  else document.addEventListener('DOMContentLoaded', init);
})();

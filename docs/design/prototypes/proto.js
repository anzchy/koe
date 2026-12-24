// koe macOS v1 原型交互脚本（_agy 优化版）
// 支持：深浅色切换 (d)、默认/最小窗口尺寸切换、转录字号 (小13/中15/大18)、
// 播放条交互 (空格/倍速/进度/点击时间戳跳播)、更多菜单、设置标签与开关、短提示条 (2s)、
// Journey 步进走查 (← → 方向键与步骤栏)。
(function () {
  var root = document.documentElement;
  var RATES = ['0.75×', '1.0×', '1.25×', '1.5×', '2.0×'];

  // ---- URL 参数（供 journey-map 以缩放 iframe 嵌入各屏：?embed=1&mode=dark） ----
  // 仅影响呈现：embed 隐藏原型页外壳与悬浮切换器，mode 覆盖本次深浅色且不写 localStorage，
  // 不改变任何屏幕 .mac 窗口的布局（便于导入 Figma / Claude design）。
  var params = {};
  try {
    (location.search.slice(1) + '&' + location.hash.slice(1)).split('&').forEach(function (kv) {
      var p = kv.split('=');
      if (p[0]) params[p[0]] = decodeURIComponent(p[1] || '');
    });
  } catch (e) {}
  var isEmbed = params.embed === '1' || params.embed === 'true';
  var urlMode = (params.mode === 'dark' || params.mode === 'light') ? params.mode : null;

  function getSaved(key, fallback) {
    try { return localStorage.getItem(key) || fallback; } catch (e) { return fallback; }
  }
  function save(key, val) {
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
    var host = document.querySelector('.jstage.on .mac') || document.querySelector('.mac') || document.body;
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
      var scope = bar.closest('.col-detail') || document;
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
          icoPause.hidden = !playing;
          icoPlay.hidden = playing;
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

      // 点击时间戳跳播并高亮当前段落（§7.3）
      scope.querySelectorAll('.seg-ts[data-sec]').forEach(function (tsBtn) {
        tsBtn.addEventListener('click', function () {
          var sec = Number(tsBtn.getAttribute('data-sec'));
          scope.querySelectorAll('.seg').forEach(function (s) { s.classList.remove('playing'); });
          var seg = tsBtn.closest('.seg');
          if (seg) seg.classList.add('playing');
          if (range) {
            range.value = String(sec);
            paintRange();
          }
          if (curEl) curEl.textContent = fmtSec(sec);
          setPlaying(true);
        });
      });
    });

    // 空格键播放/暂停（编辑文字或输入框聚焦时不触发，§8.1）
    document.addEventListener('keydown', function (e) {
      if (e.code !== 'Space') return;
      var tag = e.target && e.target.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'BUTTON' || (e.target && e.target.isContentEditable)) return;
      var activeBtn = document.querySelector('.jstage.on [data-act="toggle-play"]') ||
        (!document.querySelector('.jstage') ? document.querySelector('[data-act="toggle-play"]') : null);
      if (!activeBtn) return;
      e.preventDefault();
      activeBtn.click();
    });
  }

  // ---- Journey 步进走查（← → 方向键 + 步骤栏） ----
  var journeyState = null;
  function initJourney() {
    var stages = Array.prototype.slice.call(document.querySelectorAll('.jstage'));
    if (!stages.length) return;

    var cur = 0;
    var jbar = document.querySelector('.jbar');
    var prevBtn = null;
    var nextBtn = null;
    var numEl = null;
    var capEl = null;
    var dots = [];

    if (jbar) {
      jbar.innerHTML =
        '<div class="jstep-nav">' +
          '<button type="button" class="btn btn-sm" data-jnav="prev" aria-label="上一步" title="上一步（←）">←</button>' +
          '<span class="jstep-num" aria-live="polite"></span>' +
          '<button type="button" class="btn btn-sm" data-jnav="next" aria-label="下一步" title="下一步（→）">→</button>' +
        '</div>' +
        '<div class="jstep-cap" aria-live="polite"></div>' +
        '<div class="jstep-dots" role="tablist" aria-label="走查步骤"></div>';

      prevBtn = jbar.querySelector('[data-jnav="prev"]');
      nextBtn = jbar.querySelector('[data-jnav="next"]');
      numEl = jbar.querySelector('.jstep-num');
      capEl = jbar.querySelector('.jstep-cap');
      var dotsWrap = jbar.querySelector('.jstep-dots');

      stages.forEach(function (st, idx) {
        var dot = document.createElement('button');
        dot.type = 'button';
        dot.className = 'jstep-dot';
        dot.setAttribute('aria-label', '第 ' + (idx + 1) + ' 步');
        dot.setAttribute('title', '第 ' + (idx + 1) + ' 步');
        dot.addEventListener('click', function () { go(idx); });
        dotsWrap.appendChild(dot);
        dots.push(dot);
      });

      prevBtn.addEventListener('click', function () { go(cur - 1); });
      nextBtn.addEventListener('click', function () { go(cur + 1); });
    }

    function go(idx) {
      cur = Math.max(0, Math.min(stages.length - 1, idx));
      stages.forEach(function (st, i) {
        var active = i === cur;
        st.classList.toggle('on', active);
        st.setAttribute('aria-hidden', active ? 'false' : 'true');
      });
      var stepText = (cur + 1) + '/' + stages.length;
      if (numEl) numEl.textContent = stepText;
      if (capEl) capEl.textContent = stages[cur].getAttribute('data-cap') || '';
      if (prevBtn) prevBtn.disabled = cur === 0;
      if (nextBtn) nextBtn.disabled = cur === stages.length - 1;
      dots.forEach(function (dot, i) {
        var active = i === cur;
        dot.classList.toggle('on', active);
        dot.setAttribute('aria-current', active ? 'step' : 'false');
      });
      journeyState = { cur: cur, total: stages.length };
      syncControls();
    }

    document.addEventListener('keydown', function (e) {
      if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') return;
      var tag = e.target && e.target.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || (e.target && e.target.isContentEditable)) return;
      e.preventDefault();
      go(cur + (e.key === 'ArrowRight' ? 1 : -1));
    });

    go(0);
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

  // ---- 列表行选择 & 设置页标签 & 开关 & 恢复原文 ----
  function initInteractions() {
    // 列表行高亮切换
    document.querySelectorAll('.list-scroll .row').forEach(function (row) {
      row.addEventListener('click', function () {
        var list = row.closest('.list-scroll');
        if (!list) return;
        list.querySelectorAll('.row').forEach(function (r) {
          r.classList.remove('on');
          r.setAttribute('aria-selected', 'false');
        });
        row.classList.add('on');
        row.setAttribute('aria-selected', 'true');
        var title = row.getAttribute('data-title');
        var meta = row.getAttribute('data-meta');
        var h2 = document.querySelector('[data-role="detail-title"]');
        var tbTitle = document.querySelector('[data-role="tb-title"]');
        var sub = document.querySelector('[data-role="detail-sub"]');
        if (title && h2) h2.textContent = title;
        if (title && tbTitle) tbTitle.textContent = title;
        if (meta && sub) sub.textContent = meta;
      });
    });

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

    // 设置页：选择云端引擎时展示上传域名提示（§1.5 / §9）
    var engineSel = document.querySelector('[data-role="engine-select"]');
    var cloudNotice = document.querySelector('[data-role="cloud-notice"]');
    if (engineSel && cloudNotice) {
      var updateNotice = function () {
        var isCloud = engineSel.value !== 'apple';
        cloudNotice.hidden = !isCloud;
      };
      engineSel.addEventListener('change', updateNotice);
      updateNotice();
    }

    // 恢复原文（detail.html §7.3）
    document.querySelectorAll('[data-act="restore-orig"]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var seg = btn.closest('.seg');
        var textEl = seg && seg.querySelector('.seg-text-content');
        var editedBadge = btn.closest('.seg-edited');
        var orig = btn.getAttribute('data-orig');
        if (textEl && orig) textEl.textContent = orig;
        if (editedBadge) editedBadge.hidden = true;
        showToast('已恢复原文');
      });
    });

    // 模态确认框打开/关闭（library.html 删除本机副本）
    document.querySelectorAll('[data-open-dialog]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var dlg = document.getElementById(btn.getAttribute('data-open-dialog'));
        if (dlg) dlg.hidden = false;
      });
    });
    document.querySelectorAll('[data-close-dialog]').forEach(function (btn) {
      btn.addEventListener('click', function () {
        var dlg = btn.closest('.scrim');
        if (dlg) dlg.hidden = true;
        var msg = btn.getAttribute('data-after-toast');
        if (msg) showToast(msg);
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
      if (journeyState) text += ' · ' + (journeyState.cur + 1) + '/' + journeyState.total;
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

    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'f') {
      var search = document.querySelector('.search-box input');
      if (search) {
        e.preventDefault();
        search.focus();
        search.select();
      }
      return;
    }
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'e') {
      if (document.querySelector('[data-toast="已导出"]')) {
        e.preventDefault();
        showToast('已导出');
      }
      return;
    }
    if (typing) return;
    if (e.key === 'd' || e.key === 'D') toggleMode();
    else if (e.key === 'Escape') {
      document.querySelectorAll('.scrim').forEach(function (s) {
        if (!s.classList.contains('static-demo')) s.hidden = true;
      });
    }
  });

  function init() {
    if (isEmbed) {
      document.body.classList.add('embed');
      // 直接设 data-mode，不经 setMode，避免 iframe 覆盖用户保存的深浅色偏好
      root.dataset.mode = urlMode || initMode;
      setWin(initWin);
      setFontSize(initFont);
    } else {
      setMode(initMode);
      setWin(initWin);
      setFontSize(initFont);
      mountSwitcher();
    }
    initJourney();
    initPlaybar();
    initMenus();
    initInteractions();
  }

  if (document.readyState !== 'loading') init();
  else document.addEventListener('DOMContentLoaded', init);
})();

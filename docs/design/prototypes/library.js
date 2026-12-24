// Shared library and detail window. Each scene starts from deterministic demo data.
(() => {
  'use strict';
  const $ = selector => document.querySelector(selector);
  const $$ = selector => [...document.querySelectorAll(selector)];
  const statusIcons = {
    ok: `<span class="st ok" title="已转录" aria-hidden="true"><svg class="ico" viewBox="0 0 16 16" fill="currentColor"><path d="M8 1.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13Zm2.85 4.65a.65.65 0 0 1 .05.92l-3.4 3.7a.65.65 0 0 1-.95.02L5.1 9.35a.65.65 0 1 1 .92-.92l.97.97 2.94-3.2a.65.65 0 0 1 .92-.05Z"/></svg></span>`,
    err: `<span class="st err" title="转录失败" aria-hidden="true"><svg class="ico" viewBox="0 0 16 16" fill="currentColor"><path d="M7.14 2.5a1 1 0 0 1 1.72 0l5.4 9.25A1 1 0 0 1 13.4 13.25H2.6a1 1 0 0 1-.86-1.5l5.4-9.25ZM8 5.75a.7.7 0 0 0-.7.7v2.6a.7.7 0 1 0 1.4 0v-2.6a.7.7 0 0 0-.7-.7Zm0 5.65a.85.85 0 1 0 0-1.7.85.85 0 0 0 0 1.7Z"/></svg></span>`,
    none: `<span class="st none" title="未转录" aria-hidden="true"><svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-dasharray="2.4 2.4" stroke-linecap="round"><circle cx="8" cy="8" r="5.5"/></svg></span>`,
    run: `<span class="st run" title="转录中" aria-hidden="true"><span class="ring"></span></span>`,
  };
  $('.stage').innerHTML = `
    <div class="mac" role="application" aria-label="koe 录音库窗口">
      <div class="split">
        <!-- 栏 1：侧栏（220pt） -->
        <aside class="col-side" aria-label="导航侧栏">
          <div class="col-bar">
            <div class="lights" aria-hidden="true"><i class="r"></i><i class="y"></i><i class="g"></i></div>
            <span class="tb-brand">koe</span>
            <span class="tb-sp"></span>
            <a class="toolico" href="settings.html" aria-label="打开设置（⌘,）" title="设置（⌘,）">
              <svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="8" cy="8" r="2.2"/><path d="M8 2v1.4M8 12.6V14M2 8h1.4M12.6 8H14M3.8 3.8l1 1M11.2 11.2l1 1M12.2 3.8l-1 1M4.8 11.2l-1 1"/></svg>
            </a>
          </div>

          <nav class="side-nav" aria-label="录音库与录音卡">
            <div class="side-h">录音库</div>
            <button type="button" class="side-item on" aria-current="page">
              <span class="sym"><svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true"><path d="M2 8v0M4.5 5.5v5M7 3v10M9.5 4.5v7M12 6v4M14 8v0"/></svg></span>
              <span>全部录音</span>
              <span class="n tnum">7</span>
            </button>
            <button type="button" class="side-item">
              <span class="sym"><svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-dasharray="2.4 2.4" stroke-linecap="round" aria-hidden="true"><circle cx="8" cy="8" r="5.5"/></svg></span>
              <span>未转录</span>
              <span class="n tnum">2</span>
            </button>
            <button type="button" class="side-item">
              <span class="sym"><svg class="ico" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M7.14 2.5a1 1 0 0 1 1.72 0l5.4 9.25A1 1 0 0 1 13.4 13.25H2.6a1 1 0 0 1-.86-1.5l5.4-9.25ZM8 5.75a.7.7 0 0 0-.7.7v2.6a.7.7 0 1 0 1.4 0v-2.6a.7.7 0 0 0-.7-.7Zm0 5.65a.85.85 0 1 0 0-1.7.85.85 0 0 0 0 1.7Z"/></svg></span>
              <span>转录失败</span>
              <span class="n tnum">1</span>
            </button>

            <div class="side-h">录音卡</div>
            <a class="side-item" href="card.html">
              <span class="sym"><svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="4" width="6.5" height="8" rx="1.5"/><path d="M10.8 6.2a2.6 2.6 0 0 1 0 3.6M12.8 4.4a5.2 5.2 0 0 1 0 7.2"/></svg></span>
              <span>Get-3A7F2C</span>
              <span class="n tnum">2</span>
            </a>
          </nav>

          <div class="side-foot">
            <a class="device-card" href="card.html" aria-label="录音卡 Get-3A7F2C，已连接，电量 90%，2 条待下载">
              <span class="dot ok" aria-hidden="true"></span>
              <div class="device-meta">
                <div class="device-status">已连接</div>
                <div class="device-sub">电量 <span class="tnum">90%</span> · 待下载 <span class="tnum">2</span> 条</div>
              </div>
            </a>
          </div>
        </aside>

        <!-- 栏 2：录音列表（320pt） -->
        <section class="col-list" aria-label="录音列表">
          <div class="col-bar">
            <a class="btn pri" href="card.html" title="从录音卡下载新录音（⌘R 刷新）">
              <svg class="ico ico-sm" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="8" cy="8" r="6"/><path d="M8 5v5.5M5.5 8.5 8 11l2.5-2.5"/></svg>
              <span>下载</span>
            </a>
            <label class="search-box">
              <svg class="ico ico-sm" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true"><circle cx="7" cy="7" r="4.5"/><path d="m10.5 10.5 3 3"/></svg>
              <input type="search" placeholder="搜索录音" aria-label="搜索录音">
              <span class="kbd" aria-hidden="true">⌘F</span>
            </label>
          </div>

          <div id="storage"></div>
          <div class="list-scroll" role="listbox" aria-label="录音分组列表">
          </div>
        </section>

        <!-- 栏 3：录音详情（默认 580pt，最小 480pt） -->
        <main class="col-detail" aria-label="录音详情">
          <div class="col-bar">
            <span class="tb-title" data-role="tb-title">产品周会</span>
            <span class="tb-sp"></span>
            <div class="seg-ctl" role="group" aria-label="转录字号">
              <button type="button" data-set-font="sm" aria-pressed="false" title="小字号 13 pt">小</button>
              <button type="button" data-set-font="md" class="on" aria-pressed="true" title="中字号 15 pt">中</button>
              <button type="button" data-set-font="lg" aria-pressed="false" title="大字号 18 pt">大</button>
            </div>
            <button type="button" class="btn btn-sm" data-copy>复制</button>
            <button type="button" class="btn btn-sm" data-export title="导出转录（⌘E）">导出</button>
            <div class="menu-anchor">
              <button type="button" class="toolico" data-menu-toggle="more-menu" aria-haspopup="menu" aria-expanded="false" aria-label="更多操作" title="更多操作">
                <svg class="ico" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><circle cx="3.5" cy="8" r="1.2"/><circle cx="8" cy="8" r="1.2"/><circle cx="12.5" cy="8" r="1.2"/></svg>
              </button>
              <div class="popover-menu" id="more-menu" role="menu">
                <button type="button" class="popover-item" role="menuitem" data-rename><span>改名</span></button>
                <button type="button" class="popover-item" role="menuitem" data-redo><span>重新转录</span></button>
                <button type="button" class="popover-item" role="menuitem" data-reveal><span>在访达中显示</span></button>
                <div class="popover-sep" role="separator"></div>
                <button type="button" class="popover-item danger" role="menuitem" data-delete>
                  <span>删除本机副本</span>
                  <span class="shortcut">⌘⌫</span>
                </button>
              </div>
            </div>
          </div>

          <div class="detail-head">
            <div class="detail-id">
              <span class="badge badge-detail" aria-hidden="true"><svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"><path d="M2 8v0M4.5 5.5v5M7 3v10M9.5 4.5v7M12 6v4M14 8v0"/></svg></span>
              <div class="detail-id-text">
                <h2 data-role="detail-title">产品周会</h2>
                <div class="detail-sub tnum" data-role="detail-sub">12月23日 17:30 · 48:12 · 9.1 MB</div>
              </div>
            </div>
            <div class="detail-sources">
              <span class="source-tag is-card">
                <svg class="ico ico-sm" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="4" width="6.5" height="8" rx="1.5"/><path d="M10.8 6.2a2.6 2.6 0 0 1 0 3.6M12.8 4.4a5.2 5.2 0 0 1 0 7.2"/></svg>
                <span>录音卡 Get-3A7F2C</span>
              </span>
              <select class="input" aria-label="转录版本" hidden></select>
              <span class="source-tag">
                <svg class="ico ico-sm" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 1.8 3 3.8v3.9c0 3.1 2.1 5.6 5 6.5 2.9-.9 5-3.4 5-6.5V3.8L8 1.8Z"/><rect x="6.2" y="7.5" width="3.6" height="2.8" rx=".6"/><path d="M7 7.5V6.6a1 1 0 0 1 2 0v.9"/></svg>
                <span>本机 · Apple 转写</span>
              </span>
            </div>
          </div>

          <div class="detail-scroll">
            <div id="notice"></div>
            <div class="transcript"></div>
          </div>

          <div class="playbar" role="region" aria-label="播放控制">
            <button type="button" class="pbtn" data-jump-sec="-15" aria-label="后退 15 秒" title="后退 15 秒">
              <svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3.5 6.5A5 5 0 1 1 4 11"/><path d="M3.5 3.5v3h3"/></svg>
            </button>
            <button type="button" class="pbtn play" data-act="toggle-play" aria-pressed="true" aria-label="暂停" title="暂停（空格）">
              <svg class="ico ico-pause" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><rect x="4" y="3" width="2.8" height="10" rx=".8"/><rect x="9.2" y="3" width="2.8" height="10" rx=".8"/></svg>
              <svg class="ico ico-play" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" hidden><path d="M4.5 3.2a.8.8 0 0 1 1.2-.7l7.5 4.8a.8.8 0 0 1 0 1.4l-7.5 4.8a.8.8 0 0 1-1.2-.7V3.2Z"/></svg>
            </button>
            <button type="button" class="pbtn" data-jump-sec="15" aria-label="前进 15 秒" title="前进 15 秒">
              <svg class="ico" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12.5 6.5A5 5 0 1 0 12 11"/><path d="M12.5 3.5v3h-3"/></svg>
            </button>
            <div class="scrub-wrap">
              <input class="scrub-range" type="range" min="0" max="2892" value="760" aria-label="播放进度">
            </div>
            <div class="time-readout"><span data-role="cur-time">12:40</span> / <span>48:12</span></div>
            <button type="button" class="rate-btn tnum" data-act="cycle-rate" aria-label="切换播放倍速" title="点击切换倍速">1.0×</button>
          </div>
        </main>
      </div>

      <div class="scrim" role="dialog" aria-modal="true" aria-labelledby="dialog-title" hidden>
        <form class="dialog"></form>
      </div>
    </div>`;

  const params = new URLSearchParams(location.search);
  const multi = location.pathname.endsWith('progress.html');
  const scene = params.get('scene') || (location.pathname.endsWith('detail.html') ? 'play' : 'library');
  const record = params.get('record') || 'client';
  const engine = ['openai', 'apple'].includes(params.get('engine')) ? params.get('engine') : scene === 'transcribing' ? 'apple' : 'gemini';
  const sources = {apple: '本机 · Apple 转写', openai: '云端 · OpenAI 兼容', gemini: '云端 · Gemini'};
  const first = ['ready', 'transcribing', 'read'].includes(scene) || params.get('single') === '1';
  const labels = {queued: '排队中', ok: '已转录', none: '未转录', err: '转录失败', run: '转录中 · 45%'};
  const search = $('.search-box input');
  const list = $('.list-scroll');
  const scroll = $('.detail-scroll');
  const transcript = $('.transcript');
  const range = $('.scrub-range');
  const versions = $('.detail-sources select');
  const filters = ['all', 'none', 'err'];
  const sidebar = $$('button.side-item');
  const badge = $('.badge-detail').cloneNode(true);
  badge.classList.remove('badge-detail');
  const esc = value => String(value).replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
  const clock = sec => new Date(sec * 1000).toISOString().slice(sec >= 3600 ? 12 : 14, 19);
  const make = (id, title, group, date, duration, size, rows, state = 'ok') => ({
    id, title, group, date, duration, size, state, pos: 0, active: 0,
    drafts: [{engine: 'apple', rows: rows.map(([at, text]) => ({at, text}))}]
  });

  const client = make('client', '客户访谈', '昨天', '12月22日 10:30', 3753, 11.8, [
    [0, '今天主要想了解你们现在整理会议记录的流程。'],
    [18, '基本靠手记，会后再补，经常漏掉关键数字和结论。'],
    [40, '如果录音能自动转录成文字、还能点时间跳回去听，会有帮助吗？'],
    [65, '当然，尤其是能确认是谁说的那句，回听时省很多时间。'],
    [560, '我们希望先在本机核对内容，确认后再发给参加会议的同事。'],
    [1080, '交付时间暂定下周三。原始录音保存在本机，会议记录由项目经理整理。']
  ]);
  const group = [
    client,
    make('review', '需求评审（重录）', '本周', '12月21日 14:20', 2468, 7.8, [[0,'今天重新确认下载失败时的提示。'], [45,'中断后可以重新下载，完整校验后才出现在录音库。']]),
    make('call', '电话沟通', '本周', '12月21日 10:20', 372, 1.2, [[0,'明天上午十点方便通话吗？'], [12,'可以，我会提前发会议材料。']])
  ];
  const daily = [
    make('weekly', '产品周会', '今天', '12月23日 17:30', 2892, 9.1, [
      [0, '大家好，今天先过一下这周的进度，然后讨论下个版本的排期。'],
      [192, '先说下载。连接断开时，要告诉用户哪一条录音需要重试。'],
      [760, '接下来讨论排期。Mac 端先做三栏主界面、详情和设置。'],
      [1308, '默认用本机 Apple 转写，需要区分说话人时可以换用云端引擎。'],
      [2060, '录音需要能放到访达里，导出的文字还要方便继续编辑。']
    ]),
    make('design', '和设计师过稿', '今天', '12月23日 14:05', 1360, 4.3, [[0,'今天一起看新版录音库。'], [70,'选中录音时，右侧的播放条也要随之切换。']], 'none'),
    client,
    make('memo', '12月22日 09:15 的录音', '昨天', '12月22日 09:15', 499, 1.6, [[0,'上午先去办公室，下午安排两场访谈。']], 'none'),
    make('failed', '需求评审', '本周', '12月21日 15:20', 2210, 7, [[0,'这一版最重要的是稳定下载。'], [82,'验收时还要检查长录音能不能完整回听。']], 'err'),
    make('one', '一对一', '本周', '12月21日 11:00', 1082, 3.4, [[0,'这周哪些任务需要其他同事配合？'], [46,'希望下周一起回顾用户反馈。']]),
    make('quarter', '季度复盘', '更早 · 11 月', '11月28日 16:00', 6080, 19.2, [[0,'本季度完成三个试点项目。'], [220,'下季度先整理试点经验，再扩展到其他城市。']])
  ];
  const carried = window.koeDemoState;
  const dailyDownload = params.get('daily') === '1';
  const done = (params.get('done') ?? (dailyDownload ? 'client' : '')).split(',');
  const incoming = group.filter(r => record === 'all' || r.id === record || done.includes(r.id));
  const showCardOnly = carried ? carried.daily === false : (first && !dailyDownload) || ['review','call'].includes(record) && !dailyDownload;
  const existing = scene === 'library' && params.has('done') && !done.includes('client')
    ? daily.filter(r => r !== client) : daily;
  let recordings = showCardOnly && incoming.length ? incoming : [...existing, ...incoming.filter(r => r !== client)];
  let selected = (scene === 'library' ? daily[0] : scene === 'failed' ? daily[4] :
    scene === 'manage' ? daily[6] : recordings.find(r => r.id === record)) || recordings[0];
  if (record === 'all') selected = incoming.find(r => !done.includes(r.id)) || selected;
  let filter = filters.includes(params.get('filter')) ? params.get('filter') : 'all';
  let editing = -1;
  const current = () => selected.drafts[selected.active];
  const bodyOf = r => r.drafts[r.active].rows.map(seg => seg.missing ? '［本段转录失败］' : seg.edit || seg.text).join('\n');
  const canRead = r => r.state === 'ok' || r.partial || r.redo;

  if (['ready','transcribing','read'].includes(scene)) recordings.forEach(r => {
    if (record === 'all' ? !done.includes(r.id) : r === selected) {
      r.state = scene === 'ready' ? 'none' : scene === 'transcribing' ? (r === selected ? 'run' : 'queued') : 'ok';
    }
  });
  if (multi) daily[0].state = 'run';
  if (scene === 'retry') client.pos = 560;
  if (scene === 'model') Object.assign(client, {state: 'none', modelMissing: true});
  if (scene === 'partial') {
    client.partial = true;
    client.state = 'err';
    client.drafts[0].rows[4].missing = true;
  }
  if (['play','export','saved','finder','cloud-progress','versions'].includes(scene)) {
    client.drafts[0].rows[2].edit = '如果录音下载到本机后自动转录、还能点时间跳回去听，会有帮助吗？';
  }
  if (multi) {
    $('.device-status').textContent = '下载中 · 62%';
    $('.device-sub').textContent = '需求评审（重录） · 约剩 14 分钟';
    $('.device-card .dot').className = 'dot run';
  }
  if (scene === 'search') search.value = '客户访谈';
  if (scene === 'edit') editing = Math.min(2, current().rows.length - 1);
  if (scene === 'library' && !multi) selected.pos = 760;
  if (['play','listen','edit','export','saved','finder'].includes(scene)) selected.pos = 40;
  const wantedId = selected?.id;
  if (carried?.recordings) {
    recordings = carried.recordings.concat(recordings.filter(r => !carried.recordings.some(c => c.id === r.id) && (record === 'all' || r.id === record)));
    selected = recordings.find(r => r.id === wantedId) || recordings[0];
  }
  window.koeSnapshot = () => ({recordings, daily: !showCardOnly});
  if (scene === 'cloud-progress' || (scene === 'transcribing' && carried)) {
    selected.prevState = params.get('initial') === '1' && !carried ? 'none' : selected.state;
    if (scene === 'cloud-progress' && params.get('initial') !== '1' && canRead(selected)) selected.redo = engine;
    else selected.jobEngine = engine;
    selected.state = engine === 'apple' && recordings.some(r => r !== selected && r.state === 'run') ? 'queued' : 'run';
  }
  if (scene === 'versions') { selected.state = 'ok'; addVersion(selected, engine); }

  function addVersion(r, provider) {
    const rows = r.drafts[0].rows.map(({at, text}, i) => ({
      at, text: r.id === 'client' && i === 1 ? '基本靠手记，会后再补，经常漏掉关键的数字和结论。' : text,
      speaker: provider === 'gemini' && i < 4 ? '说话人 ' + (1 + i % 2) : ''
    }));
    r.active = r.drafts.push({engine: provider, rows}) - 1;
  }

  function matches(r, kind) {
    return kind === 'all' || r.state === kind || kind === 'none' && r.state === 'queued';
  }

  function renderList() {
    const local = group.filter(r => recordings.some(c => c.id === r.id));
    const pending = group.length - local.length;
    $('.side-item[href] .n').textContent = pending;
    if (!multi) $('.device-sub .tnum:last-child').textContent = pending;
    $('.device-card').removeAttribute('aria-label');
    const target = 'card.html?scene=list&done=' + local.map(r => r.id).join(',') + (showCardOnly ? '' : '&daily=1');
    $$('.device-card, a.side-item, .col-list .col-bar a').forEach(a => a.setAttribute('href', target));
    if (multi) $$('.device-card, a.side-item, .col-list .col-bar a').forEach(a => a.setAttribute('href', 'card.html?scene=download&daily=1&record=review'));
    sidebar.forEach((btn, i) => {
      btn.querySelector('.n').textContent = recordings.filter(r => matches(r, filters[i])).length;
      btn.classList.toggle('on', filter === filters[i]);
      btn.setAttribute('aria-current', filter === filters[i] ? 'page' : 'false');
    });
    const query = search.value.trim().toLowerCase();
    const visible = recordings.filter(r => matches(r, filter) &&
      (r.title + (canRead(r) ? ' ' + bodyOf(r) : '')).toLowerCase().includes(query));
    if (!visible.includes(selected)) {
      selected = visible[0];
      editing = -1;
    }
    let lastGroup = '';
    list.replaceChildren();
    if (multi && filter === 'all' && !query) {
      list.innerHTML = `<div class="group-head">正在下载 · 尚未入库</div>
        <a class="row" href="card.html?scene=download&daily=1&record=review">
          ${badge.outerHTML}<span class="row-body"><span class="row-title">需求评审（重录）</span>
          <span class="row-meta is-run">下载中 · 62% · 约剩 14 分钟</span>
          <progress class="row-prog prog" value="62" max="100" aria-label="下载进度 62%"></progress></span>
          ${statusIcons.run}</a>`;
    }
    visible.forEach(r => {
      if (lastGroup !== r.group) {
        lastGroup = r.group;
        const header = document.createElement('div');
        header.className = 'group-head';
        header.textContent = r.group;
        list.append(header);
      }
      const row = document.createElement('button');
      row.className = 'row' + (r === selected ? ' on' : '');
      row.setAttribute('role', 'option');
      row.setAttribute('aria-selected', r === selected);
      row.setAttribute('aria-label', [r.title,r.date,clock(r.duration),labels[r.state]].join('，'));
      const meta = ['run','queued'].includes(r.state) ? labels[r.state] :
        r.date.slice(-5) + ' · ' + clock(r.duration) + (r.state === 'err' ? ' · ' + (r.partial ? '部分失败' : labels.err) : '');
      row.innerHTML = badge.outerHTML + `<span class="row-body"><span class="row-title">${esc(r.title)}</span>
        <span class="row-meta tnum is-${r.partial ? 'warn' : r.state}">${meta}</span></span>${r.partial ? statusIcons.err.replaceAll('err', 'warn').replace('转录失败','部分失败') : statusIcons[r.state] || statusIcons.none}`;
      row.onclick = () => {
        if (selected === r) return;
        selected = r;
        editing = -1;
        render();
        list.querySelector('.on')?.focus({preventScroll:true});
      };
      row.oncontextmenu = e => {
        e.preventDefault();
        row.click();
        $('[data-menu-toggle]').click();
      };
      list.append(row);
    });
    if (!visible.length) list.innerHTML = '<p class="lib-empty">没有符合条件的录音</p>';
  }


  function seek(time, playing) {
    if (!selected) return;
    window.koeSeek(time, playing);
    selected.pos = +range.value;
    const parts = $$('.seg');
    const active = parts.filter(el => +el.dataset.at <= selected.pos).pop();
    parts.forEach(el => el.classList.toggle('playing', el === active));
  }

  function showTranscript() {
    const r = selected;
    let progress = '';
    if (r.state === 'run') {
      progress = `<div class="lib-state">
        <span class="ring"></span><h3>正在${r.redo ? '重新转录' : '转录'} · 45%</h3>
        <p>${sources[r.redo || r.jobEngine || 'apple']} · 已处理 ${clock(Math.round(r.duration * .45))} / ${clock(r.duration)}</p>
        <progress class="prog" max="100" value="45"></progress>
        <p>${r.redo ? '原有版本和编辑内容已保留。' : (r.redo || r.jobEngine || 'apple') === 'apple' ? '录音留在这台 Mac 上。' : '录音已发送到所选云端服务进行转录。'}</p>
        <div><button class="btn" data-cancel-job>取消转录</button>
        <button class="btn" data-complete>演示转录完成</button></div></div>`;
      if (!r.redo) { transcript.innerHTML = progress; return; }
    }
    if (r.state === 'queued') {
      transcript.innerHTML = '<div class="lib-state"><h3>排队中</h3><p>本机一次处理一条录音，上一条完成后自动开始。</p><button class="btn" data-cancel-job>取消转录</button></div>';
      return;
    }
    if (!canRead(r)) {
      const [head, note, action] = r.modelMissing ? ['需要中文转写模型','约 600 MB，安装后即可在本机转录。','下载模型']
        : r.state === 'err' ? ['本机转录中断','已保留完整录音，可以直接播放或重新转录。','重试转录']
        : ['可以播放了','选择本机转录后，录音不会离开这台 Mac。','本机转录'];
      transcript.innerHTML = `<div class="lib-state"><h3>${head}</h3><p>${note}</p>
        <div><button class="btn" data-listen>先听录音</button> <button class="btn pri" data-start>${action}</button></div></div>`;
      return;
    }
    transcript.innerHTML = progress + current().rows.map((s, i) => {
      const approx = s.at === 1080;
      const stamp = (approx ? '~' : '') + clock(s.at);
      const edit = editing === i;
      return `${approx ? '<div class="chunk-divider">以下切片无逐句时间，仅显示粗略时间</div>' : ''}
        <div class="seg" data-at="${s.at}" data-index="${i}">
          <button class="seg-ts ${approx ? 'approx' : ''}" data-sec="${s.at}" title="跳播">${stamp}</button>
          <div class="seg-body">
          ${s.speaker ? `<div class="seg-speaker">${esc(s.speaker)}</div>` : ''}
          ${s.missing ? '<div class="banner warn">这段转录失败，其他段落已保存。<button class="btn btn-sm" data-retry>重试这一段</button></div>'
          : edit ? `<textarea aria-label="编辑本段" maxlength="500">${esc(s.edit || s.text)}</textarea>
            <div class="dialog-acts"><button class="btn btn-sm" data-cancel-edit>取消</button><button class="btn btn-sm" data-save>保存修改</button></div>`
          : `<p class="seg-text">${esc(s.edit || s.text)}
            ${s.edit ? '<span class="seg-edited">已编辑 <button class="link-btn" data-restore>恢复原文</button></span>' : ''}</p>`}
          </div>${edit || s.missing ? '' : '<button class="link-btn edit-line" data-edit>编辑</button>'}
        </div>`;
    }).join('');
    if (r.partial) {
      transcript.insertAdjacentHTML('afterbegin','<div class="banner warn">09:20 这一段未能转录，其余内容可正常阅读。<button class="btn btn-sm" data-retry>重试这一段</button></div>');
    }
  }

  function render(playing = false) {
    renderList();
    const r = selected;
    $$('.col-detail > *').forEach(el => el.hidden = !r);
    $('.col-detail').classList.toggle('blank', !r);
    if (!r) return;
    $('.tb-title').textContent = $('.detail-id-text h2').textContent = r.title;
    $('.detail-sub').textContent = r.date + ' · ' + clock(r.duration) + ' · ' + r.size.toFixed(1) + ' MB';
    const source = $('.source-tag:last-child');
    source.hidden = r.state === 'none';
    const provider = r.redo || r.jobEngine || current().engine;
    source.className = 'source-tag is-' + (r.partial ? 'warn' : r.state);
    source.dataset.provider = provider;
    source.querySelector('svg').innerHTML = provider === 'apple'
      ? '<path d="M8 1.5 3 3.5v4c0 3 5 6 5 6s5-3 5-6v-4L8 1.5Z"/><rect x="6.2" y="7.5" width="3.6" height="2.8" rx=".6"/><path d="M7 7.5V6.6a1 1 0 0 1 2 0v.9"/>'
      : '<path d="M4 12h8a3 3 0 0 0 .5-6A4.5 4.5 0 0 0 4 5a3.5 3.5 0 0 0 0 7Z"/>';
    source.querySelector('span').textContent = sources[provider] + (r.state === 'ok' ? '' : ' · ' + (r.partial ? '部分失败' : labels[r.state]));
    versions.hidden = r.drafts.length < 2;
    versions.replaceChildren(...r.drafts.map((v,i) => new Option(
      sources[v.engine] + (i === 0 ? ' · 原稿' : ' · 版本 ' + (i + 1)) + (v.rows.some(s=>s.edit) ? '（已编辑）' : ''),i)));
    versions.value = r.active;
    $('.time-readout span:last-child').textContent = clock(r.duration);
    range.max = r.duration;
    $('#notice').replaceChildren();
    const available = canRead(r);
    $$('[data-export],[data-copy]').forEach(btn => btn.disabled = !available || editing >= 0);
    $('[data-redo]').disabled = ['run','queued'].includes(r.state) || editing >= 0;
    $('.seg-ctl').hidden = !available;
    $('.col-list .btn').classList.toggle('pri', available || r.state === 'run');
    showTranscript();
    scroll.scrollTop = 0;
    seek(r.pos, playing);
  }

  function clearFilter() {
    filter = 'all';
    search.value = '';
    editing = -1;
  }

  transcript.onclick = event => {
    const btn = event.target.closest('button');
    if (!btn) return;
    const r = selected;
    if (btn.hasAttribute('data-sec')) {
      seek(+btn.dataset.sec, true);
      btn.blur();
      return;
    }
    if (btn.hasAttribute('data-listen')) return seek(r.pos, true);
    const seg = btn.closest('.seg');
    if (btn.hasAttribute('data-retry')) {
      r.partial = false;
      current().rows.forEach(s => s.missing = false);
      r.state = 'ok';
      r.pos = 560;
      window.koeToast('09:20 的转录已补全');
    } else if (btn.hasAttribute('data-start')) {
      r.modelMissing = false;
      r.prevState = r.state;
      r.state = recordings.some(item => item !== r && item.state === 'run') ? 'queued' : 'run';
    } else if (btn.hasAttribute('data-cancel-job')) {
      r.state = r.prevState || (r.redo ? 'ok' : 'none');
      r.redo = null;
      r.jobEngine = null;
      if (!recordings.some(item => item.state === 'run')) {
        const next = recordings.find(item => item.state === 'queued');
        if (next) { next.prevState ??= 'none'; next.state = 'run'; }
      }
      window.koeToast('已取消转录');
    } else if (btn.hasAttribute('data-complete')) {
      if (r.redo) addVersion(r, r.redo);
      else current().engine = r.jobEngine || 'apple';
      r.redo = null;
      r.jobEngine = null;
      r.partial = false;
      r.state = 'ok';
      const next = recordings.find(item => item.state === 'queued');
      if (next) { next.prevState ??= 'none'; next.state = 'run'; }
      window.koeToast('转录完成');
    } else if (seg) {
      const index = +seg.dataset.index;
      const row = current().rows[index];
      if (btn.hasAttribute('data-save')) {
        const value = seg.querySelector('textarea').value.trim();
        if (!value) return window.koeToast('本段不能为空');
        row.edit = value === row.text ? null : value;
      }
      if (btn.hasAttribute('data-restore')) row.edit = null;
      editing = btn.hasAttribute('data-edit') ? index : -1;
      const position = scroll.scrollTop;
      const playing = $('[data-act="toggle-play"]').ariaPressed === 'true';
      if ((btn.hasAttribute('data-save') || btn.hasAttribute('data-restore')) && search.value && !(r.title + ' ' + bodyOf(r)).toLowerCase().includes(search.value.trim().toLowerCase())) search.value = '';
      render(playing && editing < 0);
      scroll.scrollTop = position;
      transcript.querySelector('textarea')?.focus();
      return;
    }
    clearFilter();
    render();
    if (r.pos === 560) $('.seg.playing')?.scrollIntoView({block:'nearest'});
  };


  const scrim = $('.scrim');
  const form = $('.dialog');
  let prevFocus;
  function close() {
    scrim.hidden = true;
    $('.split').inert = false;
    prevFocus?.focus({preventScroll:true});
  }
  function dialog(title, content, label, onSubmit, danger = false) {
    prevFocus = document.activeElement;
    $('.split').inert = true;
    scrim.hidden = false;
    form.innerHTML = `<h3 id="dialog-title">${esc(title)}</h3>${content}
      <div class="dialog-acts"><button type="button" class="btn" data-cancel>取消</button>
      <button class="btn ${danger ? 'danger' : 'pri'}">${label}</button></div>`;
    $('[data-cancel]').onclick = close;
    form.onsubmit = event => {
      event.preventDefault();
      close();
      onSubmit(new FormData(form));
    };
    if (!params.has('embed')) form.querySelector('input,select,button').focus({preventScroll:true});
  }
  function reveal(name, folder, preview) {
    dialog('访达预览 · ' + folder, `<p>${esc(name)}</p><pre>${esc(preview)}</pre>`, '完成', () => {});
    $('[data-cancel]').hidden = true;
  }
  function saved(format, folder) {
    const name = selected.title + (format === 'TXT' ? '.txt' : '.md');
    const preview = (format === 'TXT' ? '' : '# ' + selected.title + '\n\n') + bodyOf(selected);
    $('#notice').innerHTML = `<div class="banner info"><span class="banner-text">已导出到${esc(folder)} · ${esc(name)}</span>
      <button class="btn btn-sm">在访达中查看</button></div>`;
    $('#notice button').onclick = () => reveal(name,folder,preview);
    scroll.scrollTop = 0;
  }
  function exportText() {
    dialog('导出转录', `<p>${esc(selected.title)} · ${sources[current().engine]}<br>
      ${selected.partial ? '未转录段落将标记为缺失。' : '将导出当前版本，包含已保存的编辑。'}</p>
      <label>格式<select class="input" name="format"><option>TXT</option><option>Markdown</option></select></label>
      <label>位置<select class="input" name="folder"><option>文稿</option><option>桌面</option><option>下载</option></select></label>`,
      '保存', data => saved(data.get('format'), data.get('folder')));
  }
  function remove() {
    dialog('删除「' + selected.title + '」？',
      '<p>只删除本机副本，卡上的录音不受影响。所有转录版本也会一并删除，此操作不可恢复。</p>',
      '删除本机副本', () => {
        recordings = recordings.filter(r => r !== selected);
        clearFilter();
        if (!recordings.length) { location.href = window.koeLink('card.html?scene=list'); return; }
        render();
        if (scene === 'manage' && !recordings.some(r => r.id === 'quarter')) {
          $('#storage').innerHTML = '<div class="banner info">空间已释放<a class="btn btn-sm" href="card.html?scene=download&daily=1&record=review">重新下载</a></div>';
        }
        window.koeToast('已删除本机副本');
      }, true);
  }

  function init() {
    sidebar.forEach((btn,i) => btn.onclick = () => {
      clearFilter();
      filter = filters[i];
      render();
    });
    search.oninput = () => { editing = -1; render(); };
    versions.onchange = () => {
      selected.active = +versions.value;
      clearFilter();
      render();
    };
    range.addEventListener('input', () => seek(+range.value));
    $$('[data-jump-sec]').forEach(btn => btn.addEventListener('click', () => seek(+range.value)));
    $('[data-export]').onclick = exportText;
    $('[data-copy]').onclick = async () => {
      try {
        await navigator.clipboard.writeText(bodyOf(selected));
        window.koeToast('已复制');
      } catch {
        reveal(selected.title, '选择正文手动复制', bodyOf(selected));
      }
    };
    $('[data-rename]').onclick = () => {
      dialog('修改录音标题', `<label>标题<input name="title" class="input" required maxlength="48" pattern=".*\\S.*" value="${esc(selected.title)}"></label>`, '保存', data => {
        selected.title = data.get('title').trim();
        clearFilter();
        render();
      });
    };
    $('[data-reveal]').onclick = () => reveal(selected.title + '.ogg', '本机录音', $('.detail-sub').textContent);
    $('[data-delete]').onclick = remove;
    $('[data-redo]').onclick = () => {
      location.href = window.koeLink('settings.html?scene=engine&record=' + selected.id +
        (showCardOnly ? '&single=1' : '') + (!canRead(selected) ? '&initial=1' : ''));
    };
    document.addEventListener('keydown', event => {
      if (event.key === 'Escape') {
        if (editing >= 0) { editing = -1; render(); }
        if (!scrim.hidden) close();
        if ($('#more-menu').classList.contains('open')) $('[data-menu-toggle]').click();
        return;
      }
      if (!scrim.hidden || !selected || !(event.metaKey || event.ctrlKey)) return;
      if (event.key.toLowerCase() === 'e') {
        event.preventDefault();
        $('[data-export]').click();
      } else if (event.key === 'Backspace' && !event.target.matches('input,textarea,select')) {
        event.preventDefault();
        remove();
      }
    });
    if (scene === 'manage') {
      $('#storage').innerHTML = '<div class="banner warn">还需 8 MB。可移除已备份的「季度复盘」副本。<button class="btn btn-sm">管理</button></div>';
      $('#storage button').onclick = () => { clearFilter(); selected = recordings.find(r => r.id === 'quarter'); render(); remove(); };
    }
    render(!multi && ['play','listen','library'].includes(scene));
    if (scene === 'retry') {
      $('.seg.playing')?.scrollIntoView({block:'nearest'});
      window.koeToast('09:20 的转录已补全');
    }
    if (scene === 'delete' && selected) remove();
    if (scene === 'export' && selected) exportText();
    if (selected && (scene === 'saved' || scene === 'finder')) saved('Markdown', '文稿');
    if (scene === 'finder') $('#notice button')?.click();
  }
  document.addEventListener('DOMContentLoaded', init);
})();

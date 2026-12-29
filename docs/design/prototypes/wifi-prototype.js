/* THROWAWAY / SIMULATED / UNDECIDED. Three Wi-Fi-primary variants on the existing
   Card route (UI sub-shape A). No device, network API, storage or real transfer.
   Question: how can Wi-Fi lead while Bluetooth remains a clear, explicit exit? */
(() => {
  const query = new URLSearchParams(location.search);
  if (query.get('prototype') !== 'wifi') return;
  const root = document.documentElement;
  const journey = location.pathname.endsWith('user-journey.html');
  const embedded = window.top !== window || ['1', 'true'].includes(query.get('embed'));
  const variants = ['A', 'B', 'C'];
  const names = { A: '一键快传', B: '连接向导', C: '队列中心' };
  let variant = variants.includes(query.get('variant')) ? query.get('variant') : 'A';
  const recordings = [
    { id: 'leaf', title: '林间随记（示例）', subtitle: '新的录音 · 等待取回' },
    { id: 'idea', title: '灵感片段（示例）', subtitle: '新的录音 · 等待取回' },
    { id: 'draft', title: '草稿回顾（示例）', subtitle: '新的录音 · 等待取回' }
  ];
  const stages = {
    select: '选择录音', controlWait: '等待蓝牙控制', confirm: '确认切换网络', joining: '正在加入卡热点',
    transferring: '正在传输', verifying: '正在校验', saved: '已校验入库', restoring: '正在恢复网络',
    done: '本批次已完成', joinFailed: '未能加入卡热点', refused: '已取消切网',
    interrupted: '本条传输中断', restoreFailed: '原网络恢复未完成', fallbackConfirm: '确认蓝牙备用'
  };
  const networkNames = { original: '原网络（示例）', card: '录音卡网络（示例）', switching: '正在切换（模拟）', restoring: '正在尝试恢复（模拟）', unknown: '原网络尚未恢复（示例）' };
  const hotspotNames = { closed: '已关闭', opening: '正在开启', on: '已开启', unavailable: '不可用', closing: '正在关闭' };
  const restoreNames = { notNeeded: '尚无需恢复', pending: '传输后需尝试恢复', attempting: '正在尝试恢复', restored: '已恢复（模拟）', failed: '未恢复；已保存项不受影响' };
  const scenarioNames = { normal: '正常快传', joinFailed: '热点不可用 / 加入失败', refused: '用户拒绝切网', interrupted: '传输中断（保留已完成项）', restoreFailed: '恢复原网络失败（已入库）', controlWait: '蓝牙控制未就绪' };
  let state;
  let lastAction = '打开模拟入口';
  let workspace;
  root.dataset.wifiPrototype = journey ? 'journey' : 'card';
  root.dataset.mode = query.get('mode') === 'dark' ? 'dark' : 'light';
  if (embedded) document.body.classList.add('embed');

  const titleFor = id => recordings.find(r => r.id === id)?.title || '未选择';
  const remaining = () => recordings.filter(r => state.selected.has(r.id) && !state.completed.has(r.id));
  const canSelect = () => ['select', 'refused', 'joinFailed', 'done'].includes(state.phase) && state.network === 'original';
  const button = (action, title, primary = false, disabled = false) => `<button id="wifi-action-${action}" type="button" class="btn${primary ? ' pri' : ''}" data-wifi-action="${action}"${disabled ? ' disabled' : ''}>${title}</button>`;
  const link = (scene = 'normal') => `card.html?prototype=wifi&variant=${variant}&demo=${scene}`;
  function applyScenario(scene) {
    state = { phase: 'select', scenario: scene, control: true, channel: 'none', network: 'original', hotspot: 'closed',
      restore: 'notNeeded', selected: new Set(['leaf', 'idea']), completed: new Set(), current: null,
      fallbackConfirmed: false, fallbackFrom: null, nextTransport: null, queueFilter: 'all', completedVia: {} };
    if (scene === 'controlWait') { state.control = false; state.phase = 'controlWait'; }
    if (scene === 'joinFailed') { state.phase = 'joinFailed'; state.hotspot = 'unavailable'; }
    if (scene === 'refused') state.phase = 'refused';
    if (scene === 'interrupted') {
      state.phase = 'interrupted'; state.completed.add('leaf'); state.completedVia.leaf = 'wifi'; state.current = 'idea'; state.channel = 'wifi';
      state.network = 'card'; state.hotspot = 'on'; state.restore = 'pending';
    }
    if (scene === 'restoreFailed') {
      state.phase = 'restoreFailed'; state.completed = new Set(['leaf', 'idea']); state.completedVia = { leaf: 'wifi', idea: 'wifi' }; state.channel = 'wifi';
      state.network = 'unknown'; state.restore = 'failed';
    }
  }
  applyScenario(Object.hasOwn(scenarioNames, query.get('demo')) ? query.get('demo') : 'normal');

  function updateURL() {
    const url = new URL(location.href);
    url.searchParams.set('prototype', 'wifi'); url.searchParams.set('variant', variant);
    history.replaceState(null, '', url);
  }
  function channelLabel() {
    if (['saved','done','restoring','restoreFailed'].includes(state.phase) && !remaining().length && state.channel !== 'none') return `${state.channel === 'wifi' ? 'Wi-Fi' : '蓝牙备用'} · 本批次传输已完成`;
    if (state.channel === 'bluetooth') return state.control ? '蓝牙备用 · 已明确确认' : '蓝牙备用 · 控制断开，已暂停';
    if (state.channel === 'wifi') return !state.control ? 'Wi-Fi · 控制断开，已暂停' : state.phase === 'interrupted' ? 'Wi-Fi · 已中断' : 'Wi-Fi · 主传输';
    return '尚未开始 · 优先 Wi-Fi';
  }
  function statusMessage() {
    switch (state.phase) {
      case 'controlWait': return ['蓝牙控制尚未就绪', '发现、认证和开关卡热点仍需蓝牙。先连接控制面，再使用 Wi-Fi 快传。'];
      case 'confirm': return ['确认使用录音卡网络？', state.network === 'original' ? 'Mac 将离开原网络（示例），加入录音卡网络（示例），期间可能暂时无法上网。传输后会关闭卡热点并尝试恢复原网络。' : '原网络（示例）尚未恢复。将重新加入录音卡网络（示例）并从零重试未完成项；之后关闭热点并尝试恢复原网络。'];
      case 'joining': return ['正在加入录音卡网络（示例）', '蓝牙负责开启热点；录音正文将通过 Wi-Fi 取回。这里不会更改本机网络。'];
      case 'transferring': return [`正在取回「${titleFor(state.current)}」`, '这是模拟进度，不代表实测速率。校验完成前，本条不算已入库。'];
      case 'verifying': return [`正在校验「${titleFor(state.current)}」`, '完整性校验通过后才计入已完成；卡上原件保留，不上传。'];
      case 'saved': return ['所选录音已校验并入库', '录音已保存在本机（模拟）。网络恢复是下一步，恢复失败不会改写这些已保存结果。'];
      case 'restoring': return ['关闭卡热点，尝试恢复原网络', '正在尝试回到原网络（示例），不保证自动恢复成功。已入库录音保持不变。'];
      case 'done': return ['本批次已完成', '已校验的录音保留在本机（模拟），卡上原件不删除。可以继续选择新的录音。'];
      case 'joinFailed': return ['未能加入卡热点', '本次未完成项没有继续传输。可以重新尝试 Wi-Fi，或明确选择蓝牙备用；不会自动切换。'];
      case 'refused': return ['已取消切换网络', 'Mac 仍在原网络（示例），没有开始新的传输。可以再次选择 Wi-Fi 或确认蓝牙备用。'];
      case 'interrupted': return ['本条尚未完成，已完成项仍保留', `${state.channel === 'bluetooth' ? '蓝牙备用已中断。' : 'Wi-Fi 不会静默转成蓝牙。'}重试未完成项会从零开始，不是断点续传。`];
      case 'restoreFailed': return ['未能恢复原网络（示例）', state.completed.size ? `已有 ${state.completed.size} 条校验入库，仍然可用。这是网络恢复问题，不是下载失败；可再次尝试恢复。` : '网络尚未恢复，可再次尝试。不会因此自动开始其他传输。'];
      case 'fallbackConfirm': return ['改用蓝牙备用？', '只重试所选的未完成项，从零开始；已校验入库项保留。若仍在卡网络，先关闭热点并尝试恢复原网络。'];
      default: return ['优先使用 Wi-Fi 快传', '选择要取回的录音。蓝牙保持控制连接，录音正文优先走 Wi-Fi；蓝牙文件传输只作备用。'];
    }
  }
  function actionMarkup() {
    const unavailable = !state.control || remaining().length === 0;
    switch (state.phase) {
      case 'controlWait': return button('controlOn', '连接蓝牙控制（模拟）', true);
      case 'confirm': return button('join', '同意切网，加入卡热点（模拟）', true) + button('refuse', '不切换，留在原网络');
      case 'joining': return button('joined', '模拟已加入，开始传输', true) + button('joinFailed', '模拟加入失败');
      case 'transferring': return button('transferDone', '模拟本条传输完成', true) + button('interrupt', '模拟传输中断');
      case 'verifying': return button('verified', '模拟校验通过并入库', true);
      case 'saved': if (!state.control && state.hotspot !== 'closed') return button('controlOn', '连接蓝牙控制，再关闭卡热点（模拟）', true); return state.network === 'original' ? button('finish', '完成此批次', true) : button('restore', '关闭热点并恢复网络', true);
      case 'restoring': return button('restored', state.nextTransport === 'bluetooth' ? '模拟恢复成功，开始蓝牙备用' : '模拟恢复原网络成功', true) + button('restoreFailed', '模拟恢复失败');
      case 'restoreFailed': return button('restore', '再次尝试恢复原网络', true) + (state.nextTransport === 'bluetooth' && remaining().length ? button('bluetoothAnyway', '网络未恢复，仍用蓝牙备用', false, !state.control) : '');
      case 'fallbackConfirm': return button('confirmBluetooth', '确认：蓝牙从零重试未完成项', false, !state.control) + button('cancelFallback', '保留当前状态');
      case 'done': return button('wifi', 'Wi-Fi 快传', true, unavailable);
      default: return button('wifi', state.phase === 'select' ? 'Wi-Fi 快传' : '重新尝试 Wi-Fi', true, unavailable) + button('fallback', '改用蓝牙备用…', false, unavailable);
    }
  }
  function recoveryNote() {
    return state.restore === 'failed' && state.phase !== 'restoreFailed'
      ? '<p class="wifi-warning">原网络仍未恢复；已入库录音不受影响。</p>' : '';
  }
  function connectionStrip() {
    return `<div class="wifi-connection"><span><i class="dot ${state.control ? 'run' : ''}"></i>蓝牙控制：${state.control ? '已连接' : '未就绪'}</span><span>正文：${channelLabel()}</span></div>`;
  }
  function progressMarkup() {
    if (!['transferring', 'verifying'].includes(state.phase)) return '';
    const value = state.phase === 'verifying' ? 100 : 46;
    return `<div class="wifi-progress"><label for="wifi-progress">${state.phase === 'verifying' ? '接收已完成，正在校验' : '本条模拟传输进度'}</label><progress id="wifi-progress" max="100" value="${value}">${value}%</progress><span>${state.phase === 'verifying' ? '尚未计入已入库' : '46% · 模拟，不显示实测速率'}</span></div>`;
  }
  function itemStatus(r) {
    if (state.completed.has(r.id)) return '已校验入库';
    if (r.id === state.current && state.phase === 'interrupted') return '中断 · 下次从零重试';
    if (r.id === state.current && state.phase === 'verifying') return '校验中 · 尚未入库';
    if (r.id === state.current && state.phase === 'transferring') return '传输中 · 尚未完成';
    return '等待取回';
  }
  function selectionList(prefix) {
    return `<fieldset class="wifi-selection"><legend>卡上录音 · 全部为新造示例</legend>${recordings.map(r => `<label class="wifi-record" for="${prefix}-${r.id}"><input id="${prefix}-${r.id}" type="checkbox" data-record="${r.id}" ${state.selected.has(r.id) ? 'checked' : ''} ${!canSelect() || state.completed.has(r.id) ? 'disabled' : ''}><span><strong>${r.title}</strong><small>${itemStatus(r)}</small></span>${state.completed.has(r.id) ? '<span class="wifi-ok">已入库</span>' : ''}</label>`).join('')}</fieldset>`;
  }
  function summaryMarkup() {
    return `<div class="wifi-summary"><span>本次选择 <b>${state.selected.size}</b> 条</span><span>尚未完成 <b>${remaining().length}</b> 条</span><span class="wifi-ok">已校验入库 <b>${state.completed.size}</b> 条</span></div>`;
  }

  // Variant A: preserve the familiar list/detail hierarchy; connection lives inline.
  function renderVariantA() {
    const [heading, note] = statusMessage();
    return `<div class="wifi-layout-a"><section class="wifi-a-list" aria-label="选择卡上录音"><div class="wifi-section-label">卡上录音</div>${selectionList('a')}<p class="wifi-muted">已完成项保留，不重复传输。</p></section><section class="wifi-a-detail"><div class="wifi-eyebrow">Wi-Fi 为主 · 蓝牙控制保持连接</div><h2>选好录音，一键快传</h2><p class="wifi-intro">仍在熟悉的录音卡页面完成选择与连接。</p>${connectionStrip()}<div class="wifi-inline-status ${['joinFailed','refused','interrupted','restoreFailed'].includes(state.phase) ? 'is-warning' : ''}"><h3>${heading}</h3><p>${note}</p>${progressMarkup()}${recoveryNote()}<div class="wifi-actions">${actionMarkup()}</div></div>${summaryMarkup()}<dl class="wifi-network-detail"><div><dt>当前网络</dt><dd>${networkNames[state.network]}</dd></div><div><dt>卡热点</dt><dd>${hotspotNames[state.hotspot]}（模拟）</dd></div><div><dt>网络恢复</dt><dd>${restoreNames[state.restore]}</dd></div></dl><p class="wifi-muted">不会自动改用蓝牙。未完成项重试从零；不删卡上原件、不上传。</p></section></div>`;
  }
  // Variant B: a guided sheet with one decision at a time, not A's card grid.
  function renderVariantB() {
    const [heading, note] = statusMessage();
    const phaseIndex = { select:0, controlWait:0, confirm:1, refused:1, joining:2, joinFailed:2, transferring:3, interrupted:3, fallbackConfirm:3, verifying:4, saved:5, restoring:5, restoreFailed:5, done:5 }[state.phase];
    const steps = ['选择', '切网确认', '加入卡热点', '传输', '校验入库', '恢复网络'];
    return `<div class="wifi-layout-b"><ol class="wifi-stepper" aria-label="快传连接向导">${steps.map((text, i) => `<li ${i === phaseIndex ? 'aria-current="step"' : ''} class="${i < phaseIndex ? 'past' : ''}"><span>${i+1}</span>${text}</li>`).join('')}</ol><section class="wifi-guide-sheet"><div class="wifi-guide-title"><span class="wifi-eyebrow">连接向导 · ${phaseIndex+1} / 6</span><span class="wifi-muted">Wi-Fi 优先</span></div><h2>${heading}</h2><p class="wifi-guide-copy">${note}</p>${state.phase === 'select' || state.phase === 'controlWait' ? selectionList('b') : `<div class="wifi-guide-selection"><strong>本批次录音</strong>${recordings.filter(r => state.selected.has(r.id)).map(r => `<p>${r.title}<span class="${state.completed.has(r.id) ? 'wifi-ok' : 'wifi-muted'}">${itemStatus(r)}</span></p>`).join('')}</div>`}${progressMarkup()}${recoveryNote()}${state.phase === 'confirm' ? '<div class="wifi-network-change"><span>原网络（示例）</span><b aria-hidden="true">→</b><span>录音卡网络（示例）</span></div><p class="wifi-warning">切网期间可能暂时无法上网。不同意可以取消，不会自动转用蓝牙。</p>' : ''}<footer class="wifi-guide-footer"><div class="wifi-actions">${actionMarkup()}</div><small>蓝牙控制：${state.control ? '已连接' : '未就绪'} · ${channelLabel()}</small></footer></section><div class="wifi-guide-context">${summaryMarkup()}<p>当前网络：${networkNames[state.network]} · 恢复：${restoreNames[state.restore]}</p></div></div>`;
  }
  // Variant C: queue/table first, with a docked task-level connection control.
  function renderVariantC() {
    const [heading, note] = statusMessage();
    const visible = recordings.filter(r => state.queueFilter === 'all' || (state.queueFilter === 'completed' ? state.completed.has(r.id) : !state.completed.has(r.id)));
    return `<div class="wifi-layout-c"><section class="wifi-queue"><header class="wifi-queue-head"><div><h2>录音取回队列</h2><p class="wifi-muted">完成项留在队列，只重试未完成项。</p></div><div class="wifi-tabs" role="group" aria-label="查看队列">${[['all','全部'],['waiting','未完成'],['completed','已完成']].map(([id,text]) => `<button id="wifi-filter-${id}" type="button" data-queue-filter="${id}" aria-pressed="${state.queueFilter === id}">${text}</button>`).join('')}</div></header><table class="wifi-queue-table"><caption class="wifi-muted">选择录音加入当前 Wi-Fi 批次；蓝牙只作确认后的备用。</caption><thead><tr><th scope="col">选择</th><th scope="col">录音</th><th scope="col">任务状态</th><th scope="col">本次通道</th></tr></thead><tbody>${visible.length ? visible.map(r => `<tr class="${r.id === state.current ? 'current' : ''}"><td><input id="c-${r.id}" aria-label="选择${r.title}" type="checkbox" data-record="${r.id}" ${state.selected.has(r.id) ? 'checked' : ''} ${!canSelect() || state.completed.has(r.id) ? 'disabled' : ''}></td><th scope="row"><label for="c-${r.id}">${r.title}</label></th><td class="${state.completed.has(r.id) ? 'wifi-ok' : ''}">${itemStatus(r)}</td><td>${state.completed.has(r.id) ? (state.completedVia[r.id] === 'wifi' ? 'Wi-Fi' : '蓝牙备用') : state.selected.has(r.id) && state.channel !== 'none' ? (state.channel === 'wifi' ? 'Wi-Fi' : '蓝牙备用') : '—'}</td></tr>`).join('') : '<tr><td colspan="4" class="wifi-empty">这里还没有记录，切换「全部」查看待取回项。</td></tr>'}</tbody></table>${summaryMarkup()}<p class="wifi-muted">录音完成状态与网络恢复分别记录；恢复网络失败不会将完成项移回失败队列。</p></section><aside class="wifi-task-dock" aria-label="本批次的连接与传输"><div><span class="wifi-eyebrow">本批次连接</span><h3>${heading}</h3><p>${note}</p>${progressMarkup()}${recoveryNote()}</div><div class="wifi-dock-controls">${connectionStrip()}<p class="wifi-muted">${networkNames[state.network]} · 热点${hotspotNames[state.hotspot]}</p><div class="wifi-actions">${actionMarkup()}</div></div></aside></div>`;
  }

  function renderJourney() {
    const main = document.querySelector('#journeys');
    const step = (title, note, demo) => `<li><a href="${link(demo)}"><strong>${title}<span aria-hidden="true"> ↗</span></strong><p>${note}</p></a></li>`;
    main.innerHTML = `<div class="wifi-journey-notice"><strong>Wi-Fi 优先旅程 · 方案 ${variant}「${names[variant]}」 · 未定案</strong><p>这是一份可点击的增量预览，不覆盖原旅程；点击步骤进入同一 Card 路由。刷新重置模拟状态，不继承实际录音或凭据。</p></div><section id="jA"><h2>A 首次使用：验证蓝牙控制后，插入快传连接</h2><p>插入点：原「验证录音卡 → 查看卡上清单」之后。蓝牙发现、认证与热点控制仍不可少。</p><ol class="wifi-journey-lane">${step('蓝牙控制未就绪', '先连接控制面，不直接跳过蓝牙开热点。', 'controlWait')}${step('选择录音，Wi-Fi 快传', '选择 → 明确同意切网 → 加入录音卡网络（示例）。', 'normal')}${step('传输、校验、入库、恢复网络', '校验通过才记完成，关闭热点并尝试恢复原网络。', 'normal')}</ol></section><section id="jB"><h2>B 日常使用：从卡页或队列继续取回</h2><p>插入点：原「浏览录音库」旁的录音卡入口。默认仍优先 Wi-Fi，不按猜测阈值改走蓝牙。</p><ol class="wifi-journey-lane">${step('选择本批次', '已入库项保留；新增录音进入等待队列。', 'normal')}${step('热点不可用', '留在当前任务，重新尝试 Wi-Fi，或确认蓝牙备用。', 'joinFailed')}${step('不想切网', '取消后不发起传输；蓝牙备用仍需明确确认。', 'refused')}</ol></section><section id="jC"><h2>C 异常恢复：分开文件结果和网络结果</h2><p>插入点：原「下载中断」分支，增加 Wi-Fi 中断和网络恢复两个不同出口。</p><ol class="wifi-journey-lane">${step('Wi-Fi 传输中断', '已完成项保留；未完成项选择 Wi-Fi 重试或蓝牙从零重试。', 'interrupted')}${step('原网络恢复失败', '已校验保存不改成下载失败，可单独重试网络恢复。', 'restoreFailed')}</ol></section>`;
    document.querySelector('.start').href = link();
    document.querySelector('.start').textContent = `体验方案 ${variant} ↗`;
  }
  function renderState() {
    const [heading] = statusMessage();
    const snapshot = { variant: `${variant} · ${names[variant]}`, view: journey ? '旅程预览' : '录音卡', scenario: scenarioNames[state.scenario],
      controlConnection: state.control ? '蓝牙控制已连接（模拟）' : '蓝牙控制未就绪', dataChannel: channelLabel(),
      currentNetwork: networkNames[state.network], joinStartedFrom: state.priorNetwork ? networkNames[state.priorNetwork] : null, cardHotspot: hotspotNames[state.hotspot], networkRestore: restoreNames[state.restore],
      phase: `${state.phase} / ${heading}`, selected: [...state.selected].map(titleFor), completed: [...state.completed].map(titleFor),
      completedVia: Object.fromEntries(Object.entries(state.completedVia).map(([id, channel]) => [titleFor(id), channel === 'wifi' ? 'Wi-Fi' : '蓝牙备用'])),
      unfinished: remaining().map(r => r.title), current: state.current ? titleFor(state.current) : null,
      explicitFallback: state.fallbackConfirmed, fallbackConfirmationFrom: state.fallbackFrom,
      nextTransport: state.nextTransport, queueFilter: state.queueFilter, lastAction,
      appearance: root.dataset.mode, window: root.dataset.win === 'min' ? '1020×560' : '1120×720',
      persistence: '无；刷新回到入口预设，仅方案保留在 URL', realRequests: '无', cardDeletion: '无', upload: '无' };
    document.querySelector('#wifi-state-summary').textContent = `${snapshot.variant} · ${snapshot.controlConnection} · ${snapshot.dataChannel} · ${heading}`;
    document.querySelector('#wifi-state-json').textContent = JSON.stringify(snapshot, null, 2);
    document.querySelector('#wifi-variant-label').textContent = `${variant} · ${names[variant]}`;
    document.querySelector('#wifi-control-toggle').checked = state.control;
    document.querySelector('#wifi-scenario').value = state.scenario;
  }
  function render() {
    const focused = document.activeElement?.id;
    if (journey) renderJourney();
    else {
      workspace.innerHTML = `<div class="col-bar"><span class="tb-title">示例录音卡</span><span class="wifi-bar-note">Wi-Fi 主传输 · 未定案</span><span class="tb-sp"></span><a class="btn btn-sm" href="user-journey.html?prototype=wifi&variant=${variant}">查看旅程</a></div><div class="wifi-view" data-variant="${variant}">${({ A:renderVariantA, B:renderVariantB, C:renderVariantC })[variant]()}</div><div class="wifi-live" role="status" aria-live="polite">${stages[state.phase]} · 已校验入库 ${state.completed.size} 条</div>`;
      document.querySelector('.device-status').textContent = state.control ? '蓝牙控制已连接' : '蓝牙控制未就绪';
      document.querySelector('.device-sub').textContent = '发现、认证、热点控制（模拟）';
      document.querySelector('.device-card .dot').className = `dot ${state.control ? 'run' : ''}`;
      document.querySelector('.cap a').href = `user-journey.html?prototype=wifi&variant=${variant}`;
      const counts = document.querySelectorAll('.col-side a.side-item .n');
      counts.forEach((el, i) => { el.textContent = i < 2 ? state.completed.size : '0'; });
    }
    renderState();
    if (focused) document.getElementById(focused)?.focus({ preventScroll: true });
    if (state.phase === 'fallbackConfirm') document.querySelector('#wifi-action-confirmBluetooth')?.focus({ preventScroll:true });
  }
  function beginTransfer(channel) {
    if (!state.control) { state.phase = 'controlWait'; return; }
    state.channel = channel; state.current = remaining()[0]?.id || null;
    state.phase = state.current ? 'transferring' : 'saved';
  }
  function restoreNetwork() {
    if (!state.control && !['closed','unavailable'].includes(state.hotspot)) { state.phase = 'controlWait'; return; }
    state.phase = 'restoring'; state.hotspot = ['closed','unavailable'].includes(state.hotspot) ? 'closed' : 'closing'; state.network = 'restoring'; state.restore = 'attempting';
  }
  function act(action) {
    lastAction = action;
    if (action === 'wifi') { if (!state.control || !remaining().length) return; state.nextTransport = 'wifi'; state.fallbackConfirmed = false; state.fallbackFrom = null; state.phase = 'confirm'; }
    if (action === 'join') { state.priorNetwork = state.network; state.phase = 'joining'; state.hotspot = 'opening'; state.network = 'switching'; state.restore = 'pending'; }
    if (action === 'refuse') { state.phase = state.network === 'original' ? 'refused' : 'interrupted'; state.nextTransport = null; }
    if (action === 'joined') { state.hotspot = 'on'; state.network = 'card'; beginTransfer('wifi'); }
    if (action === 'joinFailed') { state.phase = 'joinFailed'; state.hotspot = 'unavailable'; state.network = state.priorNetwork === 'original' ? 'original' : 'unknown'; state.restore = state.network === 'original' ? 'notNeeded' : 'failed'; }
    if (action === 'transferDone') state.phase = 'verifying';
    if (action === 'verified') {
      state.completed.add(state.current); state.completedVia[state.current] = state.channel;
      beginTransfer(state.channel);
    }
    if (action === 'interrupt') state.phase = 'interrupted';
    if (action === 'fallback') { state.fallbackFrom = state.phase; state.phase = 'fallbackConfirm'; }
    if (action === 'cancelFallback') state.phase = state.fallbackFrom || 'select';
    if (action === 'confirmBluetooth') {
      if (!state.control) return;
      state.fallbackConfirmed = true; state.nextTransport = 'bluetooth';
      if (state.network === 'original' && ['closed','unavailable'].includes(state.hotspot)) { state.hotspot = 'closed'; beginTransfer('bluetooth'); }
      else restoreNetwork();
    }
    if (action === 'restore') restoreNetwork();
    if (action === 'restored') {
      state.hotspot = 'closed'; state.network = 'original'; state.restore = 'restored';
      if (state.nextTransport === 'bluetooth' && remaining().length) beginTransfer('bluetooth');
      else state.phase = 'done';
    }
    if (action === 'restoreFailed') { state.hotspot = 'closed'; state.network = 'unknown'; state.restore = 'failed'; state.phase = 'restoreFailed'; }
    if (action === 'bluetoothAnyway') beginTransfer('bluetooth');
    if (action === 'finish') state.phase = 'done';
    if (action === 'controlOn') { state.control = true; state.phase = !remaining().length && state.completed.size ? 'saved' : state.network === 'original' ? 'select' : 'interrupted'; }
    if (action === 'reset') {
      applyScenario('normal');
      const url = new URL(location.href); url.searchParams.delete('demo'); history.replaceState(null, '', url);
    }
    if (action === 'theme') root.dataset.mode = root.dataset.mode === 'dark' ? 'light' : 'dark';
    if (action === 'scope') lastAction = '原侧栏仅保留 chrome；本轮只演示卡页 Wi-Fi 流程，未跳转其他产品页';
    render();
  }
  function switchVariant(direction) {
    if (embedded) return;
    variant = variants[(variants.indexOf(variant) + direction + variants.length) % variants.length];
    lastAction = `切换方案 ${variant}；保留内存任务状态以便比较`;
    updateURL(); render();
  }

  if (!journey) {
    document.querySelector('.proto-head h1').textContent = 'koe · Wi-Fi 主传输 · 三方案未定案';
    document.querySelector('.proto-head .meta').textContent = 'Throwaway 原型 · 所有连接、进度与资料均为模拟；蓝牙控制不可省略，Wi-Fi 负责优先传输正文。';
    const exit = document.querySelector('.proto-head .back-link'); exit.textContent = '退出 Wi-Fi 预览（原索引）';
    document.querySelector('.side-item.on > span:nth-child(2)').textContent = '示例录音卡';
    document.querySelector('.side-item.on .n').textContent = '3';
    document.querySelectorAll('.col-side a').forEach(a => { a.href = '#'; a.dataset.wifiAction = 'scope'; });
    document.querySelector('.col-list').remove(); document.querySelector('.col-detail').remove();
    workspace = document.createElement('main'); workspace.className = 'wifi-workspace'; workspace.setAttribute('aria-label', 'Wi-Fi 取回录音');
    document.querySelector('.split').append(workspace);
    document.querySelector('.cap').innerHTML = `<a class="back-link" href="user-journey.html?prototype=wifi&variant=${variant}">Wi-Fi 优先旅程（预览）</a> · 刷新重置模拟状态，未选定最终方案。`;
  } else {
    document.querySelector('header h1').textContent = 'Wi-Fi 优先 · 旅程增量预览';
    document.querySelector('.mast p').textContent = 'Throwaway / 模拟 / 未定案。只预览新增连接与恢复步骤；无 query 的原旅程保持原样。';
    document.querySelector('nav .links').innerHTML = '<a href="#jA">A 首次使用插入点</a><a href="#jB">B 日常取回插入点</a><a href="#jC">C 异常恢复插入点</a>';
    document.querySelector('.modes').innerHTML = button('theme', '切换外观');
    document.querySelector('body > footer').textContent = '模拟旅程，不读取设备、密钥或录音。用户选择方案后才正式整合，不代表实现或验收完成。';
  }
  const design = document.createElement('section'); design.className = 'wifi-design'; design.setAttribute('aria-label','设计状态（模拟），产品窗口以外');
  design.innerHTML = `<h2>设计状态（模拟）</h2><div class="wifi-design-controls"><label for="wifi-scenario">场景入口 <select id="wifi-scenario">${Object.entries(scenarioNames).map(([id,text]) => `<option value="${id}">${text}</option>`).join('')}</select></label><label for="wifi-control-toggle"><input id="wifi-control-toggle" type="checkbox">蓝牙控制已连接（模拟）</label>${!journey ? '<label for="wifi-size">窗口 <select id="wifi-size"><option value="default">1120 × 720</option><option value="min">1020 × 560</option></select></label>' : ''}${button('reset', '重置模拟')}${journey ? '' : button('theme', '切换外观')}</div><p>此区不属于产品：手动推进模拟状态，无真实请求、无持久化；刷新重置到入口预设。故障入口直接放置示例状态，不表示执行过设备操作。</p><p id="wifi-state-summary"></p><details open><summary>完整相关状态</summary><pre id="wifi-state-json"></pre></details>`;
  document.body.append(design);
  const switcher = document.createElement('div'); switcher.className = 'wifi-switcher'; switcher.hidden = embedded;
  switcher.setAttribute('role','group'); switcher.setAttribute('aria-label','切换未定案 Wi-Fi 方案');
  switcher.innerHTML = '<button type="button" data-variant-direction="-1" aria-label="上一个方案">←</button><strong id="wifi-variant-label"></strong><button type="button" data-variant-direction="1" aria-label="下一个方案">→</button>';
  document.body.append(switcher);
  if (embedded) design.hidden = true;
  document.addEventListener('click', e => {
    const target = e.target.closest('[data-wifi-action], [data-variant-direction], [data-queue-filter]');
    if (!target || target.disabled) return;
    e.preventDefault();
    if (target.dataset.variantDirection) switchVariant(Number(target.dataset.variantDirection));
    else if (target.dataset.queueFilter) { state.queueFilter = target.dataset.queueFilter; lastAction = `查看队列：${state.queueFilter}`; render(); }
    else act(target.dataset.wifiAction);
  });
  document.addEventListener('change', e => {
    if (e.target.dataset.record) {
      const id = e.target.dataset.record;
      if (e.target.checked) state.selected.add(id); else state.selected.delete(id);
      if (state.phase === 'done') { state.phase = 'select'; state.channel = 'none'; state.current = null; state.nextTransport = null; state.fallbackConfirmed = false; }
      lastAction = '更新本批次选择'; render();
    }
    if (e.target.id === 'wifi-scenario') { applyScenario(e.target.value); lastAction = `载入模拟情境：${scenarioNames[e.target.value]}`; render(); }
    if (e.target.id === 'wifi-size') { root.dataset.win = e.target.value; lastAction = '切换预览尺寸'; render(); }
    if (e.target.id === 'wifi-control-toggle') {
      state.control = e.target.checked;
      if (!state.control && !['saved','done','restoreFailed'].includes(state.phase)) state.phase = 'controlWait';
      else if (state.control && state.phase === 'controlWait') state.phase = state.network === 'original' ? 'select' : 'interrupted';
      lastAction = '切换模拟蓝牙控制连接'; render();
    }
  });
  document.addEventListener('keydown', e => {
    if (embedded || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    const focused = document.activeElement;
    if (focused && (focused.matches('input, textarea, select') || focused.isContentEditable)) return;
    if (e.key === 'ArrowLeft' || e.key === 'ArrowRight') {
      e.preventDefault(); switchVariant(e.key === 'ArrowLeft' ? -1 : 1);
    }
  });
  updateURL(); render();
})();

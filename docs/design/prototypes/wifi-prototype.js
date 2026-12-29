/* THROWAWAY R2: A is the chosen design direction, not a shipped implementation.
   All records, connection/results and transcription scheduling are synthetic.
   Memory only. Canonical full journey is owned by journey.js, never replaced here. */
(() => {
  const query = new URLSearchParams(location.search);
  if (query.get('prototype') !== 'wifi' || location.pathname.endsWith('user-journey.html')) return;
  const root = document.documentElement;
  const embedded = window.top !== window || ['1','true'].includes(query.get('embed'));
  const variants = ['A','B','C'];
  const names = { A:'Wi-Fi 快传 · 选定方向', B:'连接向导 · 历史对比', C:'队列中心 · 历史对比' };
  let variant = variants.includes(query.get('variant')) ? query.get('variant') : 'A';
  const recordings = [
    { id:'leaf', title:'林间随记（示例）', date:'2032-04-12 09:20', duration:'12:40', mb:5.4 },
    { id:'idea', title:'灵感片段（示例）', date:'2032-04-12 10:35', duration:'08:15', mb:3.2 },
    { id:'draft', title:'草稿回顾（示例）', date:'2032-04-11 15:10', duration:'21:30', mb:8.1 },
    { id:'archive', title:'旧随记（示例）', date:'2032-04-09 11:00', duration:'05:10', mb:2.0, history:true },
    { id:'new', title:'新增片段（示例）', date:'2032-04-12 16:45', duration:'03:20', mb:1.5, refresh:true }
  ];
  const stages = { select:'选择录音，Wi-Fi 快传', controlWait:'先连接蓝牙', confirm:'确认本批切网', joining:'正在加入卡热点',
    transferring:'正在取回录音', verifying:'接收完成，正在校验', writing:'校验通过，正在写入录音库',
    interrupted:'本条中断，已入库项保留', controlLost:'蓝牙连接中断，本批已暂停', refused:'已取消首次切网',
    joinFailed:'加入卡热点失败', validationFailed:'本条完整性校验未通过', writeFailed:'本机写入失败',
    registrationPending:'完整文件待核对登记', restoring:'本批已结束，自动尝试恢复网络', restoreFailed:'录音结果保留，网络尚未恢复',
    done:'本批已结束', fallbackConfirm:'确认仅本批使用蓝牙备用' };
  const networkNames = { original:'原网络（示例）', card:'录音卡网络（示例）', other:'另一网络（示例）', switching:'切网结果尚未确认', unknown:'当前网络尚未确认' };
  const hotspotNames = { closed:'已确认关闭（模拟）', opening:'开启结果待确认', on:'仍开启（模拟）', closing:'正在尝试关闭', unknown:'未确认关闭，可能仍开启', closeFailed:'关闭失败，可能仍开启' };
  const restoreNames = { notNeeded:'未切网', pending:'批次结束后自动尝试', attempting:'正在尝试恢复 Mac 网络', restored:'已离开卡热点；互联网另行核对', failed:'尚未恢复，请手动检查' };
  const scenarioNames = { normal:'首次选择', daily:'日常新增（有历史入库）', confirm:'切网确认', joining:'加入中', transferring:'传输中', verifying:'校验中', writing:'本机写入中',
    interrupted:'部分完成后中断', stopped:'部分完成后主动停止', refused:'拒绝首次切网', retryConfirm:'卡网络上重试确认', joinFailed:'首次热点不可用', joinFailedAway:'非原网络加入失败',
    controlWait:'首次蓝牙未连接', controlLost:'途中蓝牙断开', controlLostJoining:'加入时控制断开', restoreFailed:'全部入库但恢复失败', hotspotCloseFailed:'Mac 已恢复但热点未关闭',
    validationFailed:'校验失败', writeFailed:'本机写入失败', registrationPending:'登记待核对', saved:'已保存库视图', library:'已保存库（已离开热点）', restoring:'自动网络恢复中', manualNetwork:'手动换网后待检查' };
  let state;
  let lastAction = '打开合成入口';
  const titleFor = id => recordings.find(r => r.id===id)?.title || '未选择';
  const inventory = () => recordings.filter(r => (!r.history || state.daily) && (!r.refresh || state.refreshed));
  const batchIds = () => state.locked ? state.batch : [...state.selected];
  const remaining = () => recordings.filter(r => batchIds().includes(r.id) && !state.completed.has(r.id));
  const batchSaved = () => state.batch.filter(id => state.batchSaved.has(id));
  const total = ids => recordings.filter(r => ids.includes(r.id)).reduce((n,r) => n+r.mb,0).toFixed(1);
  const canSelect = () => !state.locked;
  const activePhases = ['joining','transferring','verifying','writing','interrupted','controlLost','joinFailed','validationFailed','writeFailed','registrationPending'];
  const button = (action,text,primary=false,disabled=false) => `<button id="wifi-action-${action}" type="button" class="btn${primary?' pri':''}" data-wifi-action="${action}"${disabled?' disabled':''}>${text}</button>`;
  const link = (demo='normal') => `card.html?prototype=wifi&variant=${variant}&demo=${demo}`;
  function freezeBatch() {
    if (state.locked) return;
    state.batch = [...state.selected].filter(id => !state.completed.has(id) && !state.pendingReview.has(id));
    state.batchSaved = new Set(); state.locked = true; state.outcome = null;
  }
  function applyScenario(scene) {
    state = { scenario:scene, view:'card', recordId:null, daily:scene==='daily', refreshed:false, phase:'select', control:true,
      channel:'none', network:'original', internet:'unknown', hotspot:'closed', restore:'notNeeded', selected:new Set(['leaf','idea','draft']),
      completed:new Set(), completedVia:{}, batch:[], batchSaved:new Set(), locked:false, current:null, attempted:new Set(),
      received:new Set(), receivedVia:{}, validated:new Set(), pendingReview:new Set(), itemResults:{}, fallbackConfirmed:false, fallbackFrom:null, fallbackContext:null,
      nextTransport:null, queueFilter:'all', outcome:null, pauseFrom:null, manualGuide:false, playing:false,
      autoTranscription:'manual', networkConsent:false, refreshNote:'清单为合成示例', lastNetworkCheck:'未检查互联网' };
    if (state.daily) { state.completed.add('archive'); state.completedVia.archive='wifi'; }
    if (scene==='controlWait') { state.control=false; state.phase='controlWait'; return; }
    if (['normal','daily'].includes(scene)) return;
    state.selected=new Set(['leaf','idea']); freezeBatch();
    state.current='leaf';
    if (scene==='confirm') { state.phase='confirm'; return; }
    if (scene==='refused') { state.phase='refused'; state.locked=false; return; }
    if (scene==='joinFailed') { state.phase='joinFailed'; state.hotspot='unknown'; return; }
    state.network='card'; state.hotspot='on'; state.restore='pending'; state.internet='unavailable'; state.channel='wifi';
    state.phase=scene;
    if (scene==='joining') { state.network='switching'; state.hotspot='opening'; return; }
    if (scene==='controlLostJoining') { state.pauseFrom='joining'; state.phase='controlLost'; state.control=false; state.network='switching'; state.hotspot='unknown'; return; }
    if (['transferring','verifying','writing'].includes(scene)) {
      state.attempted.add('leaf'); if (scene!=='transferring') {state.received.add('leaf');state.receivedVia.leaf='wifi';} if (scene==='writing') state.validated.add('leaf'); return;
    }
    state.completed.add('leaf'); state.completedVia.leaf='wifi'; state.batchSaved.add('leaf'); state.current='idea'; state.attempted.add('idea');
    if (scene==='retryConfirm') state.phase='confirm';
    if (scene==='joinFailedAway') { state.phase='joinFailed'; state.hotspot='unknown'; }
    if (scene==='controlLost') { state.phase='controlLost'; state.pauseFrom='transferring'; state.control=false; }
    if (['validationFailed','writeFailed','registrationPending'].includes(scene)) {state.received.add('idea');state.receivedVia.idea='wifi';}
    if (['writeFailed','registrationPending'].includes(scene)) state.validated.add('idea');
    if (scene==='registrationPending') state.pendingReview.add('idea');
    if (scene==='stopped') beginRecovery('stopped');
    if (['restoreFailed','saved','library','restoring','hotspotCloseFailed','manualNetwork'].includes(scene)) {
      state.completed.add('idea'); state.completedVia.idea='wifi'; state.batchSaved.add('idea'); state.current=null; state.outcome='completed';
      state.hotspot='closed'; state.phase='restoreFailed'; state.restore='failed'; state.network='unknown'; state.internet='unknown';
      if (scene==='saved') state.view='library';
      if (scene==='library') { state.view='library'; state.phase='done'; state.network='original'; state.restore='restored'; }
      if (scene==='restoring') { state.phase='restoring'; state.network='card'; state.hotspot='closing'; state.restore='attempting'; }
      if (scene==='hotspotCloseFailed') { state.hotspot='closeFailed'; state.phase='done'; state.network='original'; state.restore='restored'; }
      if (scene==='manualNetwork') { state.network='other'; state.phase='done'; state.restore='restored'; }
    }
  }
  function channelLabel() { return state.channel==='none' ? '录音文件：优先 Wi-Fi' : `录音文件：${state.channel==='wifi'?'Wi-Fi 主传输':'蓝牙备用（仅本批）'}`; }
  function statusMessage() {
    const saved=`本批已入库 ${batchSaved().length}/${state.batch.length} 条；历史已入库 ${state.completed.size-batchSaved().length} 条。`;
    switch(state.phase) {
      case 'select': return [stages.select,'默认选未入库项；每批确认切网。蓝牙用于发现、认证与热点开关，文件优先走 Wi-Fi。'];
      case 'controlWait': return [stages.controlWait,'这是首次/空闲未连接。连接并认证后才能开启卡热点；不会自动改用蓝牙传文件。'];
      case 'confirm': return [stages.confirm,`本批 ${remaining().length} 条、合成 ${total(remaining().map(r=>r.id))} MB。${state.network==='card'?'当前仍在卡热点；取消重试并不等于回到原网络。':'将临时加入录音卡网络（示例）。'}`];
      case 'joining': return [stages.joining,'尚未开始接收录音；可以随时停止并尝试恢复 Mac 网络。'];
      case 'transferring': return [`第 ${state.batch.indexOf(state.current)+1}/${state.batch.length} 条 · ${titleFor(state.current)}`,'正在接收，不是已保存。此处为模拟进度，没有实测速率或预计耗时。'];
      case 'verifying': return [stages.verifying,`「${titleFor(state.current)}」已接收，但完整性尚未确认。中止校验不会把它计入库，接收件保留待核对。`];
      case 'writing': return [stages.writing,'录音完整性已通过，但库登记尚未提交；只有模拟提交成功后才增加入库数。'];
      case 'interrupted': return [stages.interrupted,`${saved} 未完成项下次从零，不是断点续传。可以重试、明确改用蓝牙，或停止恢复网络。`];
      case 'controlLost': return [stages.controlLost,`${saved} ${state.pauseFrom==='joining'?'加入热点尚未确认，未开始接收。':'当前未完成项保守暂停，不假设 Wi-Fi 可脱离蓝牙继续。'} 卡热点未确认关闭；Mac 恢复网络不需等待蓝牙。`];
      case 'joinFailed': return [stages.joinFailed,'热点未开启、系统拒绝或加入超时需分别核验；当前示例未确认热点关闭，不自动转蓝牙。'];
      case 'validationFailed': return [stages.validationFailed,`${saved} 本条已接收但校验失败，不能入库。这不是 Wi-Fi 中断；可重新核验保留文件，或停止后另行从零取回。`];
      case 'writeFailed': return [stages.writeFailed,`${saved} 完整文件已保留，问题在本机写入；不要求重新连 Wi-Fi。修复本机条件后可重试登记。`];
      case 'registrationPending': return [stages.registrationPending,`${saved} 提交结果尚未确认，不当成功或无文件。保留完整文件，先核对再决定是否补登记，避免重复下载。`];
      case 'restoring': return [stages.restoring,`${saved} ${state.outcome==='stopped'?'已停止；未完成项不计入库，下次从零。':''} 现在独立尝试关闭卡热点和恢复 Mac 网络，结果分别确认。`];
      case 'restoreFailed': return [stages.restoreFailed,`${saved} Mac 网络恢复失败不改变录音结果。可手动换网、重新检查，或先查看录音；离开热点不代表互联网可达。`];
      case 'fallbackConfirm': return [stages.fallbackConfirm,`将取回 ${remaining().length} 条：${remaining().map(r=>r.title).join('、')}。${batchSaved().length} 条本批已保存不重传；只对这次剩余项生效，下批仍默认 Wi-Fi。`];
      case 'refused': return [stages.refused,'没有改变当前网络，也没有开始传输。可以重新选择 Wi-Fi，或明确用蓝牙取回本批。'];
      default: return [state.outcome==='stopped'?'本批已停止，已入库项保留':stages.done,`${saved} Mac：${networkNames[state.network]}；互联网${state.internet==='available'?'已模拟确认可达':'尚未确认可达'}。${!['closed'].includes(state.hotspot)?' 卡热点仍未确认关闭。':''}`];
    }
  }
  function networkStrip() {
    return `<div class="wifi-network-strip"><span>蓝牙连接：<b>${state.control?'已连接':'未连接'}</b></span><span>Mac：<b>${networkNames[state.network]}</b></span><span>卡热点：<b>${hotspotNames[state.hotspot]}</b></span><span>互联网：<b>${{unknown:'未确认',unavailable:'当前不可用（模拟）',available:'可达（模拟）'}[state.internet]}</b></span></div>`;
  }
  const stopLabel=()=>state.phase==='verifying'?'中止校验并恢复网络（本条不入库）':'停止并恢复网络';
  function actionMarkup() {
    const disabled=!state.control || !remaining().length;
    switch(state.phase) {
      case 'controlWait': return button('controlOn','连接并认证蓝牙（模拟）',true);
      case 'confirm': return button('join','同意本批切网（模拟）',true,!state.control)+button('refuse',state.network==='original'?'不切网，保留原连接':'取消重试并恢复 Mac 网络');
      case 'joining': return button('joined','模拟已加入热点',true)+button('stop',stopLabel());
      case 'transferring': return button('transferDone','模拟接收完成',true)+button('stop',stopLabel());
      case 'verifying': return button('validated','模拟校验通过',true)+button('stop',stopLabel());
      case 'writing': return button('committed','模拟提交入库成功',true)+button('stop','停止并恢复网络（登记待核对）');
      case 'controlLost': return button('controlOn','重连蓝牙（模拟）',true)+button('stop','不等蓝牙，先恢复 Mac 网络');
      case 'validationFailed': return button('revalidate','重新核验保留文件（模拟）',true)+button('stop','保留材料，停止并恢复网络');
      case 'writeFailed': return button('retryWrite','本机条件已修复，重试登记（模拟）',true)+button('stop','保留文件，停止并恢复网络');
      case 'registrationPending': return button('reviewCommitted','模拟核对：已提交入库',true)+button('retryWrite','模拟核对：未提交，补登记')+button('stop','保留文件，停止并恢复网络');
      case 'restoring': return button('restored','模拟 Mac 回到原网络',true)+button('restoreFailed','模拟 Mac 恢复失败');
      case 'restoreFailed': return button('restore','再次尝试恢复 Mac 网络',true)+button('manualGuide','手动网络设置指引')+button('manualOther','模拟已手动连接另一网络')+button('checkNetwork','重新检查（模拟）')+(state.nextTransport==='bluetooth'?button('fallbackUnrestored','网络未恢复，重新确认蓝牙备用'):button('abandon','稍后再传，保留恢复提醒'));
      case 'fallbackConfirm': return button('cancelFallback','取消备用，返回任务')+button('confirmBluetooth',remaining().some(r=>state.attempted.has(r.id))?'确认：未完成项从零开始':'确认：开始蓝牙取回',false,!state.control);
      case 'done': return (state.hotspot!=='closed'?(state.control?button('closeHotspot','再次尝试关闭卡热点'):button('controlOn','重连蓝牙以关闭卡热点（模拟）')):'')+button('newBatch','继续选择下一批',true)+button('library','查看已保存录音')+(state.internet!=='available'?button('checkInternet','模拟检查互联网可达'): '');
      default: return button('wifi',state.phase==='select'?'Wi-Fi 快传':'重新尝试 Wi-Fi',true,disabled)+button('fallback','改用蓝牙备用…',false,disabled)+(state.locked || state.network!=='original'?button('stop',stopLabel()):'');
    }
  }
  function recoveryNote() { return state.restore==='failed'?'<p class="wifi-warning">原网络尚未恢复；已入库录音仍可查看。</p>':''; }
  function connectionStrip() { return `<div class="wifi-connection"><span>蓝牙连接：${state.control?'已连接':'未就绪'}</span><span>${channelLabel()}</span></div>`; }
  function progressMarkup() {
    if (state.phase==='transferring') return '<div class="wifi-progress"><label for="wifi-progress">本条接收进度（模拟）</label><progress id="wifi-progress" value="46" max="100">46%</progress></div>';
    if (['verifying','writing','registrationPending'].includes(state.phase)) return `<p class="wifi-checking">接收完成 ✓ → ${state.validated.has(state.current)?'校验通过 ✓ → 库登记尚未确认':'完整性校验中…尚未入库'}</p>`;
    return '';
  }
  function itemStatus(r) {
    if (state.completed.has(r.id)) return `已校验入库 · ${state.completedVia[r.id]==='bluetooth'?'蓝牙备用':'Wi-Fi'}`;
    if (state.pendingReview.has(r.id)) return '完整文件保留 · 登记待核对';
    if (state.current===r.id && !['done','restoring','restoreFailed'].includes(state.phase)) {
      if (['transferring','verifying','writing','validationFailed','writeFailed','controlLost','interrupted'].includes(state.phase)) return stages[state.phase];
    }
    if (state.itemResults[r.id]) return state.itemResults[r.id];
    return state.selected.has(r.id)?'已选入本批 · 等待取回':'未选入本批次';
  }
  function selectionList(prefix) {
    return `<fieldset class="wifi-selection"><legend>全部为合成资料 · 默认选择未入库项</legend>${inventory().map(r=>`<label class="wifi-record" for="${prefix}-${r.id}"><input id="${prefix}-${r.id}" type="checkbox" data-record="${r.id}" ${state.selected.has(r.id)?'checked':''} ${!canSelect()||state.completed.has(r.id)||state.pendingReview.has(r.id)?'disabled':''}><span><strong>${r.title}</strong><small>${r.date} · ${r.duration} · ${r.mb.toFixed(1)} MB（合成）</small><small class="${state.completed.has(r.id)?'wifi-ok':''}">${itemStatus(r)}</small></span></label>`).join('')}</fieldset>`;
  }
  function summaryMarkup() {
    return `<div class="wifi-summary"><span>本批 <b>${batchIds().length}</b> 条 · 合成 ${total(batchIds())} MB</span><span>本批入库 <b>${batchSaved().length}</b> 条</span><span>历史入库 <b>${state.completed.size-batchSaved().length}</b> 条</span></div>`;
  }
  function phaseExtras() {
    if (state.phase==='confirm') return `<div class="wifi-consent"><strong>${networkNames[state.network]} → 录音卡网络（示例）</strong><p>可能暂时无法上网，通话、远程连接与云同步可能中断。每批确认，不记住同意；结束后自动尝试恢复，不保证恢复时间或成功。</p></div>`;
    if (state.phase==='fallbackConfirm') return `<div class="wifi-consent"><ul>${remaining().map(r=>`<li>${r.title} · ${state.attempted.has(r.id)?'中断项，从零重试':'首次取回，不称重试'}</li>`).join('')}</ul><p>仅本次生效，可能较慢，不改下批 Wi-Fi 优先。${state.fallbackContext==='afterRestoreFailure'?'此前恢复已失败。再次确认后仅用蓝牙取回以上未完成项；网络仍未恢复、热点不保证已关闭，互联网仍未确认。完成后仍会尝试恢复。':state.network==='card'||state.restore==='failed'?'网络尚未恢复；先尝试恢复，再开始已确认的蓝牙任务。恢复失败仍需再确认。':'无需切换 Mac 网络。'}</p></div>`;
    if (state.manualGuide) return '<div class="wifi-consent"><strong>手动设置指引（仅页面示意）</strong><p>在 Mac 菜单栏 Wi-Fi 中选择可用网络，再回此页重新检查；也可以连接其他网络。这里不会打开系统设置或作答权限。</p></div>';
    return '';
  }
  function renderVariantA() {
    const [heading,note]=statusMessage();
    return `<div class="wifi-layout-a"><section class="wifi-a-list"><div class="wifi-list-head"><b>卡上共 ${inventory().length} 条 · 待取回 ${inventory().filter(r=>!state.completed.has(r.id)&&!state.pendingReview.has(r.id)).length} 条</b><div>${button('selectAll','全选未入库',false,state.locked)}${button('clear','清空选择',false,state.locked)}</div><small>${state.locked?'本批已锁定，结束后再选':'开始前可调整本批范围'} · ${state.refreshNote}</small></div>${selectionList('a')}</section><section class="wifi-a-detail"><div class="wifi-phase-content"><div class="wifi-eyebrow">Wi-Fi 文件主传输 · 蓝牙发现/认证/热点控制</div><h2 id="wifi-phase-title" tabindex="-1">${heading}</h2>${summaryMarkup()}<p class="wifi-phase-copy">${note}</p>${progressMarkup()}${phaseExtras()}${recoveryNote()}${state.current?`<p class="wifi-muted">当前：${titleFor(state.current)} · 卡上原件不删、不上传。</p>`:''}</div><div class="wifi-action-shelf">${networkStrip()}<p class="wifi-muted">${state.lastNetworkCheck}</p><div class="wifi-actions ${state.phase==='select'?'wifi-initial-actions':''}">${actionMarkup()}</div><p class="wifi-muted">${state.locked?'已入库项保留；未完成项下次从零。':'快传需每批确认临时切网。'}</p></div></section></div>`;
  }
  // R2 keeps the historical B/C body hierarchy; only shared semantics are repaired.
  function renderVariantB() {
    const [heading, note] = statusMessage();
    const phaseIndex = { select:0, controlWait:0, confirm:1, refused:1, joining:2, joinFailed:2, transferring:3, interrupted:3, fallbackConfirm:3, verifying:4, saved:5, restoring:5, restoreFailed:5, done:5, controlLost:3, writing:4, validationFailed:4, writeFailed:4, registrationPending:4 }[state.phase];
    const steps = ['选择', '切网确认', '加入卡热点', '传输', '校验入库', '恢复网络'];
    return `<div class="wifi-layout-b"><ol class="wifi-stepper" aria-label="快传连接向导">${steps.map((text, i) => `<li ${i === phaseIndex ? 'aria-current="step"' : ''} class="${i < phaseIndex ? 'past' : ''}"><span>${i+1}</span>${text}</li>`).join('')}</ol><section class="wifi-guide-sheet"><div class="wifi-guide-title"><span class="wifi-eyebrow">连接向导 · ${phaseIndex+1} / 6</span><span class="wifi-muted">Wi-Fi 优先</span></div><h2 id="wifi-phase-title" tabindex="-1">${heading}</h2><p class="wifi-guide-copy">${note}</p>${state.phase === 'select' || state.phase === 'controlWait' ? selectionList('b') : `<div class="wifi-guide-selection"><strong>本批次录音</strong>${inventory().filter(r => state.selected.has(r.id)).map(r => `<p>${r.title}<span class="${state.completed.has(r.id) ? 'wifi-ok' : 'wifi-muted'}">${itemStatus(r)}</span></p>`).join('')}</div>`}${progressMarkup()}${recoveryNote()}${state.phase === 'confirm' ? `<div class="wifi-network-change"><span>${networkNames[state.network]}</span><b aria-hidden="true">→</b><span>录音卡网络（示例）</span></div><p class="wifi-warning">切网期间可能暂时无法上网。不同意可以取消，不会自动转用蓝牙。</p>` : ''}<footer class="wifi-guide-footer"><div class="wifi-actions">${actionMarkup()}</div><small>蓝牙控制：${state.control ? '已连接' : '未就绪'} · ${channelLabel()}</small></footer></section><div class="wifi-guide-context">${summaryMarkup()}<p>当前网络：${networkNames[state.network]} · 恢复：${restoreNames[state.restore]}</p></div></div>`;
  }
  // Variant C: queue/table first, with a docked task-level connection control.
  function renderVariantC() {
    const [heading, note] = statusMessage();
    const visible = inventory().filter(r => state.queueFilter === 'all' || (state.queueFilter === 'completed' ? state.completed.has(r.id) : !state.completed.has(r.id)));
    return `<div class="wifi-layout-c"><section class="wifi-queue"><header class="wifi-queue-head"><div><h2>录音取回队列</h2><p class="wifi-muted">完成项留在队列，只重试未完成项。</p></div><div class="wifi-tabs" role="group" aria-label="查看队列">${[['all','全部'],['waiting','未完成'],['completed','已完成']].map(([id,text]) => `<button id="wifi-filter-${id}" type="button" data-queue-filter="${id}" aria-pressed="${state.queueFilter === id}">${text}</button>`).join('')}</div></header><table class="wifi-queue-table"><caption class="wifi-muted">选择录音加入当前 Wi-Fi 批次；蓝牙只作确认后的备用。</caption><thead><tr><th scope="col">选择</th><th scope="col">录音</th><th scope="col">任务状态</th><th scope="col">本次通道</th></tr></thead><tbody>${visible.length ? visible.map(r => `<tr class="${r.id === state.current ? 'current' : ''}"><td><input id="c-${r.id}" aria-label="选择${r.title}" type="checkbox" data-record="${r.id}" ${state.selected.has(r.id) ? 'checked' : ''} ${!canSelect() || state.completed.has(r.id) ? 'disabled' : ''}></td><th scope="row"><label for="c-${r.id}">${r.title}</label></th><td class="${state.completed.has(r.id) ? 'wifi-ok' : ''}">${itemStatus(r)}</td><td>${state.completed.has(r.id) ? (state.completedVia[r.id] === 'wifi' ? 'Wi-Fi' : '蓝牙备用') : state.selected.has(r.id) && state.channel !== 'none' ? (state.channel === 'wifi' ? 'Wi-Fi' : '蓝牙备用') : '—'}</td></tr>`).join('') : '<tr><td colspan="4" class="wifi-empty">这里还没有记录，切换「全部」查看待取回项。</td></tr>'}</tbody></table>${summaryMarkup()}<p class="wifi-muted">录音完成状态与网络恢复分别记录；恢复网络失败不会将完成项移回失败队列。</p></section><aside class="wifi-task-dock" aria-label="本批次的连接与传输"><div><span class="wifi-eyebrow">本批次连接</span><h3 id="wifi-phase-title" tabindex="-1">${heading}</h3><p>${note}</p>${progressMarkup()}${recoveryNote()}</div><div class="wifi-dock-controls">${connectionStrip()}<p class="wifi-muted">${networkNames[state.network]} · 热点${hotspotNames[state.hotspot]}</p><div class="wifi-actions">${actionMarkup()}</div></div></aside></div>`;
  }

  function renderLibrary() {
    const ids=[...state.completed];
    return `<section class="wifi-library"><h2 id="wifi-phase-title" tabindex="-1">已保存录音 · ${ids.length} 条</h2><p>这是当前内存库，切换视图不取消传输/恢复。只有校验且模拟提交成功的项出现在这里。</p><div class="wifi-library-list">${ids.length?ids.map(id=>`<article><div><strong>${titleFor(id)}</strong><p class="wifi-ok">已校验入库 · ${state.completedVia[id]==='bluetooth'?'蓝牙备用':'Wi-Fi'}</p><small>${recordings.find(r=>r.id===id).date}（合成）</small></div><button id="wifi-open-${id}" type="button" class="btn" data-open-record="${id}">查看 / 模拟回听</button></article>`).join(''):'<p>还没有已入库录音。可回任务继续，未校验或待登记项不冒充成功。</p>'}</div>${state.pendingReview.size?`<aside><b>完整文件待核对 · ${state.pendingReview.size} 条，不计入库</b>${[...state.pendingReview].map(id=>`<p>${titleFor(id)} <button class="btn" type="button" data-review-record="${id}" ${state.locked&&!['done','restoreFailed'].includes(state.phase)?'disabled':''}>核对登记（模拟）</button></p>`).join('')}</aside>`:''}${button('task','回到当前任务',true)}${button('settings','查看独立转录设置')}</section>`;
  }
  function renderRecord() {
    return `<section class="wifi-library"><h2 id="wifi-phase-title" tabindex="-1">${titleFor(state.recordId)}</h2><p class="wifi-ok">已校验入库（模拟）</p><p>只显示模拟回听状态，不加载真实音频、不发网络请求。</p>${button('play',state.playing?'暂停模拟回听':'播放模拟回听',true)}${button('library','返回已保存录音')}${button('task','回到任务')}<p>转录、编辑、导出的既有完整演示在独立标签页继续；本页任务保留，不复制或上传录音。</p><a class="btn" href="detail.html?scene=ready&memory=1" target="_blank" rel="noopener">打开回听 / 转录 / 导出演示（独立示例）</a></section>`;
  }
  function transcriptionMessage() {
    if (state.autoTranscription==='manual') return '转录：手动；本地快传未授权上传';
    if (state.autoTranscription==='local') return '本地自动转录：已选择，模拟待执行，不上传';
    if (!state.networkConsent) return '网络转录：尚未单独同意上传，不调度';
    return state.internet==='available'&&state.network!=='card'?'网络转录：已单独授权，可调度（模拟，未发送）':'网络转录：已单独授权，等待离开卡热点且互联网确认可达';
  }
  function renderSettings() {
    return `<section class="wifi-library"><h2 id="wifi-phase-title" tabindex="-1">独立转录设置（模拟）</h2><p>同意 Wi-Fi 快传不等于同意转录或上传。此处不执行转录；既有云端确认流程不变。</p><label for="wifi-transcription">入库后 <select id="wifi-transcription"><option value="manual" ${state.autoTranscription==='manual'?'selected':''}>手动转录（默认）</option><option value="local" ${state.autoTranscription==='local'?'selected':''}>已授权本地自动转录（模拟）</option><option value="network" ${state.autoTranscription==='network'?'selected':''}>网络自动转录（另需上传同意）</option></select></label><label class="wifi-consent-check" for="wifi-network-consent"><input id="wifi-network-consent" type="checkbox" ${state.networkConsent?'checked':''}>我单独同意此示例网络任务上传（仅模拟，不实际上传）</label><p>${transcriptionMessage()}</p>${button('task','回到任务',true)}${button('library','查看已保存录音')}<p><a href="settings.html?scene=confirm&memory=1" target="_blank" rel="noopener">查看既有按目标服务确认上传的独立演示 ↗</a></p></section>`;
  }
  function beginTransfer(channel) {
    if (!remaining().length) { state.current=null; beginRecovery('completed'); return; }
    if (!state.control) { state.pauseFrom=state.phase; state.phase='controlLost'; return; }
    state.channel=channel; state.current=remaining()[0]?.id||null;
    if (!state.current) { beginRecovery('completed'); return; }
    state.attempted.add(state.current); state.receivedVia[state.current]=channel; state.itemResults[state.current]='本次从零接收中'; state.phase='transferring';
  }
  function beginRecovery(outcome) {
    state.outcome=outcome; state.phase='restoring'; state.restore='attempting';
    if (state.hotspot!=='closed') state.hotspot=state.control?'closing':state.hotspot==='closeFailed'?'closeFailed':'unknown';
    // Network identity stays as last observed until a separate simulated result.
    // Mac restoration is deliberately NOT gated on Bluetooth.
    state.nextTransport=outcome==='fallback'?'bluetooth':null;
  }
  function stopBatch() {
    if (state.current && !state.completed.has(state.current)) {
      if (state.phase==='writing'||state.phase==='registrationPending') state.pendingReview.add(state.current);
      state.itemResults[state.current]=state.received.has(state.current)?'已中止；接收文件保留待核对，未入库':'已停止；下次从零取回';
    }
    beginRecovery('stopped');
  }
  function commitCurrent() {
    if (!state.current || !state.validated.has(state.current)) return;
    state.completed.add(state.current); state.completedVia[state.current]=state.receivedVia[state.current]||state.channel; state.batchSaved.add(state.current);
    state.pendingReview.delete(state.current); state.itemResults[state.current]='已校验且提交入库';
    beginTransfer(state.channel); // last item enters recovery automatically
  }
  function networkResult(network) {
    state.network=network; state.restore='restored'; state.internet='unknown'; state.lastNetworkCheck='只确认离开卡热点，未确认互联网'; state.manualGuide=false;
    if (state.nextTransport==='bluetooth' && remaining().length) {
      if (state.control) beginTransfer('bluetooth'); else state.phase='controlLost';
    } else state.phase='done';
  }
  function act(action) {
    lastAction=action;
    if (action==='wifi') { if (!state.control || !remaining().length) return; freezeBatch(); state.fallbackConfirmed=false; state.fallbackContext=null; state.nextTransport=null; state.phase='confirm'; }
    if (action==='join') { state.phase='joining'; state.pauseFrom=null; state.hotspot='opening'; state.network='switching'; state.internet='unknown'; state.restore='pending'; }
    if (action==='refuse') { if (state.network==='original') { state.phase='refused'; state.locked=false; } else stopBatch(); }
    if (action==='joined') { state.hotspot='on'; state.network='card'; state.internet='unavailable'; beginTransfer('wifi'); }
    if (action==='joinFailed') { state.phase='joinFailed'; state.hotspot='unknown'; }
    if (action==='transferDone') { state.received.add(state.current); state.phase='verifying'; }
    if (action==='validated') { state.validated.add(state.current); state.phase='writing'; }
    if (action==='committed'||action==='reviewCommitted') commitCurrent();
    if (action==='interrupt') { state.phase='interrupted'; state.itemResults[state.current]='传输中断；下次从零'; }
    if (action==='validationFailed') { state.phase='validationFailed'; state.validated.delete(state.current); }
    if (action==='writeFailed') state.phase='writeFailed';
    if (action==='registrationPending') { state.phase='registrationPending'; state.pendingReview.add(state.current); }
    if (action==='revalidate') state.phase='verifying';
    if (action==='retryWrite') state.phase='writing';
    if (action==='fallback'||action==='fallbackUnrestored') {
      state.fallbackContext=action==='fallbackUnrestored' && state.phase==='restoreFailed' && state.restore==='failed'
        && state.nextTransport==='bluetooth' && state.fallbackConfirmed ? 'afterRestoreFailure' : 'firstConfirmation';
      freezeBatch(); state.fallbackFrom=state.phase; state.fallbackReturnLocked=state.locked; state.phase='fallbackConfirm';
    }
    if (action==='cancelFallback') { state.fallbackContext=null; state.phase=state.fallbackFrom||'select'; if (['select','refused'].includes(state.phase)) state.locked=false; }
    if (action==='confirmBluetooth') {
      const afterFailedRestore=state.fallbackContext==='afterRestoreFailure' && state.restore==='failed' && state.nextTransport==='bluetooth';
      state.fallbackConfirmed=true;
      state.fallbackContext=afterFailedRestore?'usedAfterRestoreFailure':'confirmed';
      if (afterFailedRestore) beginTransfer('bluetooth'); // explicit second consent; do not change network/hotspot/internet facts
      else if (state.network==='card'||state.network==='switching') beginRecovery('fallback');
      else beginTransfer('bluetooth'); // explicitly confirmed; unknown network remains visibly unknown
    }
    if (action==='stop') stopBatch();
    if (action==='restore') beginRecovery(state.outcome==='fallback'?'fallback':state.outcome||'stopped');
    if (action==='restored') networkResult('original');
    if (action==='restoreFailed') { state.phase='restoreFailed'; state.restore='failed'; state.internet='unknown'; }
    if (action==='hotspotClosed'&&state.control) state.hotspot='closed';
    if (action==='hotspotCloseFailed') state.hotspot='closeFailed';
    if (action==='closeHotspot') { if (state.control) state.hotspot='closing'; }
    if (action==='manualGuide') state.manualGuide=true;
    if (action==='manualOther') networkResult('other');
    if (action==='checkNetwork') { state.lastNetworkCheck=state.network==='card'?'仍在卡热点，尚未恢复':state.network==='other'||state.network==='original'?'已离开卡热点；互联网未确认':'当前网络未知；请先手动选择网络'; }
    if (action==='checkInternet') { if (['original','other'].includes(state.network)) { state.internet='available'; state.lastNetworkCheck='互联网可达（纯模拟，无探测请求）'; } }
    if (action==='abandon') { beginRecovery('stopped'); state.manualGuide=true; }
    if (action==='controlOff') {
      state.control=false;
      if (['joining','transferring','verifying','writing','interrupted','confirm'].includes(state.phase)) { state.pauseFrom=state.phase; if(state.phase==='writing')state.pendingReview.add(state.current); state.phase='controlLost'; if (state.hotspot!=='closed') state.hotspot='unknown'; }
      else if (!state.locked) state.phase='controlWait';
      if(!['closed','closeFailed'].includes(state.hotspot))state.hotspot='unknown';
    }
    if (action==='controlOn') {
      state.control=true;
      if (state.phase==='controlLost') state.phase=state.pauseFrom==='joining'?'joinFailed':state.pauseFrom==='writing'?'registrationPending':'interrupted';
      else if (state.phase==='controlWait') state.phase='select';
    }
    if (action==='newBatch') {
      state.locked=false; state.batch=[]; state.batchSaved=new Set(); state.current=null; state.channel='none'; state.phase=state.control?'select':'controlWait'; state.fallbackConfirmed=false; state.fallbackContext=null; state.nextTransport=null; state.outcome=null;
      state.selected=new Set(inventory().filter(r=>!state.completed.has(r.id)&&!state.pendingReview.has(r.id)).map(r=>r.id));
    }
    if (action==='selectAll'&&!state.locked) state.selected=new Set(inventory().filter(r=>!state.completed.has(r.id)&&!state.pendingReview.has(r.id)).map(r=>r.id));
    if (action==='clear'&&!state.locked) state.selected.clear();
    if (action==='refresh'&&!state.locked) { state.refreshed=true; state.refreshNote='清单已刷新（合成新增一条）'; if (!state.completed.has('new')) state.selected.add('new'); }
    if (action==='library') state.view='library';
    if (action==='task') state.view='card';
    if (action==='settings') state.view='settings';
    if (action==='play') state.playing=!state.playing;
    if (action==='theme') root.dataset.mode=root.dataset.mode==='dark'?'light':'dark';
    if (action==='reset') { applyScenario('normal'); const u=new URL(location.href); u.searchParams.delete('demo'); history.replaceState(null,'',u); }
  }

  root.dataset.wifiPrototype='card'; root.dataset.mode=query.get('mode')==='dark'?'dark':'light';
  if (query.get('size')==='min') root.dataset.win='min';
  if (embedded) document.body.classList.add('embed');
  applyScenario(Object.hasOwn(scenarioNames,query.get('demo'))?query.get('demo'):'normal');
  document.querySelector('.proto-head h1').textContent='koe · Wi-Fi 快传 A 修订 · Throwaway';
  document.querySelector('.proto-head .meta').textContent='选定设计方向，不是投产验收。所有资料与动作均为模拟；无设备、网络请求或持久化。';
  document.querySelector('.proto-head .back-link').textContent='返回完整旅程'; document.querySelector('.proto-head .back-link').href='user-journey.html';
  document.querySelector('.side-item.on > span:nth-child(2)').textContent='示例录音卡';
  const cardSide=document.querySelector('.side-item.on'); cardSide.setAttribute('role','button'); cardSide.tabIndex=0; cardSide.dataset.wifiAction='task';
  document.querySelectorAll('.col-side a.side-item').forEach(a=>{a.href='#';a.dataset.wifiAction='library';});
  document.querySelector('.col-side .toolico').href='#'; document.querySelector('.col-side .toolico').dataset.wifiAction='settings';
  document.querySelector('.device-card').removeAttribute('role'); // one stable live region owns announcements
  document.querySelector('.col-list').remove(); document.querySelector('.col-detail').remove();
  const workspace=document.createElement('main'); workspace.className='wifi-workspace'; workspace.setAttribute('aria-label','取回录音与本机库（模拟）');
  workspace.innerHTML='<div class="col-bar"><span class="tb-title">示例录音卡</span><span class="tb-sp"></span><button id="wifi-refresh" class="btn btn-sm" type="button" data-wifi-action="refresh">刷新清单</button><a class="btn btn-sm" href="user-journey.html" target="_blank" rel="noopener">完整旅程 ↗</a></div><div class="wifi-global-task"><span id="wifi-global-message"></span><button id="wifi-global-return" class="btn btn-sm" type="button" data-wifi-action="task">回到任务</button><button id="wifi-global-library" class="btn btn-sm" type="button" data-wifi-action="library">查看录音</button><button id="wifi-global-stop" class="btn btn-sm" type="button" data-wifi-action="stop">停止并恢复网络</button></div><div id="wifi-view" class="wifi-view"></div><div id="wifi-live" class="wifi-live" role="status" aria-live="polite" aria-atomic="true"></div>';
  document.querySelector('.split').append(workspace);
  const live=document.querySelector('#wifi-live'); const view=document.querySelector('#wifi-view');
  document.querySelector('.cap').innerHTML='<a href="user-journey.html" class="back-link" target="_blank" rel="noopener">完整用户旅程 ↗</a> · A 为选定方向，B/C 留作历史对比；刷新重置。';
  const design=document.createElement('section'); design.className='wifi-design'; design.hidden=embedded;
  design.innerHTML=`<h2>设计状态（模拟）</h2><div class="wifi-design-controls"><label for="wifi-scenario">场景 <select id="wifi-scenario">${Object.entries(scenarioNames).map(([id,text])=>`<option value="${id}">${text}</option>`).join('')}</select></label><label for="wifi-size">窗口 <select id="wifi-size"><option value="default">1120 × 720</option><option value="min">1020 × 560</option></select></label>${button('theme','切换深浅色')}${button('reset','重置模拟')}</div><div class="wifi-design-controls" id="wifi-fault-tools"></div><p>框外模拟结果按钮不属于产品；不使用真实网络或计时。后台变化不主动移动产品焦点。</p><details><summary>完整相关状态</summary><pre id="wifi-state-json"></pre></details>`;
  document.body.append(design);
  const switcher=document.createElement('div'); switcher.className='wifi-switcher'; switcher.hidden=embedded; switcher.setAttribute('role','group'); switcher.setAttribute('aria-label','A 选定方向及 B/C 历史对比');
  switcher.innerHTML='<button type="button" data-variant-direction="-1" aria-label="上一个方案">←</button><strong id="wifi-variant-label"></strong><button type="button" data-variant-direction="1" aria-label="下一个方案">→</button>'; document.body.append(switcher);
  function faultTools() {
    let actions=button(state.control?'controlOff':'controlOn',state.control?'模拟蓝牙断开（后台事件）':'模拟蓝牙重连（后台事件）');
    if (state.phase==='joining') actions+=button('joinFailed','模拟加入失败');
    if (state.phase==='transferring') actions+=button('interrupt','模拟传输中断')+button('transferDone','模拟后台接收完成');
    if (state.phase==='verifying') actions+=button('validationFailed','模拟校验失败')+button('validated','模拟后台校验通过');
    if (state.phase==='writing') actions+=button('writeFailed','模拟本机写入失败')+button('registrationPending','模拟登记结果未知')+button('committed','模拟后台入库提交');
    if (['closing','unknown','closeFailed'].includes(state.hotspot)) actions+=button('hotspotClosed','模拟确认卡热点关闭',false,!state.control)+button('hotspotCloseFailed','模拟卡热点关闭失败');
    return actions.replaceAll('id="wifi-action-','id="wifi-sim-').replace(/id="wifi-sim-control(Off|On)"/g,'id="wifi-sim-control"');
  }
  function render({user=false,phaseChanged=false,viewChanged=false}={}) {
    const focused=document.activeElement; const focusId=focused?.id;
    view.dataset.variant=variant;
    view.innerHTML=state.view==='library'?renderLibrary():state.view==='record'?renderRecord():state.view==='settings'?renderSettings():({A:renderVariantA,B:renderVariantB,C:renderVariantC})[variant]();
    const [heading,note]=statusMessage();
    const message=`${heading} · 本批入库 ${batchSaved().length}/${batchIds().length} · Mac：${networkNames[state.network]} · 卡热点：${hotspotNames[state.hotspot]} · 互联网：${state.internet==='available'?'可达（模拟）':'未确认可达'}`;
    document.querySelector('#wifi-global-message').textContent=message;
    document.querySelector('#wifi-global-stop').hidden=!activePhases.includes(state.phase);
    document.querySelector('#wifi-refresh').disabled=state.locked;
    const announcement=`${message}。${note}`;
    if (live.textContent!==announcement) live.textContent=announcement;
    cardSide.classList.toggle('on',state.view==='card');
    if(state.view==='card')cardSide.setAttribute('aria-current','page');else cardSide.removeAttribute('aria-current');
    document.querySelector('.col-side a.side-item').classList.toggle('on',['library','record'].includes(state.view));
    const status=state.control?'蓝牙已连接':'蓝牙未连接';
    if (document.querySelector('.device-status').textContent!==status) document.querySelector('.device-status').textContent=status;
    document.querySelector('.device-sub').textContent='发现认证 · 热点控制';
    document.querySelector('.device-card .dot').className=`dot ${state.control?'run':''}`;
    document.querySelectorAll('.col-side a.side-item .n').forEach((el,i)=>{el.textContent=i<2?state.completed.size:0;});
    cardSide.querySelector('.n').textContent=inventory().filter(r=>!state.completed.has(r.id)&&!state.pendingReview.has(r.id)).length;
    cardSide.querySelector('.n').title='卡上尚未取回数（不含待核对文件）';
    document.querySelector('#wifi-variant-label').textContent=`${variant} · ${names[variant]}`;
    document.querySelector('#wifi-scenario').value=state.scenario;
    document.querySelector('#wifi-size').value=root.dataset.win==='min'?'min':'default';
    document.querySelector('#wifi-fault-tools').innerHTML=faultTools();
    document.querySelector('#wifi-state-json').textContent=JSON.stringify({...state,variant,controlRole:'BLE发现/认证/热点控制；文件优先Wi-Fi',selected:[...state.selected],completed:[...state.completed],batchSaved:[...state.batchSaved],attempted:[...state.attempted],received:[...state.received],validated:[...state.validated],pendingReview:[...state.pendingReview],batchCount:batchIds().length,batchMB:total(batchIds()),lastAction,transcription:transcriptionMessage(),requests:'无',storage:'无',appearance:root.dataset.mode,window:root.dataset.win||'default'},null,2);
    if (embedded) return; // no focus movement, dialogs or control overlays in map frames
    if (user && state.view==='card' && state.phase==='fallbackConfirm') document.querySelector('#wifi-action-cancelFallback')?.focus({preventScroll:true});
    else if (user && state.view==='card' && state.phase==='confirm') document.querySelector('#wifi-phase-title')?.focus({preventScroll:true});
    else if (user && (phaseChanged||viewChanged)) document.querySelector('#wifi-phase-title')?.focus({preventScroll:true});
    else if (focusId && document.activeElement!==focused) document.getElementById(focusId)?.focus({preventScroll:true});
  }
  function dispatchAction(action,user=true) {
    const before=state.phase, oldView=state.view; act(action); render({user,phaseChanged:before!==state.phase,viewChanged:oldView!==state.view});
  }
  function switchVariant(direction) {
    if(embedded)return; variant=variants[(variants.indexOf(variant)+direction+3)%3]; const url=new URL(location.href); url.searchParams.set('variant',variant); history.replaceState(null,'',url); lastAction='切换历史对比，不改变任务'; render();
  }
  document.addEventListener('click',e=>{
    const record=e.target.closest('[data-open-record],[data-review-record]');
    if(record) { if(record.disabled)return; const before=state.view; if(record.dataset.openRecord){state.recordId=record.dataset.openRecord;state.view='record';} else {state.current=record.dataset.reviewRecord;state.batch=[state.current];state.batchSaved=new Set();state.locked=true;state.phase='registrationPending';state.view='card';} render({user:true,viewChanged:before!==state.view}); return; }
    const target=e.target.closest('[data-wifi-action],[data-variant-direction],[data-queue-filter]'); if(!target||target.disabled)return;
    e.preventDefault();
    if(target.dataset.variantDirection) switchVariant(Number(target.dataset.variantDirection));
    else if(target.dataset.queueFilter){state.queueFilter=target.dataset.queueFilter;render();}
    else dispatchAction(target.dataset.wifiAction,!target.closest('.wifi-design'));
  });
  document.addEventListener('change',e=>{
    if(e.target.dataset.record&&!state.locked){ const id=e.target.dataset.record; if(e.target.checked)state.selected.add(id);else state.selected.delete(id);render(); }
    if(e.target.id==='wifi-scenario'){applyScenario(e.target.value);lastAction='载入合成情境';render();}
    if(e.target.id==='wifi-size'){root.dataset.win=e.target.value;render();}
    if(e.target.id==='wifi-transcription'){state.autoTranscription=e.target.value;render();}
    if(e.target.id==='wifi-network-consent'){state.networkConsent=e.target.checked;render();}
  });
  document.addEventListener('keydown',e=>{
    if(embedded)return;
    if(e.key==='Escape'&&['confirm','fallbackConfirm'].includes(state.phase)&&state.view==='card'&&!e.target.closest('.wifi-design')){e.preventDefault();dispatchAction(state.phase==='confirm'?'refuse':'cancelFallback');return;}
    if((e.metaKey||e.ctrlKey)&&e.key.toLowerCase()==='r'){e.preventDefault();if(!state.locked)dispatchAction('refresh');else {lastAction='本批锁定，结束后才能刷新清单';render();}return;}
    if(e.target===cardSide&&['Enter',' '].includes(e.key)){e.preventDefault();dispatchAction('task');return;}
    const focused=document.activeElement;
    if(e.metaKey||e.ctrlKey||e.altKey||e.shiftKey||focused?.matches('input,textarea,select')||focused?.isContentEditable)return;
    if(['ArrowLeft','ArrowRight'].includes(e.key)){e.preventDefault();switchVariant(e.key==='ArrowLeft'?-1:1);}
  });
  const url=new URL(location.href);url.searchParams.set('variant',variant);history.replaceState(null,'',url);render();
})();

// 自包含的场景链接使每张预览和新标签页都有相同起点。只使用固定演示数据。
(() => {
  // Throwaway Wi-Fi opt-in: skip ALL legacy initialization/storage; normal route is unchanged.
  if (new URLSearchParams(location.search).get('prototype') === 'wifi') return;
  const query = new URLSearchParams(location.search);
  const scene = query.get('scene') || 'daily';
  const carried = window.koeDemoState;
  const daily = carried?.daily ?? (scene === 'space' || scene === 'daily' || query.get('daily') === '1');
  const $ = selector => document.querySelector(selector);
  const list = $('.list-scroll');
  const panel = $('.panel');
  const device = 'Get-3A7F2C';
  const refresh = $('.col-list .toolico');
  const items = [
    { id: 'client', name: '客户访谈', time: '1:02:33', mb: 11.8 },
    { id: 'review', name: '需求评审（重录）', time: '41:08', mb: 7.8 },
    { id: 'call', name: '电话沟通', time: '06:12', mb: 1.2 }
  ];
  const done = query.get('done') ?? (daily ? 'client' : '');
  const local = items.filter(r => done === 'all' || done.split(',').includes(r.id));
  const pending = items.filter(r => !local.includes(r));
  const current = pending.find(r => r.id === query.get('record')) || pending[0];
  const count = carried?.recordings ? carried.recordings.length : (daily ? 6 : 0) + local.length;
  document.querySelector('.col-detail .col-bar a').href = 'settings.html?scene=card' + '&daily=' + (daily ? '1' : '0') + '&done=' + done;

  const context = '&done=' + local.map(r => r.id).join(',') +
    (daily ? '&daily=1' : '');
  const library = daily ? 'library.html?scene=library' + context : local.length
    ? 'detail.html?scene=ready&record=' + local[0].id + context
    : 'empty.html';
  const batch = query.get('batch') === '1';
  const auto = query.get('auto') === '1';
  const sideLinks = document.querySelectorAll('a.side-item');
  sideLinks.forEach((link, i) => {
    link.hidden = !daily && i === 2;
    link.href = library + (count && i ? '&filter=' + (i === 1 ? 'none' : 'err') : '');
    link.querySelector('.n').textContent = (carried?.recordings ? [count, carried.recordings.filter(r => ['none','queued'].includes(r.state)).length, carried.recordings.filter(r => r.state === 'err').length] : [count, daily ? 2 : count, daily ? 1 : 0])[i];
  });
  function status(label, note, color) {
    $('.device-status').textContent = label;
    $('.device-sub').textContent = note;
    $('.device-card .dot').className = 'dot ' + color;
  }
  function button(href, label, primary = false) {
    return `<a class="btn${primary ? ' pri' : ''}" href="${href}">${label}</a>`;
  }
  const icon = $('.side-item.on svg').outerHTML;
  const badge = `<span class="badge badge-detail">${icon}</span>`;
  const kv = (name, value) => `<div class="kv"><span class="kv-k">${name}</span><span class="kv-v tnum">${value}</span></div>`;
  const unverified = scene === 'firmware' || query.get('unverified') === '1';
  const card = name => name === 'list' && query.get('memory') === '1'
    ? 'card.html?prototype=wifi&variant=A&demo=normal&memory=1'
    : 'card.html?scene=' + name + (unverified ? '&unverified=1' : '');
  const warning = (text, action, type = 'warn') =>
    `<div class="banner ${type}"><span class="banner-text">${text}</span>${action}</div>`;

  // 只有完成身份验证后才展示电量、容量和清单。
  const discovery = {
    scan: ['正在扫描附近的录音卡', '请关闭「得到」App，让录音卡的白灯保持闪烁。', '查看扫描结果', 'found'],
    bluetooth: ['蓝牙已关闭', '打开蓝牙后，返回 koe 继续扫描。', '打开设置', 'enable'],
    permission: ['需要蓝牙权限', '在系统设置中允许 koe 连接录音卡。', '打开设置', 'allow'],
    enable: ['系统设置 · 蓝牙', '演示开启蓝牙并返回，本机设置不会改变。', '开启蓝牙并返回', 'scan'],
    allow: ['系统设置 · 隐私与安全性', '演示为 koe 授予蓝牙权限，本机设置不会改变。', '允许并返回', 'scan'],
    missing: ['没找到录音卡', '请关闭「得到」App，等卡上白灯闪烁后再试。', '重新扫描', 'scan'],
    found: ['发现 1 张录音卡', '请核对设备名称，只连接自己的录音卡。', '选择并连接', 'key'],
    firmware: ['固件尚未验证', '这个固件版本尚未验证，可能无法下载。', '仍然尝试', 'key'],
    key: ['输入录音卡密钥', '密钥与录音卡一一对应。请将密钥和设备编号另存到密码管理器。'],
    rejected: ['无法验证录音卡', '密钥与这张卡不匹配。', '修改密钥']
  };
  if (Object.hasOwn(discovery, scene)) {
    const [title, note, action, target] = discovery[scene];
    const known = ['found', 'firmware', 'key', 'rejected'].includes(scene);
    const scanning = scene === 'scan';
    const rejected = scene === 'rejected';
    const next = rejected ? 'settings.html?scene=repair' : card(target || 'found');
    const deviceName = known ? device : '未连接';
    $('.side-item.on span:nth-child(2)').textContent = deviceName;
    $('.side-item.on .n').hidden = true;
    $('.col-list .tb-title').textContent = '附近的录音卡';
    $('.col-detail .tb-title').textContent = '连接录音卡';
    $('.col-detail .col-bar a').hidden = true;
    refresh.hidden = true;
    status(known ? device : '未连接录音卡', title, scanning ? 'run' : rejected ? 'err' : 'off');
    list.innerHTML = known
      ? `<div class="group-head">附近设备（1）</div>
         <a class="row on" href="${scene === 'found' || scene === 'firmware' ? next : card('found')}">${badge}
         <span class="row-body"><span class="row-title">${device}</span>
         <span class="row-meta">${scene === 'found' ? '可连接' : title}</span></span></a>`
      : `<div class="empty">${scanning ? '<span class="ring"></span>' : icon}<p>${scanning ? '正在扫描…' : '暂无可用设备'}</p></div>`;
    const keyForm = `<div class="demo-key">
      <label for="sample-key">${device} 密钥</label>
      <input id="sample-key" readonly aria-describedby="key-help" placeholder="仅限示例密钥">
      <p id="key-help">请勿输入真实密钥。演示不会保存任何凭证。</p>
      <div class="card-actions"><button id="fill-key" class="btn">填入示例密钥</button>
      <button id="validate-key" class="btn pri" disabled>验证并连接</button></div>
    </div>`;
    panel.classList.add('connection');
    panel.innerHTML = `<section class="card">
      <div class="card-head">${scanning ? '<span class="ring ring-lg"></span>' : badge}
        <div><h2 class="card-title">${title}</h2><p>${known ? device : '蓝牙连接'}</p></div>
      </div>
      ${rejected ? warning(note, button(next, action), 'err') : `<p>${note}</p>`}
      ${scene === 'key' ? keyForm : ''}
      <div class="card-actions">${button(scene === 'key' ? card('found') : 'empty.html', '取消')}
        ${target ? button(next, action, true) : ''}
      </div>
    </section>`;
    if (scene === 'key') {
      $('#fill-key').onclick = () => {
        $('#sample-key').value = '•••• •••• •••• •••• •••• •••• •••• ••••';
        $('#validate-key').disabled = false;
        $('#validate-key').focus();
      };
      $('#validate-key').onclick = () => location.href = window.koeLink(card('list'));
    }
    return;
  }

  function route(next, record = current, all = batch) {
    const params = new URLSearchParams({ scene: next });
    if (daily) params.set('daily', '1');
    if (unverified) params.set('unverified', '1');
    if (local.length || daily) params.set('done', local.map(r => r.id).join(','));
    if (record && record.id !== 'client') params.set('record', record.id);
    if (all) params.set('batch', '1');
    if (auto) params.set('auto', '1');
    return 'card.html?' + params;
  }
  const downloading = scene === 'download';
  const verifying = scene === 'verify';
  const interrupted = scene === 'interrupted';
  const locked = !!current && (downloading || verifying || interrupted || ['space', 'cancelled'].includes(scene));
  const totalMB = pending.reduce((sum, r) => sum + r.mb, 0);
  const ticket = batch ? pending : pending.length ? [current] : [];
  const openDetail = id => 'detail.html?scene=' + (auto ? 'transcribing' : 'ready') +
    (id === 'client' ? '' : '&record=' + id) + context;
  const labels = {
    verify: '校验中', download: '下载中', interrupted: '下载中断',
    space: '空间不足', cancelled: '已取消下载'
  };
  const title = Object.hasOwn(labels, scene) ? labels[scene] : '已连接';
  status(title, locked && current ? current.name : '电量 90% · 待下载 ' + pending.length + ' 条',
    interrupted || scene === 'space' ? 'err' : downloading || verifying ? 'run' : 'ok');
  $('.side-item.on .n').textContent = pending.length;
  refresh.disabled = locked;
  document.addEventListener('keydown', e => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'r' && !refresh.disabled) {
      e.preventDefault();
      refresh.click();
    }
  });
  const allButton = $('#batch');
  allButton.hidden = locked || pending.length < 2;
  allButton.href = route('download', pending[0], true);

  const waveform = sideLinks[0].querySelector('svg').outerHTML;
  function row(r, completed) {
    const selected = !completed && r === current;
    const label = completed ? '已下载' : locked && ticket.includes(r) ? (selected || !downloading ? title : '排队中') : r.time;
    const link = completed
      ? 'detail.html?scene=' + 'play' + '&record=' + r.id + context
      : route('list', r, false);
    const elem = locked ? 'div' : 'a';
    const marker = completed ? '✓' : !locked ? '›' :
      selected && (downloading || verifying) ? '<span class="ring"></span>' : '';
    return `<${elem} class="row${selected ? ' on' : ''}" ${locked ? '' : `href="${link}"`}>
      <span class="badge">${waveform}</span>
      <span class="row-body"><span class="row-title">${r.name}</span>
        <span class="row-meta tnum${selected && locked ? interrupted || scene === 'space' ? ' is-err' : scene === 'cancelled' ? '' : ' is-run' : ''}">${label} · ${r.mb.toFixed(1)} MB</span>
      </span><span class="st ${completed ? 'ok' : 'none'}" aria-hidden="true">${marker}</span>
    </${elem}>`;
  }
  function group(label, records, complete = false) {
    if (!records.length) return '';
    return `<div class="group-head">${label}（${records.length}）</div>` +
      records.map(r => row(r, complete)).join('');
  }
  list.innerHTML = (locked && current ? group(batch ? '下载队列' : title, ticket) : '') +
    group('待下载', locked ? pending.filter(r => !ticket.includes(r)) : pending) +
    group('已下载到本机', local, true);

  function taskContent() {
    if (!current) return button(library, '回到录音库', true);
    const cancel = button(route('cancelled'), batch ? '取消全部下载' : '取消下载');
    const retry = button(route('download'), '重新下载', true);
    if (interrupted || scene === 'cancelled') {
      return warning(interrupted ? '连接断开，这条录音没有下载完整。' : '已取消下载，未保留残缺录音。',
        retry, interrupted ? 'err' : 'info') +
        `<div class="card-actions">${button(route('list', current, false), '返回清单')}</div>`;
    }
    if (scene === 'space') {
      return warning('本机空间不足，还需要 8 MB。', button('library.html?scene=manage', '管理录音'), 'err');
    }
    if (downloading || verifying) {
      const size = ticket.reduce((sum, r) => sum + r.mb, 0);
      const received = verifying ? size : current.mb * .62;
      const progress = Math.round(received / size * 100);
      const next = verifying ? openDetail(batch ? 'all' : current.id) : route('verify');
      return `<p>${verifying ? '正在检查录音完整性，校验通过后才加入本机录音库。' :
        '正在下载 · 预计剩余约 ' + Math.ceil((size - received) / 1.5) + ' 分钟'}</p>
        <progress class="prog" value="${progress}" max="100" aria-label="已接收 ${progress}%"></progress>
        <div class="dl-meta tnum"><span>${received.toFixed(1)} / ${size.toFixed(1)} MB</span><span>${progress}%</span></div>
        <div class="card-actions">${cancel}${button(next, verifying ? '演示校验通过' : '演示下载完成', true)}</div>`;
    }
    return `<div class="kv"><span class="kv-k">下载完成后自动在本机转录</span>
      <button id="auto" class="switch" role="switch" aria-label="下载完成后自动在本机转录" aria-checked="${auto}"></button>
      </div><div class="card-actions">${button(route('download', current, false), '下载到本机', true)}</div>`;
  }
  panel.innerHTML = `<div class="detail-id">${badge}
    <div class="detail-id-text"><h2>${device}</h2><div class="detail-sub">
      <span class="dot ${interrupted ? 'err' : 'ok'}"></span>
      ${interrupted ? '连接断开' : '已连接 · 电量 90%'} · 未下载 ${pending.length} 条
    </div></div></div>
    <section class="card task"><div class="card-head">
      <h3 class="card-title">${batch && locked ? '全部下载 · ' + pending.length + ' 条' : current?.name || '本机已有全部录音'}</h3>
      <span class="tnum">${current && !(batch && locked) ? current.time + ' · ' + current.mb.toFixed(1) + ' MB' : ''}</span>
    </div>${taskContent()}</section>
    <section class="card"><h3 class="card-title">设备信息</h3>
      ${kv('录音卡剩余空间', '1.2 GB / 4.0 GB')}
      ${kv('固件版本', unverified ? '尚未验证' : '0.2.5 · 已验证')}
      ${kv('尚未入库', pending.length + ' 条 · ' + totalMB.toFixed(1) + ' MB')}
    </section>
    <p class="panel-foot">下载前会校准录音卡时间。下载不会删除卡上的录音。</p>`;

  // 选择不同录音时保留本次的转录偏好，不改变系统或浏览器设置。
  $('#auto')?.addEventListener('click', () => {
    const enabled = $('#auto').getAttribute('aria-checked') !== 'true';
    document.querySelectorAll('a[href^="card.html?"]').forEach(link => {
      const url = new URL(link.href);
      if (enabled) url.searchParams.set('auto', '1');
      else url.searchParams.delete('auto');
      link.setAttribute('href', 'card.html' + url.search);
    });
  });
})();

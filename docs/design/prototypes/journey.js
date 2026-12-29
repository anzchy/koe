// 地图与原型使用同一组场景地址。缩略图取固定状态，不沿用上次的窗口尺寸。
(() => {
  // Throwaway Wi-Fi opt-in: skip ALL legacy initialization/storage; normal route is unchanged.
  if (new URLSearchParams(location.search).get('prototype') === 'wifi') return;
  const main = document.querySelector('main');
  const nav = document.querySelector('nav');
  const links = [...nav.querySelectorAll('a')];
  const section = (id, letter, title, description) => {
    const node = document.createElement('section');
    node.id = id;
    node.innerHTML = '<div class="section-title"><span>' + letter + '</span><div><h2>' +
      title + '</h2><p>' + description + '</p></div></div><div class="jm-panel"></div>';
    main.append(node);
    return node.lastElementChild;
  };

  const resize = new ResizeObserver(entries => {
    for (const {target,contentRect: box} of entries) {
      const frame = target.firstElementChild;
      const scale = Math.min(box.width / frame.width, box.height / frame.height);
      frame.style.transform = 'scale(' + scale + ')';
      frame.style.left = (box.width - frame.width * scale) / 2 + 'px';
    }
  });
  function step([page, scene, title, note], number) {
    const link = document.createElement('a');
    link.className = 'step';
    link.href = page + '.html' + (scene ? '?scene=' + scene : '');
    link.innerHTML = '<div class="preview"></div><div class="caption"><span>' +
      number + '</span><strong>' + title + '</strong></div><small>' + note + '</small>';
    const frame = document.createElement('iframe');
    frame.loading = 'lazy';
    frame.tabIndex = -1;
    frame.setAttribute('aria-hidden','true');
    frame.setAttribute('scrolling','no');
    frame.title = title;
    frame.width = page === 'settings' ? 600 : page === 'states' ? 640 : 1120;
    frame.height = page === 'settings' ? 560 : page === 'states' ? 1160 : 720;
    link.firstElementChild.append(frame);
    resize.observe(link.firstElementChild);
    return link;
  }
  function lane(panel, name, description, items, offset = 0) {
    if (name) panel.insertAdjacentHTML('beforeend',
      '<div class="lane"><h3>' + name + '</h3><p>' + description + '</p></div>');
    const flow = document.createElement('div');
    flow.className = 'flow';
    if (name) flow.style.setProperty('--columns',items.length);
    items.forEach((entry,i) => flow.append(step(entry, String(offset + i + 1).padStart(2,'0'))));
    panel.append(flow);
  }

  const first = section('jA','A','首次使用','从空库到第一份转录稿。全程跟随「客户访谈」，校验完成后本机录音从 0 条变为 1 条。');
  lane(first, '连接录音卡','先关闭「得到」App，等录音卡白灯闪烁。',[
    ['empty','','打开空库','点击「连接录音卡」'],
    ['card','scan','扫描附近设备','查看扫描结果'],
    ['card','found','选择自己的录音卡','核对设备名并连接'],
    ['card','key','验证密钥','填入示例密钥并验证'],
    ['card','list','查看卡上清单','选择「客户访谈」下载']
  ]);
  lane(first, '取回录音，开始阅读','默认手动转录。若已勾选下载后自动转录，校验通过后直接进入本机转录。',[
    ['card','download','下载到本机','查看已传大小和剩余时间'],
    ['card','verify','检查完整性','校验通过才会进入录音库'],
    ['detail','ready','先听或转录','录音已可播放，选择本机转录'],
    ['detail','transcribing','本机转录','录音留在这台 Mac 上'],
    ['detail','read','阅读与回听','点时间戳，定位到对应段落']
  ],5);

  const daily = section('jB','B','日常浏览与导出','在已有录音的 Mac 上，找到一条访谈，核对原声并带走整理后的文字。');
  lane(daily,'查找与编辑','在正文中选一段修改，保留原文。',[
    ['library','library','浏览录音库','按日期或转录状态查找'],
    ['library','search','搜索客户访谈','⌘F 查标题和当前稿正文'],
    ['detail','listen','定位原声','点时间跳播，空格暂停'],
    ['detail','edit','编辑段落','修改文字并保存，或取消修改']
  ]);
  lane(daily,'导出当前稿','导出后仍保留本机副本。删除是独立操作。',[
    ['detail','play','检查编辑内容','可以恢复原文，或按 ⌘E 导出'],
    ['detail','export','选择格式和位置','TXT 纯文本或 Markdown'],
    ['detail','saved','查看导出结果','核对保存的名称与位置'],
    ['detail','finder','在访达中查看','预览 Markdown 内容']
  ],4);
  const recovery = section('jC','C','异常恢复','每一项都是独立入口。点开故障，在原任务中操作，确认恢复后能继续。');
  recovery.className = 'branches';
  const branches = [
    ['蓝牙已关闭','打开设置 → 开启蓝牙并返回','继续扫描附近的录音卡','card','bluetooth'],
    ['没有蓝牙权限','打开设置 → 允许访问','回到扫描页，无需重启','card','permission'],
    ['没找到录音卡','关闭占用连接的 App → 重新扫描','重新选择自己的设备','card','missing'],
    ['固件尚未验证','了解风险 → 仍然尝试','继续验证录音卡，或取消连接','card','firmware'],
    ['密钥不匹配','修改密钥 → 验证并重连','回到这张卡的录音清单','card','rejected'],
    ['下载中断','重新下载 → 校验完整性','同一条录音只入库一次','card','interrupted'],
    ['本机空间不足','管理录音 → 腾出空间后重试','继续下载原来的录音','card','space'],
    ['尚未配置转录','设置转录 → 选择可用方式','回到当前录音开始转录','settings','transcription'],
    ['缺少中文模型','下载模型 → 本机转录','无需改为云端服务','library','model'],
    ['整条转录失败','查看原因 → 重新转录','保留录音，可先回听','library','failed'],
    ['部分段落失败','只重试失败段落','保留已成功的段落','library','partial'],
    ['误点删除','取消删除 → 返回录音库','保留本机副本和转录稿','library','delete']
  ];
  for (const [name,action,result,page,scene] of branches) {
    const a = document.createElement('a');
    a.className = 'jm-panel branch';
    a.href = page + '.html?scene=' + scene;
    a.innerHTML = '<b>' + name + '</b><span>' + action + '</span><small>' + result + '</small>';
    recovery.append(a);
  }

  const cloud = section('jD','D','云端重转','可选路径。在「客户访谈」的更多菜单中选择重新转录。首次上传或域名变化时，先确认录音去向。');
  lane(cloud,'重新转录','以下以 Gemini 为例，也可以选择 OpenAI 兼容服务。取消上传会保留原稿。',[
    ['settings','engine','选择转录方式','本机转录无需上传'],
    ['settings','config','配置并测试','核对服务、模型和接口地址'],
    ['settings','confirm','确认上传','检查目标域名，可取消或修改'],
    ['detail','cloud-progress','查看重转进度','保留之前的本机转录稿'],
    ['detail','versions','查看新版本','切换版本，核对原稿与新稿']
  ]);

  const screens = section('screens','↗','界面索引','直接打开一个独立的原型页面。设置窗口和多任务示例也可以从这里查看。');
  lane(screens,'','',[
    ['empty','','空库','首次打开'],
    ['card','','录音卡','查看设备状态和待下载项'],
    ['library','','录音库','筛选、搜索、播放'],
    ['detail','','录音详情','阅读、编辑和导出'],
    ['settings','','设置','通用、转录、录音卡、关于'],
    ['progress','','多任务进行中','同时下载和转录不同的录音'],
    ['states','','异常与确认','横幅、重试和删除确认']
  ]);

  const buttons = [...document.querySelectorAll('.modes button')];
  function setMode(mode) {
    document.documentElement.dataset.mode = mode;
    buttons.forEach(b => b.setAttribute('aria-pressed', String(b.dataset.mode === mode)));
    document.querySelectorAll('main a, .start').forEach(link => {
      const url = new URL(link.href);
      url.searchParams.set('mode', mode);
      link.href = url.href;
      link.target = '_blank';
      link.rel = 'noopener';
      const frame = link.querySelector('iframe');
      if (frame) {
        url.searchParams.set('embed','1');
        frame.src = url.href;
      }
    });
    try { localStorage.setItem('koe-jm-mode',mode); } catch {}
  }
  buttons.forEach(b => b.onclick = () => setMode(b.dataset.mode));
  document.addEventListener('keydown', e => {
    if (e.key.toLowerCase() === 'd' && !(e.metaKey || e.ctrlKey || e.altKey))
      setMode(document.documentElement.dataset.mode === 'light' ? 'dark' : 'light');
  });
  let mode = new URLSearchParams(location.search).get('mode');
  try { mode ||= localStorage.getItem('koe-jm-mode'); } catch {}
  setMode(mode === 'dark' || (!mode && matchMedia('(prefers-color-scheme: dark)').matches) ? 'dark' : 'light');

  function activate() {
    const atEnd = window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 2;
    const current = atEnd ? links.at(-1) : links.filter(link => document.querySelector(link.hash).getBoundingClientRect().top <= nav.offsetHeight + 20).pop() || links[0];
    for (const link of links) {
      if (link === current) link.setAttribute('aria-current','location');
      else link.removeAttribute('aria-current');
    }
  }
  new ResizeObserver(() => {
    document.documentElement.style.setProperty('--nav-offset',(nav.offsetHeight + 14) + 'px');
    activate();
  }).observe(nav);
  document.addEventListener('scroll',activate,{passive:true});
})();

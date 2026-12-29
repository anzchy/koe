// 地图与原型使用同一组场景地址。缩略图取固定状态，不沿用上次的窗口尺寸。
(() => {
  // Full canonical journey, including Wi-Fi A; query variants only select historical comparison.
  // No persistence, including embedded historical screens.
  const params = new URLSearchParams(location.search);
  const variant = ['A','B','C'].includes(params.get('variant')) ? params.get('variant') : 'A';
  function sceneURL(page, scene) {
    const url = new URL(page + '.html', location.href);
    if (scene?.startsWith('wifi:')) {
      url.searchParams.set('prototype','wifi'); url.searchParams.set('variant',variant); url.searchParams.set('demo',scene.slice(5));
    } else if (scene) url.searchParams.set('scene',scene);
    url.searchParams.set('memory','1');
    return url.href;
  }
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
    link.href = sceneURL(page, scene);
    link.target = '_blank'; link.rel = 'noopener';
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

  main.insertAdjacentHTML('afterbegin', `<aside class="journey-wifi-note"><b>Wi-Fi 快传 A 为选定设计方向 · Throwaway，非投产验收</b><p>完整保留首次连接、回听、转录、编辑、导出、云端重转与异常路径。当前取回布局：${variant}。<a href="user-journey.html">canonical A</a> · <a href="user-journey.html?prototype=wifi&variant=B">B 历史对比</a> · <a href="user-journey.html?prototype=wifi&variant=C">C 历史对比</a></p></aside>`);
  const first = section('jA','A','首次使用','从蓝牙发现/认证到 Wi-Fi 取回、校验入库，再回到回听与转录主线。各页均为独立合成示例，不是实际传输。');
  lane(first, '连接录音卡','先关闭「得到」App，等录音卡白灯闪烁。',[
    ['empty','','打开空库','点击「连接录音卡」'],
    ['card','scan','扫描附近设备','查看扫描结果'],
    ['card','found','选择自己的录音卡','核对设备名并连接'],
    ['card','key','验证密钥','填入示例密钥并验证'],
    ['card','wifi:normal','查看卡上清单','A：默认选未入库项，确认条数与合成总大小']
  ]);
  lane(first, 'Wi-Fi 快传 · 每批确认切网','蓝牙仍负责发现、认证、热点开关；文件走 Wi-Fi。拒绝不改变首次网络，备用需明确确认。',[
    ['card','wifi:confirm','确认本批切网','当前网络 → 卡热点；通话、远程连接、云同步可能中断'],
    ['card','wifi:transferring','取回本批录音','本批锁定，可停止并恢复网络；已入库项保留'],
    ['card','wifi:verifying','接收完成，仍需校验','不是入库成功，可中止且保留接收件待核对']
  ],5);
  lane(first, '提交后自动恢复网络','只有校验与库提交成功才计入库；批次结束/停止后自动尝试网络恢复，结果不保证。',[
    ['card','wifi:writing','写入与登记','本机失败不归咎 Wi-Fi；结果未知先核对'],
    ['card','wifi:restoring','自动尝试恢复','Mac 恢复和卡热点关闭分别确认；离开热点不等于能上网'],
    ['card','wifi:library','查看已保存录音','真实可点击的内存库与回任务入口，切视图不取消任务']
  ],8);
  lane(first, '回听、转录与阅读','以下沿用既有独立演示。默认手动转录；自动转录和云端上传须独立设置/同意，网络任务等待互联网确认。',[
    ['detail','ready','先听或转录','录音已可播放，选择本机转录'],
    ['detail','transcribing','本机转录','独立转录设置；不是 Wi-Fi 传输授权的一部分'],
    ['detail','read','阅读与回听','点时间戳，定位到对应段落']
  ],11);

  const daily = section('jB','B','日常浏览与导出','在已有录音的 Mac 上，找到一条访谈，核对原声并带走整理后的文字。');
  lane(daily,'日常新增录音','原库与本批计数分开；刷新合成清单，完成本批后再选，不在传输中追加。',[
    ['card','wifi:daily','刷新与选择新录音','全选未入库或清空；已完成历史不重传'],
    ['card','wifi:interrupted','部分完成后处理剩余','停止恢复网络，或明确确认蓝牙备用；中断项从零'],
    ['card','wifi:library','边传输边查看已保存','全局任务条保留状态，可回到当前任务']
  ]);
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
    ['Wi-Fi 中断 / 部分完成','重试 Wi-Fi、明确蓝牙备用或停止恢复','已入库项保留；未完成项从零','card','wifi:interrupted'],
    ['本机写入失败','保留完整文件，修复本机条件后补登记','不反复重连 Wi-Fi，不假报入库','card','wifi:writeFailed'],
    ['主动停止 / 中止校验','停止后自动进入恢复阶段','本条不计入库；已入库项保留','card','wifi:stopped'],
    ['途中蓝牙断开','保守暂停；不等蓝牙先恢复 Mac 网络','热点未确认关闭不称已关闭','card','wifi:controlLost'],
    ['加入时控制断开','尚未开始接收，重新核对加入结果','不是首次未连接或已传输中断','card','wifi:controlLostJoining'],
    ['加入卡热点失败','Wi-Fi 重试、确认备用或停止恢复','不自动转蓝牙','card','wifi:joinFailedAway'],
    ['卡热点上取消重试','取消后进入 Mac 恢复，而非谎称已在原网络','当前网络与动作一致','card','wifi:retryConfirm'],
    ['原网络恢复失败','手动设置指引、重新检查、先查看录音','已入库结果不回退','card','wifi:restoreFailed'],
    ['手动连接另一网络','接受另一可用网络；单独核对互联网','离开卡热点不等于互联网可达','card','wifi:manualNetwork'],
    ['Mac 已恢复但卡热点关不掉','重连蓝牙再关热点；保留独立提醒','不能假称热点已关闭','card','wifi:hotspotCloseFailed'],
    ['完整性校验失败','保留接收件并重新核验，或停止恢复','未通过校验不入库','card','wifi:validationFailed'],
    ['库登记待核对','完整文件保留；核对已提交或补登记','未知结果不当成功也不重传','card','wifi:registrationPending'],
    ['尚未配置转录','设置转录 → 选择可用方式','回到当前录音开始转录','settings','transcription'],
    ['缺少中文模型','下载模型 → 本机转录','无需改为云端服务','library','model'],
    ['整条转录失败','查看原因 → 重新转录','保留录音，可先回听','library','failed'],
    ['部分段落失败','只重试失败段落','保留已成功的段落','library','partial'],
    ['误点删除','取消删除 → 返回录音库','保留本机副本和转录稿','library','delete']
  ];
  for (const [name,action,result,page,scene] of branches) {
    const a = document.createElement('a');
    a.className = 'jm-panel branch';
    a.href = sceneURL(page, scene); a.target = '_blank'; a.rel = 'noopener';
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
    ['card','wifi:normal','录音卡 · Wi-Fi 快传 A','选定方向，非投产验收'],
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
      url.searchParams.set('memory','1');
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
    // Theme is deliberately memory-only.
  }
  buttons.forEach(b => b.onclick = () => setMode(b.dataset.mode));
  document.addEventListener('keydown', e => {
    if (e.target.matches('input, textarea, select') || e.target.isContentEditable) return;
    if (e.key.toLowerCase() === 'd' && !(e.metaKey || e.ctrlKey || e.altKey))
      setMode(document.documentElement.dataset.mode === 'light' ? 'dark' : 'light');
  });
  let mode = new URLSearchParams(location.search).get('mode');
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

// 本页只模拟转录配置，不接收密钥、不发请求，也不保存用户输入。
document.addEventListener('DOMContentLoaded', () => {
  const byId = id => document.getElementById(id);
  const params = new URLSearchParams(location.search);
  const scene = params.get('scene');
  const initial = scene === 'transcription' || params.get('initial') === '1';
  const isJob = ['engine', 'config', 'confirm', 'transcription'].includes(scene);
  // The same demo IDs as library.js. Only these IDs may be passed to the next page.
  const recordings = {
    client: ['客户访谈', '1:02:33', '11.8'],
    review: ['需求评审（重录）', '41:08', '7.8'],
    call: ['电话沟通', '06:12', '1.2'],
    weekly: ['产品周会', '48:12', '9.1'],
    design: ['和设计师过稿', '22:40', '4.3'],
    memo: ['12月22日 09:15 的录音', '08:19', '1.6'],
    failed: ['需求评审', '36:50', '7.0'],
    one: ['一对一', '18:02', '3.4'],
    quarter: ['季度复盘', '1:41:20', '19.2']
  };
  const id = params.get('record') || 'client';
  const listed = Object.hasOwn(recordings, id);
  const recordParam = listed ? '&record=' + id + (params.get('single') === '1' || scene === 'transcription' && !window.koeDemoState ? '&single=1' : '') : '';
  let [title, duration, size] = listed ? recordings[id] : recordings.client;
  try { title = window.koeDemoState?.recordings?.find(r => r.id === id)?.title || title; } catch {}
  const engine = byId('engine-sel');
  const model = byId('model');
  const address = byId('base-url');
  const test = byId('test-service');
  const result = byId('test-result');
  const destination = byId('destination');
  const proceed = byId('continue');
  const upload = byId('upload');
  const automatic = byId('automatic').querySelector('button');
  const costNote = result.textContent;
  const localHint = byId('engine-hint').textContent;
  const providers = {
    gemini: {
      name: 'Gemini', url: 'https://generativelanguage.googleapis.com',
      models: ['Gemini Transcribe 1']
    },
    openai: {
      name: 'OpenAI 兼容', url: 'https://api.openai.com/v1',
      models: ['gpt-4o-transcribe', 'gpt-4o-mini-transcribe']
    }
  };

  // Show the parsed host, never a substring supplied as part of a path.
  function targetHost() {
    try {
      const url = new URL(address.value.trim() || providers[engine.value].url);
      if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) return '';
      return url.host;
    } catch {
      return '';
    }
  }

  function updateDestination() {
    const host = targetHost();
    test.disabled = proceed.disabled = !host;
    address.setAttribute('aria-invalid', String(!host));
    result.classList.remove('valid');
    result.textContent = costNote;
    destination.classList.toggle('err', !host);
    destination.classList.toggle('info', !!host);
    destination.textContent = host
      ? '录音将上传到 ' + host + '。首次上传或更换域名时需确认。'
      : '请填写有效的 HTTPS 地址，不要包含密钥、查询参数或片段。';
  }

  function selectEngine() {
    const service = providers[engine.value];
    byId('service').hidden = destination.hidden = !service;
    byId('wifi').hidden = !service || isJob || automatic.getAttribute('aria-checked') !== 'true';
    byId('engine-hint').textContent = service ? '此方式将录音发送到云端。' : localHint;
    proceed.textContent = service ? '继续' : '开始本机转录';
    proceed.disabled = false;
    if (!service) return;
    byId('service-key').textContent = service.name + ' 密钥';
    model.replaceChildren(...service.models.map(name => new Option(name, name)));
    address.value = address.placeholder = service.url;
    updateDestination();
  }

  function toggleConfirmation(open) {
    upload.hidden = !open;
    document.querySelectorAll('.set-bar, .set-body, #sw, .proto-head').forEach(el => {
      el.inert = open;
    });
    if (!params.has('embed')) (open ? byId('cancel-upload') : proceed).focus();
  }

  function reviewUpload() {
    const host = targetHost();
    if (!host) return;
    const domain = document.createElement('strong');
    domain.textContent = host;
    byId('upload-domain').replaceChildren(providers[engine.value].name + ' · ' + model.value, domain);
    toggleConfirmation(true);
  }

  engine.addEventListener('change', selectEngine);
  address.addEventListener('input', updateDestination);
  model.addEventListener('change', updateDestination);
  automatic.addEventListener('click', () => {
    byId('wifi').hidden = !providers[engine.value] || automatic.getAttribute('aria-checked') !== 'true';
  });
  test.addEventListener('click', () => {
    result.textContent = '模拟测试通过 · 未发送录音，未产生费用。';
    result.classList.add('valid');
  });
  proceed.addEventListener('click', () => {
    if (engine.value === 'apple') {
      const localScene = !initial ? 'cloud-progress&engine=apple' : 'transcribing&engine=apple';
      location.href = window.koeLink('detail.html?scene=' + localScene + recordParam + (initial ? '&initial=1' : ''));
    } else {
      reviewUpload();
    }
  });
  byId('revise').addEventListener('click', () => toggleConfirmation(false));
  byId('approve').addEventListener('click', () => {
    location.href = window.koeLink('detail.html?scene=cloud-progress&engine=' + engine.value + recordParam + (initial ? '&initial=1' : ''));
  });
  document.addEventListener('keydown', event => {
    if (!upload.hidden && event.key === 'Escape') {
      event.stopImmediatePropagation();
      toggleConfirmation(false);
    }
  }, true);

  // Initial scenes are shareable without persisting credentials or a service URL.
  if (isJob) {
    byId('job-actions').hidden = false;
    byId('purpose').textContent = initial
      ? '还没有可用的转录方式，请为「' + title + '」选择引擎。'
      : '重新转录「' + title + '」 · ' + duration;
    byId('upload-title').textContent = '上传「' + title + '」进行转录？';
    byId('upload-body').textContent = '将发送整条录音（' + duration + '，' + size + ' MB）。' + (initial ? '完成后可阅读转录稿。' : '原有转录稿和编辑会保留。') + '';
    if (listed) {
      document.querySelectorAll('#job-actions a, #cancel-upload').forEach(link => {
        link.setAttribute('href', 'detail.html?scene=' + (initial ? 'ready' : 'play') + recordParam + (initial ? '&initial=1' : ''));
      });
    }
    byId('engine-label').textContent = '本次转录方式';
    byId('automatic').hidden = true;
  }
  if (scene === 'config' || scene === 'confirm') {
    engine.value = params.get('engine') === 'openai' ? 'openai' : 'gemini';
  }
  selectEngine();
  if (scene === 'confirm') reviewUpload();

  if (scene === 'card') {
    const context = '&daily=' + (params.get('daily') || '1') + '&done=' + (params.get('done') ?? 'client');
    document.querySelectorAll('#key-actions a').forEach(a => a.href = 'card.html?scene=list' + context);
  }
  // Only the memory-only journey repairs reconnect to the selected Wi-Fi page.
  // The historical route above and the HTML fallback keep their old destination.
  if (params.get('memory') === '1') {
    byId('key-reconnect').href = 'card.html?prototype=wifi&variant=A&demo=normal&memory=1';
  }
  const replaceKey = byId('replace-key');
  const cardStatus = byId('card-status');
  if (scene === 'card' || scene === 'repair') document.querySelector('[data-tab="card"]').click();
  if (scene === 'repair') {
    byId('bad-key').hidden = false;
    cardStatus.textContent = '验证失败';
    cardStatus.classList.remove('is-ok');
    cardStatus.classList.add('invalid');
    replaceKey.textContent = '使用示例密钥';
  }
  replaceKey.addEventListener('click', () => {
    byId('bad-key').hidden = true;
    cardStatus.textContent = '已填入示例密钥，等待验证';
    cardStatus.classList.remove('invalid', 'is-ok');
    replaceKey.hidden = true;
    byId('key-actions').hidden = false;
  });
});

// koe 原型公共脚本（一次性原型）。深浅色切换 + journey 分步走查。
(function(){
  var root=document.documentElement;
  // 初始模式：localStorage > 系统偏好 > 浅色
  var saved=null; try{saved=localStorage.getItem('koe-mode');}catch(e){}
  var mode=saved||(window.matchMedia&&matchMedia('(prefers-color-scheme:dark)').matches?'dark':'light');
  setMode(mode);
  function setMode(m){root.dataset.mode=m;try{localStorage.setItem('koe-mode',m);}catch(e){}refresh();}
  function toggleMode(){setMode(root.dataset.mode==='dark'?'light':'dark');}

  // journey 分步
  var stages=[].slice.call(document.querySelectorAll('.jstage'));
  var step=0;
  function showStep(i){
    if(!stages.length)return;
    step=(i+stages.length)%stages.length;
    stages.forEach(function(s,k){s.classList.toggle('on',k===step);});
    refresh();
  }
  function refresh(){
    var sw=document.getElementById('sw');if(!sw)return;
    var label=root.dataset.mode==='dark'?'深色':'浅色';
    var txt=stages.length?('第 '+(step+1)+' / '+stages.length+' 步 · '+label):label;
    var span=sw.querySelector('span');if(span)span.textContent=txt;
    if(stages.length){
      var cap=stages[step].getAttribute('data-cap')||'';
      var el=document.querySelector('.jstep-cap');if(el)el.textContent=cap;
    }
  }

  // 悬浮切换器
  function mountSwitcher(){
    if(document.getElementById('sw'))return;
    var sw=document.createElement('div');sw.id='sw';
    var html='';
    if(stages.length)html+='<button data-act="prev">←</button>';
    html+='<span></span>';
    if(stages.length)html+='<button data-act="next">→</button>';
    html+='<button data-act="mode">d 深/浅</button>';
    sw.innerHTML=html;
    sw.addEventListener('click',function(e){
      var a=e.target.getAttribute('data-act');
      if(a==='prev')showStep(step-1);
      else if(a==='next')showStep(step+1);
      else if(a==='mode')toggleMode();
    });
    document.body.appendChild(sw);
  }

  document.addEventListener('keydown',function(e){
    if(e.target.tagName==='INPUT'||e.target.tagName==='TEXTAREA')return;
    if(e.key==='d'||e.key==='D')toggleMode();
    else if(e.key==='ArrowLeft'&&stages.length)showStep(step-1);
    else if(e.key==='ArrowRight'&&stages.length)showStep(step+1);
  });

  if(document.readyState!=='loading')init();else document.addEventListener('DOMContentLoaded',init);
  function init(){mountSwitcher();if(stages.length)showStep(0);refresh();}
})();

// The page a web browser opens at http://<tablet>:8090/: the Program, full
// screen and live. Plays H.264 + AAC fragmented MP4 with Media Source
// Extensions (Chrome, Edge, Firefox, Safari, Samsung and LG TV browsers),
// keeping within a fraction of a second of live; browsers without MSE get a
// motion-JPEG picture instead.

String vcastViewerPage(String title, String tsUrl) {
  final t = _html(title);
  return '''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark">
<title>$t · Program</title>
<style>
html,body{margin:0;height:100%;background:#000;color:#fff;font:15px/1.4 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;overflow:hidden}
#v,#m{position:fixed;inset:0;width:100%;height:100%;object-fit:contain;background:#000}
#m{display:none}
#bar{position:fixed;left:0;right:0;bottom:0;display:flex;gap:8px;align-items:center;padding:12px 16px;
 background:linear-gradient(transparent,rgba(0,0,0,.75));transition:opacity .4s}
#bar.hide{opacity:0;pointer-events:none}
#bar b{flex:1;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
button{font:inherit;color:#fff;background:rgba(255,255,255,.16);border:1px solid rgba(255,255,255,.28);border-radius:999px;padding:8px 14px;cursor:pointer}
button:focus-visible{outline:2px solid #4c8dff;outline-offset:2px}
#msg{position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);background:rgba(0,0,0,.6);padding:12px 18px;border-radius:12px;text-align:center;max-width:80vw}
#live{color:#ff5a5a;font-weight:700;letter-spacing:.04em}
#live i{display:inline-block;width:.6em;height:.6em;border-radius:50%;background:#ff5a5a;margin-right:.4em}
</style></head>
<body>
<video id="v" muted playsinline autoplay></video>
<img id="m" alt="Program">
<div id="msg">Connecting to $t…</div>
<div id="bar"><span id="live"><i></i>LIVE</span><b>$t</b>
<button id="snd" type="button">Tap for sound</button>
<button id="fit" type="button">Fit</button>
<button id="fs" type="button">Full screen</button></div>
<script>
(function(){
var v=document.getElementById('v'),m=document.getElementById('m'),msg=document.getElementById('msg'),
 bar=document.getElementById('bar'),snd=document.getElementById('snd'),fs=document.getElementById('fs'),
 fitB=document.getElementById('fit');
var MS=window.ManagedMediaSource||window.MediaSource;
var forceJpeg=/[?&]mjpeg/.test(location.search);
function say(t){msg.textContent=t;msg.style.display=t?'block':'none';}
var hideT;function poke(){bar.classList.remove('hide');clearTimeout(hideT);hideT=setTimeout(function(){bar.classList.add('hide');},3000);}
document.addEventListener('mousemove',poke);document.addEventListener('touchstart',poke);document.addEventListener('keydown',poke);poke();
fs.onclick=function(){var d=document.documentElement;if(document.fullscreenElement){document.exitFullscreen();}
 else if(d.requestFullscreen){d.requestFullscreen();}else if(v.webkitEnterFullscreen){v.webkitEnterFullscreen();}};
snd.onclick=function(){v.muted=!v.muted;snd.textContent=v.muted?'Tap for sound':'Mute';v.play().catch(function(){});};
// Fill the screen: a picture within 12% of the screen's shape is stretched to
// fill it (no bars, nothing cut off); other shapes fit inside it. "Fit" shows
// the exact picture with bars, "Fill" always fills.
var fitMode='auto';try{fitMode=localStorage.getItem('obspad-fit')||'auto';}catch(e){}
function fit(){
 var el=m.style.display==='block'?m:v,pw=el.videoWidth||el.naturalWidth,ph=el.videoHeight||el.naturalHeight;
 var close=pw&&ph&&Math.abs((pw/ph)/(innerWidth/innerHeight)-1)<0.12;
 var f=fitMode==='fill'||(fitMode==='auto'&&close)?'fill':'contain';
 v.style.objectFit=f;m.style.objectFit=f;
 fitB.textContent=fitMode==='auto'?'Auto size':fitMode==='fill'?'Fill screen':'Fit';
}
fitB.onclick=function(){fitMode=fitMode==='auto'?'fill':fitMode==='fill'?'fit':'auto';
 try{localStorage.setItem('obspad-fit',fitMode);}catch(e){}fit();};
addEventListener('resize',fit);v.addEventListener('loadedmetadata',fit);v.addEventListener('resize',fit);m.addEventListener('load',fit);
// The first tap anywhere: full screen with sound.
var first=true;document.addEventListener('click',function(e){
 if(!first||e.target.tagName==='BUTTON')return;first=false;
 v.muted=false;snd.textContent='Mute';v.play().catch(function(){});
 var d=document.documentElement;if(!document.fullscreenElement&&d.requestFullscreen)d.requestFullscreen().catch(function(){});
});
fit();
try{if(navigator.wakeLock)navigator.wakeLock.request('screen').catch(function(){});}catch(e){}

function mjpeg(){
 v.style.display='none';m.style.display='block';snd.style.display='none';
 m.onload=function(){say('');fit();};m.onerror=function(){say('Waiting for the Program…');setTimeout(function(){m.src='/live.mjpg?'+Date.now();},2000);};
 m.src='/live.mjpg?'+Date.now();
}

function mse(){
 var ms=new MS(),sb=null,queue=[],ctl=null,gen=0;
 if(window.ManagedMediaSource){v.disableRemotePlayback=true;}
 v.src=URL.createObjectURL(ms);
 ms.addEventListener('sourceopen',start,{once:true});
 function start(){
  var my=++gen;
  if(ctl)ctl.abort();ctl=new AbortController();
  fetch('/live.mp4?'+Date.now(),{signal:ctl.signal,cache:'no-store'}).then(function(r){
   if(!r.ok||!r.body)throw new Error('HTTP '+r.status);
   var type='video/mp4; codecs="'+(r.headers.get('X-Codecs')||'avc1.42E01E')+'"';
   if(!MS.isTypeSupported(type))throw new Error('unsupported '+type);
   if(!sb){sb=ms.addSourceBuffer(type);sb.mode='segments';sb.addEventListener('updateend',pump);}
   else if(sb.changeType){sb.changeType(type);}
   var rd=r.body.getReader();
   (function read(){rd.read().then(function(x){
     if(my!==gen)return;
     if(x.done){retry();return;}
     queue.push(x.value);pump();read();
   },function(){if(my===gen)retry();});})();
  }).catch(function(e){
   if(my!==gen)return;
   if(/unsupported/.test(String(e))){mjpeg();return;}
   retry();
  });
 }
 function retry(){say('Waiting for the Program…');setTimeout(start,1500);}
 function pump(){
  if(!sb||sb.updating||!queue.length)return;
  var n=0;for(var i=0;i<queue.length;i++)n+=queue[i].length;
  var all=new Uint8Array(n),o=0;queue.forEach(function(c){all.set(c,o);o+=c.length;});queue=[];
  try{sb.appendBuffer(all);}catch(e){
   // Buffer full: drop what has been played and try again.
   try{if(v.currentTime>2)sb.remove(0,v.currentTime-1);}catch(_){}
   queue.unshift(all);
  }
 }
 // Stay live: jump when far behind, play a little faster when slightly behind.
 setInterval(function(){
  var b=v.buffered;if(!b.length)return;
  var end=b.end(b.length-1),lag=end-v.currentTime;
  if(v.currentTime<b.start(0)||lag>0.8){v.currentTime=Math.max(b.start(b.length-1),end-0.08);}
  v.playbackRate=lag>0.35?1.12:lag>0.18?1.04:1;
  if(v.paused)v.play().catch(function(){});
  if(v.readyState>=2)say('');
  if(sb&&!sb.updating&&v.currentTime>30){try{sb.remove(0,v.currentTime-10);}catch(_){}}
 },200);
}

if(forceJpeg||!MS){mjpeg();}else{mse();}
})();
</script>
<noscript><p style="padding:2em">Turn on JavaScript, or open <a href="$tsUrl">$tsUrl</a> in VLC.</p></noscript>
</body></html>''';
}

String _html(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

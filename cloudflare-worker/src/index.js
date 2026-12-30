/**
 * VCAM Cloud Relay — Cloudflare Workers + R2
 * Free Tier friendly (10 GB R2 storage, unlimited free egress, 100k requests/day).
 * Supports unlimited devices separated by Device ID (e.g. khach1, khach2, khach3).
 */

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, X-VCAM-Type, X-VCAM-Ext",
};

const MAX_UPLOAD_BYTES = 100 * 1024 * 1024; // 100 MB safety cap

function jsonResponse(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      ...CORS_HEADERS,
    },
  });
}

function sanitizeDeviceId(raw) {
  const clean = String(raw || "").replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 32);
  return clean.length > 0 ? clean : null;
}

function sanitizeExt(raw, isVideo) {
  const clean = String(raw || "").toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 8);
  return clean || (isVideo ? "mp4" : "jpg");
}

function defaultDeviceState(deviceId) {
  return {
    deviceId,
    enabled: false,
    sourceType: 0, // 0=None, 1=Video, 2=Image, 3=StreamURL
    hasMedia: false,
    mediaKey: "",
    mediaName: "",
    mediaExt: "",
    mediaSize: 0,
    streamURL: "",
    scaleMode: 0,
    rotationMode: 0,
    mirrorMode: 0,
    configVersion: 0,
    mediaVersion: 0,
    lastSeen: 0,
    cameraPosition: "idle",
    targetWidth: 0,
    targetHeight: 0,
    pixelFormat: "N/A",
  };
}

function stateKeyFor(deviceId) {
  return `devices/${deviceId}/state.json`;
}

async function readState(env, deviceId) {
  const obj = await env.VCAM_BUCKET.get(stateKeyFor(deviceId));
  if (!obj) return defaultDeviceState(deviceId);
  try {
    const parsed = await obj.json();
    return { ...defaultDeviceState(deviceId), ...parsed, deviceId };
  } catch {
    return defaultDeviceState(deviceId);
  }
}

async function writeState(env, deviceId, state) {
  await env.VCAM_BUCKET.put(stateKeyFor(deviceId), JSON.stringify(state), {
    httpMetadata: { contentType: "application/json; charset=utf-8" },
  });
}

function mimeForExt(ext, isVideo) {
  const map = {
    mp4: "video/mp4",
    mov: "video/quicktime",
    m4v: "video/x-m4v",
    jpg: "image/jpeg",
    jpeg: "image/jpeg",
    png: "image/png",
    heic: "image/heic",
    webp: "image/webp",
  };
  return map[ext] || (isVideo ? "video/mp4" : "image/jpeg");
}

export default {
  async fetch(request, env) {
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    const url = new URL(request.url);
    const path = url.pathname;

    if (request.method === "GET" && (path === "/" || path === "/index.html")) {
      return new Response(WEB_UI_HTML, {
        status: 200,
        headers: {
          "Content-Type": "text/html; charset=utf-8",
          "Cache-Control": "no-store",
        },
      });
    }

    const match = path.match(/^\/api\/device\/([^/]+)\/(state|media|upload|config|clear)$/);
    if (!match) {
      return jsonResponse({ ok: false, error: "Not Found" }, 404);
    }

    const deviceId = sanitizeDeviceId(decodeURIComponent(match[1]));
    const action = match[2];
    if (!deviceId) {
      return jsonResponse({ ok: false, error: "Invalid deviceId" }, 400);
    }

    if (!env.VCAM_BUCKET) {
      return jsonResponse({ ok: false, error: "R2 binding VCAM_BUCKET is not configured" }, 500);
    }

    // 1. GET /api/device/:id/state (polled by iPhone with ?hb=1 and by PC browser)
    if (request.method === "GET" && action === "state") {
      const state = await readState(env, deviceId);
      if (url.searchParams.get("hb") === "1") {
        const cam = url.searchParams.get("cam") || "idle";
        const w = parseInt(url.searchParams.get("w") || "0", 10) || 0;
        const h = parseInt(url.searchParams.get("h") || "0", 10) || 0;
        const fmt = (url.searchParams.get("fmt") || "N/A").slice(0, 8);
        const now = Date.now();
        // Throttle heartbeat writes to R2 to at most once every 10s (saves R2 Class A ops!)
        const changed =
          state.cameraPosition !== cam ||
          state.targetWidth !== w ||
          state.targetHeight !== h ||
          now - (state.lastSeen || 0) > 10000;
        if (changed) {
          state.lastSeen = now;
          state.cameraPosition = cam;
          state.targetWidth = w;
          state.targetHeight = h;
          state.pixelFormat = fmt;
          await writeState(env, deviceId, state);
        }
      }
      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, online, state });
    }

    // 2. GET /api/device/:id/media (iPhone downloads active video/image directly from R2)
    if (request.method === "GET" && action === "media") {
      const state = await readState(env, deviceId);
      if (!state.hasMedia || !state.mediaKey) {
        return jsonResponse({ ok: false, error: "No media uploaded" }, 404);
      }
      const obj = await env.VCAM_BUCKET.get(state.mediaKey);
      if (!obj) {
        return jsonResponse({ ok: false, error: "Media object missing" }, 404);
      }
      const headers = new Headers(CORS_HEADERS);
      obj.writeHttpMetadata(headers);
      headers.set("Content-Length", String(obj.size));
      headers.set("Cache-Control", "no-store");
      return new Response(obj.body, { status: 200, headers });
    }

    // 3. POST /api/device/:id/upload (PC streams video/image directly to R2)
    if (request.method === "POST" && action === "upload") {
      const contentLen = parseInt(request.headers.get("content-length") || "0", 10);
      if (contentLen > MAX_UPLOAD_BYTES) {
        return jsonResponse({ ok: false, error: "File exceeds 100 MB limit" }, 413);
      }

      const typeParam = (url.searchParams.get("type") || request.headers.get("x-vcam-type") || "video").toLowerCase();
      const isVideo = typeParam !== "image";
      const ext = sanitizeExt(url.searchParams.get("ext") || request.headers.get("x-vcam-ext") || "", isVideo);
      const origName = (url.searchParams.get("name") || `media.${ext}`).slice(0, 80);

      const state = await readState(env, deviceId);
      const oldKey = state.mediaKey;

      const version = Date.now();
      const newKey = `devices/${deviceId}/media_${version}.${ext}`;
      const putRes = await env.VCAM_BUCKET.put(newKey, request.body, {
        httpMetadata: { contentType: mimeForExt(ext, isVideo) },
      });

      if (oldKey && oldKey !== newKey) {
        try {
          await env.VCAM_BUCKET.delete(oldKey);
        } catch {}
      }

      state.enabled = true;
      state.sourceType = isVideo ? 1 : 2;
      state.hasMedia = true;
      state.mediaKey = newKey;
      state.mediaName = origName;
      state.mediaExt = ext;
      state.mediaSize = putRes ? putRes.size : contentLen;
      state.mediaVersion = version;
      state.configVersion = version;
      await writeState(env, deviceId, state);

      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, online, state });
    }

    // 4. POST /api/device/:id/config (PC toggles VCAM, rotation, scale, mirror, or stream URL)
    if (request.method === "POST" && action === "config") {
      let body;
      try {
        body = await request.json();
      } catch {
        return jsonResponse({ ok: false, error: "Invalid JSON" }, 400);
      }

      const state = await readState(env, deviceId);
      if (typeof body.enabled === "boolean") state.enabled = body.enabled;
      if (typeof body.scaleMode === "number") state.scaleMode = body.scaleMode;
      if (typeof body.rotationMode === "number") state.rotationMode = body.rotationMode;
      if (typeof body.mirrorMode === "number") state.mirrorMode = body.mirrorMode;
      if (typeof body.streamURL === "string" && body.streamURL.trim().length > 0) {
        state.streamURL = body.streamURL.trim();
        state.sourceType = 3;
        state.enabled = true;
      }

      state.configVersion = Date.now();
      await writeState(env, deviceId, state);

      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, online, state });
    }

    // 5. POST /api/device/:id/clear (Delete media from R2 & turn off VCAM on iPhone)
    if (request.method === "POST" && action === "clear") {
      const state = await readState(env, deviceId);
      if (state.mediaKey) {
        try {
          await env.VCAM_BUCKET.delete(state.mediaKey);
        } catch {}
      }
      state.enabled = false;
      state.sourceType = 0;
      state.hasMedia = false;
      state.mediaKey = "";
      state.mediaName = "";
      state.mediaExt = "";
      state.mediaSize = 0;
      state.streamURL = "";
      state.configVersion = Date.now();
      await writeState(env, deviceId, state);

      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, online, state });
    }

    return jsonResponse({ ok: false, error: "Method Not Allowed" }, 405);
  },
};

const WEB_UI_HTML = `<!DOCTYPE html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VCAM Online Control (Cloudflare)</title>
<style>
:root{--bg:#0b0f17;--card:#141b27;--line:#243044;--text:#eef2f7;--muted:#90a0b7;--accent:#3b82f6;--green:#22c55e;--orange:#f59e0b;--red:#ef4444;}
*{box-sizing:border-box;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;}
body{margin:0;background:var(--bg);color:var(--text);padding:20px 14px 48px;}
.wrap{max-width:680px;margin:0 auto;}
.top{display:flex;justify-content:space-between;align-items:center;margin-bottom:18px;}
.brand{display:flex;align-items:center;gap:10px;font-size:20px;font-weight:700;}
.dot{width:11px;height:11px;border-radius:50%;background:#64748b;}
.dot.on{background:var(--green);box-shadow:0 0 10px var(--green);}
.dot.off{background:var(--orange);}
.card{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:16px 18px;margin-bottom:14px;}
.card h2{margin:0 0 12px;font-size:13px;text-transform:uppercase;letter-spacing:.6px;color:var(--muted);}
.row{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:8px 0;}
.row+.row{border-top:1px solid rgba(255,255,255,.06);}
.meta{font-size:13px;color:var(--muted);word-break:break-all;}
.btn{border:1px solid var(--line);background:#1c2638;color:var(--text);padding:9px 14px;border-radius:10px;cursor:pointer;font-size:13px;font-weight:600;transition:.15s;}
.btn:hover{border-color:var(--accent);background:#22304a;}
.btn.primary{background:var(--accent);border-color:var(--accent);color:#fff;}
.btn.danger{background:rgba(239,68,68,.14);border-color:rgba(239,68,68,.4);color:#fca5a5;}
.drop{border:2px dashed #334563;border-radius:14px;padding:28px 16px;text-align:center;cursor:pointer;transition:.2s;background:rgba(59,130,246,.04);}
.drop.over{border-color:var(--accent);background:rgba(59,130,246,.14);}
.drop p{margin:6px 0 0;font-size:13px;color:var(--muted);}
.prog-wrap{display:none;margin-top:12px;}
.prog-bar{height:8px;background:#1f2937;border-radius:999px;overflow:hidden;}
.prog-fill{height:100%;width:0%;background:linear-gradient(90deg,#3b82f6,#22c55e);transition:width .1s;}
.prog-txt{font-size:12px;color:var(--muted);margin-top:6px;text-align:right;}
.seg{display:flex;gap:6px;flex-wrap:wrap;}
.seg button{flex:1;min-width:60px;padding:8px 10px;border-radius:9px;border:1px solid var(--line);background:#111826;color:var(--muted);cursor:pointer;font-size:13px;font-weight:600;}
.seg button.active{background:var(--accent);border-color:var(--accent);color:#fff;}
.inp-row{display:flex;gap:8px;margin-top:8px;}
input[type=text]{flex:1;padding:10px 12px;border-radius:10px;border:1px solid var(--line);background:#0d1320;color:var(--text);font-size:14px;outline:none;}
input[type=text]:focus{border-color:var(--accent);}
.sw{position:relative;width:48px;height:28px;display:inline-block;}
.sw input{opacity:0;width:0;height:0;}
.sl{position:absolute;inset:0;background:#334155;border-radius:999px;cursor:pointer;transition:.2s;}
.sl:before{content:'';position:absolute;width:22px;height:22px;left:3px;top:3px;background:#fff;border-radius:50%;transition:.2s;}
.sw input:checked+.sl{background:var(--green);}
.sw input:checked+.sl:before{transform:translateX(20px);}
.toast{position:fixed;bottom:20px;left:50%;transform:translateX(-50%);background:#1e293b;border:1px solid #334155;color:#fff;padding:10px 18px;border-radius:999px;font-size:13px;font-weight:600;opacity:0;pointer-events:none;transition:.25s;z-index:99;}
.toast.show{opacity:1;}
</style>
</head>
<body>
<div class="wrap">
  <div class="top">
    <div class="brand"><span id="dot" class="dot"></span><span>VCAM Online Cloud</span></div>
    <button class="btn" onclick="toggleLang()">VI / EN</button>
  </div>

  <div class="card">
    <h2 data-t="deviceCard">Chọn Mã máy iPhone (Device ID)</h2>
    <div class="inp-row">
      <input id="devIn" type="text" placeholder="khach1 hoặc SE2-XXXX">
      <button class="btn primary" data-t="connectBtn" onclick="connectDevice()">Kết nối</button>
    </div>
    <div class="row" style="margin-top:8px">
      <span id="onlineText" class="meta">Chưa kết nối</span>
      <span id="resText" class="meta">—</span>
    </div>
  </div>

  <div class="card">
    <h2 data-t="status">Trạng thái Camera ảo</h2>
    <div class="row">
      <strong data-t="enable">Bật Camera ảo trên iPhone</strong>
      <label class="sw"><input id="enSw" type="checkbox" onchange="setCfg({enabled:this.checked})"><span class="sl"></span></label>
    </div>
    <div class="row">
      <span class="meta" id="srcText">—</span>
      <button class="btn danger" data-t="clear" onclick="clearSrc()">Xóa nguồn</button>
    </div>
  </div>

  <div class="card">
    <h2 data-t="uploadTitle">Đẩy Video / Ảnh Online lên iPhone (qua 3G/4G/Wi-Fi)</h2>
    <div id="drop" class="drop" onclick="document.getElementById('fileIn').click()">
      <strong data-t="dropMain">Kéo thả tệp Video hoặc Ảnh vào đây (hoặc bấm chọn)</strong>
      <p data-t="dropSub">Hỗ trợ MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (&lt; 100 MB) — iPhone tự tải về trong 2–3 giây</p>
      <input id="fileIn" type="file" accept="video/*,image/*,.mov,.mp4,.heic" style="display:none">
    </div>
    <div id="progWrap" class="prog-wrap">
      <div class="prog-bar"><div id="progFill" class="prog-fill"></div></div>
      <div id="progTxt" class="prog-txt">0%</div>
    </div>
    <div class="inp-row">
      <input id="streamIn" type="text" placeholder="https://example.com/live.m3u8">
      <button class="btn primary" data-t="applyStream" onclick="applyStream()">Dùng URL</button>
    </div>
  </div>

  <div class="card">
    <h2 data-t="transform">Xoay, Cắt & Lật hình</h2>
    <div style="margin-bottom:12px"><div class="meta" style="margin-bottom:6px" data-t="scale">Chế độ khung hình</div><div class="seg" id="segScale"></div></div>
    <div style="margin-bottom:12px"><div class="meta" style="margin-bottom:6px" data-t="rot">Xoay khung hình</div><div class="seg" id="segRot"></div></div>
    <div><div class="meta" style="margin-bottom:6px" data-t="mirror">Lật ảnh (Mirror)</div><div class="seg" id="segMir"></div></div>
  </div>
</div>
<div id="toast" class="toast"></div>
<script>
let lang = localStorage.getItem('vcam_lang') || 'vi';
let devId = localStorage.getItem('vcam_devId') || '';
let S = { enabled:false, scaleMode:0, rotationMode:0, mirrorMode:0 };
let isOnline = false;

const T = {
  vi:{deviceCard:'Chọn Mã máy iPhone (Device ID)',connectBtn:'Kết nối',status:'Trạng thái Camera ảo',enable:'Bật Camera ảo trên iPhone',clear:'Xóa nguồn',uploadTitle:'Đẩy Video / Ảnh Online lên iPhone (qua 3G/4G/Wi-Fi)',dropMain:'Kéo thả tệp Video hoặc Ảnh vào đây (hoặc bấm chọn)',dropSub:'Hỗ trợ MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (< 100 MB) — iPhone tự tải về trong 2–3 giây',applyStream:'Dùng URL',transform:'Xoay, Cắt & Lật hình',scale:'Chế độ khung hình',rot:'Xoay khung hình',mirror:'Lật ảnh (Mirror)',scales:['Cắt vừa (Fill)','Vừa khung (Fit)','Kéo giãn'],rots:['Tự động','0°','90°','180°','270°'],mirs:['Tự động','Tắt','Ngang','Dọc'],online:'iPhone đang Online',offline:'Đang chờ iPhone kết nối...',front:'Cam trước',back:'Cam sau',idle:'Cam nghỉ',none:'Chưa có nguồn',uploading:'Đang đẩy lên Cloudflare...',done:'Đã gửi! iPhone sẽ tự cập nhật sau 2–3 giây.',err:'Lỗi: ',needId:'Vui lòng nhập Mã máy iPhone trước!',cleared:'Đã xóa nguồn trên Cloud & iPhone'},
  en:{deviceCard:'iPhone Device ID',connectBtn:'Connect',status:'Virtual Camera Status',enable:'Enable Virtual Camera on iPhone',clear:'Clear Source',uploadTitle:'Push Video / Image Online to iPhone (3G/4G/Wi-Fi)',dropMain:'Drag & drop Video or Image here (or click to browse)',dropSub:'Supports MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (< 100 MB) — iPhone syncs in 2–3s',applyStream:'Use URL',transform:'Transform & Orientation',scale:'Scale / Crop Mode',rot:'Rotation',mirror:'Mirror / Flip',scales:['Fill','Fit','Stretch'],rots:['Auto','0°','90°','180°','270°'],mirs:['Auto','Off','H-Flip','V-Flip'],online:'iPhone Online',offline:'Waiting for iPhone...',front:'Front Cam',back:'Back Cam',idle:'Idle',none:'No source selected',uploading:'Uploading to Cloudflare...',done:'Sent! iPhone will apply in 2–3 seconds.',err:'Error: ',needId:'Please enter an iPhone Device ID first!',cleared:'Cleared source on Cloud & iPhone'}
};
const L = () => T[lang] || T.vi;
function toast(m){const e=document.getElementById('toast');e.textContent=m;e.classList.add('show');clearTimeout(e._t);e._t=setTimeout(()=>e.classList.remove('show'),2600);}
function toggleLang(){lang=(lang==='vi'?'en':'vi');localStorage.setItem('vcam_lang',lang);render();}
function renderSeg(id,items,cur,key){const el=document.getElementById(id);el.innerHTML='';items.forEach((txt,i)=>{const b=document.createElement('button');b.textContent=txt;if(i===cur)b.className='active';b.onclick=()=>setCfg({[key]:i});el.appendChild(b);});}
function render(){
  const l = L();
  document.querySelectorAll('[data-t]').forEach(e=>{const k=e.getAttribute('data-t');if(l[k])e.textContent=l[k];});
  document.getElementById('enSw').checked = !!S.enabled;
  const dot = document.getElementById('dot');
  dot.className = 'dot ' + (isOnline ? 'on' : (devId ? 'off' : ''));
  const cam = S.cameraPosition==='front'?l.front:(S.cameraPosition==='back'?l.back:l.idle);
  document.getElementById('onlineText').textContent = devId ? ((isOnline ? l.online : l.offline) + ' • ' + cam) : l.needId;
  document.getElementById('resText').textContent = (S.targetWidth>0)?(S.targetWidth+'×'+S.targetHeight+' ('+(S.pixelFormat||'')+')'):'—';
  document.getElementById('srcText').textContent = S.mediaName || S.streamURL || l.none;
  renderSeg('segScale',l.scales,S.scaleMode||0,'scaleMode');
  renderSeg('segRot',l.rots,S.rotationMode||0,'rotationMode');
  renderSeg('segMir',l.mirs,S.mirrorMode||0,'mirrorMode');
}
function connectDevice(){
  const v = document.getElementById('devIn').value.trim().replace(/[^a-zA-Z0-9_-]/g,'');
  if(!v){toast(L().needId);return;}
  devId = v;
  document.getElementById('devIn').value = devId;
  localStorage.setItem('vcam_devId', devId);
  fetchStatus();
  toast('Device ID: ' + devId);
}
async function fetchStatus(){
  if(!devId) return;
  try{
    const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/state');
    const d = await r.json();
    if(d.ok){S = d.state; isOnline = !!d.online; render();}
  }catch(e){}
}
async function setCfg(p){
  if(!devId){toast(L().needId);return;}
  try{
    const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/config', {method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(p)});
    const d = await r.json();
    if(d.ok){S = d.state; isOnline = !!d.online; render();}
  }catch(e){toast(L().err+e);}
}
async function clearSrc(){
  if(!devId){toast(L().needId);return;}
  const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/clear', {method:'POST'});
  const d = await r.json();
  if(d.ok){S = d.state; document.getElementById('streamIn').value=''; render(); toast(L().cleared);}
}
async function applyStream(){
  if(!devId){toast(L().needId);return;}
  const url = document.getElementById('streamIn').value.trim();
  if(!url) return;
  await setCfg({streamURL:url, enabled:true});
  toast(L().done);
}
function uploadFile(file){
  if(!file) return;
  if(!devId){toast(L().needId);return;}
  const ext = (file.name.split('.').pop()||'').toLowerCase();
  const isImg = file.type.startsWith('image/') || ['jpg','jpeg','png','heic','heif','webp'].includes(ext);
  const type = isImg ? 'image' : 'video';
  const pw=document.getElementById('progWrap'),pf=document.getElementById('progFill'),pt=document.getElementById('progTxt');
  pw.style.display='block';pf.style.width='0%';pt.textContent=L().uploading+' 0%';
  const xhr = new XMLHttpRequest();
  xhr.open('POST','/api/device/'+encodeURIComponent(devId)+'/upload?type='+type+'&ext='+encodeURIComponent(ext)+'&name='+encodeURIComponent(file.name));
  xhr.setRequestHeader('Content-Type','application/octet-stream');
  xhr.upload.onprogress = e => {if(e.lengthComputable){const p=Math.round(e.loaded*100/e.total);pf.style.width=p+'%';pt.textContent=L().uploading+' '+p+'% ('+(e.loaded/1048576).toFixed(1)+'/'+(e.total/1048576).toFixed(1)+' MB)';}};
  xhr.onload = () => {try{const d=JSON.parse(xhr.responseText);if(d.ok){S=d.state;render();toast(L().done);}else toast(L().err+(d.error||xhr.status));}catch(e){toast(L().err+xhr.status);}setTimeout(()=>pw.style.display='none',1200);};
  xhr.onerror = () => {toast(L().err+'Network error');pw.style.display='none';};
  xhr.send(file);
}
const drop=document.getElementById('drop'),fi=document.getElementById('fileIn');
fi.onchange=()=>{if(fi.files[0])uploadFile(fi.files[0]);fi.value='';};
drop.ondragover=e=>{e.preventDefault();drop.classList.add('over');};
drop.ondragleave=()=>drop.classList.remove('over');
drop.ondrop=e=>{e.preventDefault();drop.classList.remove('over');if(e.dataTransfer.files[0])uploadFile(e.dataTransfer.files[0]);};
if(devId){document.getElementById('devIn').value=devId;fetchStatus();}
render();
setInterval(fetchStatus, 4000);
</script>
</body>
</html>`;

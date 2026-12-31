/**
 * VCAM Cloud Relay v2.3.0 — Cloudflare Workers + R2
 * Free Tier friendly (10 GB R2 storage, unlimited free egress, 100k requests/day).
 * Supports strict Device ID verification, live iPhone SE 3x3 grid preview,
 * manual pan/zoom sync (zoom, offsetX, offsetY), and Range media streaming.
 */

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, X-VCAM-Type, X-VCAM-Ext, Range",
  "Access-Control-Expose-Headers": "Content-Length, Content-Range, Accept-Ranges",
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

function clampNum(val, min, max, fallback) {
  const n = Number(val);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.round(n * 1000) / 1000));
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
    zoom: 1,
    offsetX: 0,
    offsetY: 0,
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

async function readStateRaw(env, deviceId) {
  const obj = await env.VCAM_BUCKET.get(stateKeyFor(deviceId));
  if (!obj) return { exists: false, state: defaultDeviceState(deviceId) };
  try {
    const parsed = await obj.json();
    return { exists: true, state: { ...defaultDeviceState(deviceId), ...parsed, deviceId } };
  } catch {
    return { exists: true, state: defaultDeviceState(deviceId) };
  }
}

async function readState(env, deviceId) {
  const res = await readStateRaw(env, deviceId);
  return res.state;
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

function parseRangeHeader(rangeHeader, totalSize) {
  if (!rangeHeader || !rangeHeader.startsWith("bytes=")) return null;
  const spec = rangeHeader.slice(6).split(",")[0].trim();
  const parts = spec.split("-");
  if (parts.length !== 2) return null;
  let start = parts[0] === "" ? NaN : parseInt(parts[0], 10);
  let end = parts[1] === "" ? NaN : parseInt(parts[1], 10);
  if (Number.isNaN(start) && Number.isNaN(end)) return null;
  if (Number.isNaN(start)) {
    const suffix = Math.min(end, totalSize);
    start = totalSize - suffix;
    end = totalSize - 1;
  } else if (Number.isNaN(end) || end >= totalSize) {
    end = totalSize - 1;
  }
  if (start < 0 || start > end || start >= totalSize) return null;
  return { offset: start, length: end - start + 1, start, end };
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

    const match = path.match(/^\/api\/device\/([^/]+)\/(verify|state|media|upload|config|clear)$/);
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

    // 0. GET /api/device/:id/verify (Strict Device ID gate check)
    if (request.method === "GET" && action === "verify") {
      const { exists, state } = await readStateRaw(env, deviceId);
      if (!exists) {
        return jsonResponse({ ok: false, exists: false, error: "Device ID not found" }, 404);
      }
      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, exists: true, online, state });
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
          state.lastSeen === 0 ||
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

    // 2. GET /api/device/:id/media (iPhone download & Web SE preview playback with Range support)
    if (request.method === "GET" && action === "media") {
      const state = await readState(env, deviceId);
      if (!state.hasMedia || !state.mediaKey) {
        return jsonResponse({ ok: false, error: "No media uploaded" }, 404);
      }
      const rangeHeader = request.headers.get("range");
      if (rangeHeader) {
        const head = await env.VCAM_BUCKET.head(state.mediaKey);
        if (!head) {
          return jsonResponse({ ok: false, error: "Media object missing" }, 404);
        }
        const parsed = parseRangeHeader(rangeHeader, head.size);
        if (!parsed) {
          return new Response(null, {
            status: 416,
            headers: {
              ...CORS_HEADERS,
              "Content-Range": `bytes */${head.size}`,
            },
          });
        }
        const part = await env.VCAM_BUCKET.get(state.mediaKey, {
          range: { offset: parsed.offset, length: parsed.length },
        });
        if (!part) {
          return jsonResponse({ ok: false, error: "Media object missing" }, 404);
        }
        const headers = new Headers(CORS_HEADERS);
        part.writeHttpMetadata(headers);
        headers.set("Accept-Ranges", "bytes");
        headers.set("Content-Range", `bytes ${parsed.start}-${parsed.end}/${head.size}`);
        headers.set("Content-Length", String(parsed.length));
        headers.set("Cache-Control", "no-store");
        return new Response(part.body, { status: 206, headers });
      }

      const obj = await env.VCAM_BUCKET.get(state.mediaKey);
      if (!obj) {
        return jsonResponse({ ok: false, error: "Media object missing" }, 404);
      }
      const headers = new Headers(CORS_HEADERS);
      obj.writeHttpMetadata(headers);
      headers.set("Accept-Ranges", "bytes");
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
      state.zoom = 1;
      state.offsetX = 0;
      state.offsetY = 0;
      state.mediaVersion = version;
      state.configVersion = version;
      await writeState(env, deviceId, state);

      const online = state.lastSeen > 0 && Date.now() - state.lastSeen < 25000;
      return jsonResponse({ ok: true, online, state });
    }

    // 4. POST /api/device/:id/config (PC toggles VCAM, zoom/pan, rotation, scale, mirror, or stream URL)
    if (request.method === "POST" && action === "config") {
      let body;
      try {
        body = await request.json();
      } catch {
        return jsonResponse({ ok: false, error: "Invalid JSON" }, 400);
      }

      const state = await readState(env, deviceId);
      if (typeof body.enabled === "boolean") state.enabled = body.enabled;
      if (typeof body.scaleMode === "number") state.scaleMode = Math.max(0, Math.min(2, Math.floor(body.scaleMode)));
      if (typeof body.rotationMode === "number") state.rotationMode = Math.max(0, Math.min(4, Math.floor(body.rotationMode)));
      if (typeof body.mirrorMode === "number") state.mirrorMode = Math.max(0, Math.min(3, Math.floor(body.mirrorMode)));
      if (typeof body.zoom === "number") state.zoom = clampNum(body.zoom, 0.5, 3.0, 1);
      if (typeof body.offsetX === "number") state.offsetX = clampNum(body.offsetX, -0.85, 0.85, 0);
      if (typeof body.offsetY === "number") state.offsetY = clampNum(body.offsetY, -0.85, 0.85, 0);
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
      state.zoom = 1;
      state.offsetX = 0;
      state.offsetY = 0;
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
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<title>VCAM Online</title>
<style>
:root{
  --bg:#090d14;
  --card:#121926;
  --card-2:#172132;
  --line:#243146;
  --text:#f1f5f9;
  --muted:#8fa1b9;
  --accent:#3b82f6;
  --accent-h:#2563eb;
  --green:#22c55e;
  --orange:#f59e0b;
  --red:#ef4444;
}
*{box-sizing:border-box;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;}
html,body{margin:0;padding:0;min-height:100vh;background:var(--bg);color:var(--text);}
.hidden{display:none!important;}

/* ===== SCREEN 1: STRICT DEVICE ID GATE ===== */
.gate-wrap{
  min-height:100vh;
  display:flex;
  align-items:center;
  justify-content:center;
  padding:24px 16px;
}
.gate-card{
  width:100%;
  max-width:400px;
  background:var(--card);
  border:1px solid var(--line);
  border-radius:20px;
  padding:28px 24px 24px;
  box-shadow:0 24px 60px rgba(0,0,0,.45);
  text-align:center;
}
.gate-logo{
  width:52px;height:52px;margin:0 auto 14px;
  display:flex;align-items:center;justify-content:center;
  border-radius:14px;
  background:rgba(59,130,246,.12);
  border:1px solid rgba(59,130,246,.28);
}
.gate-label{
  margin:0 0 14px;
  font-size:17px;
  font-weight:700;
  letter-spacing:-.2px;
}
.gate-form{
  display:flex;
  gap:8px;
}
.gate-form input{
  flex:1;
  min-width:0;
  height:44px;
  padding:0 14px;
  border-radius:12px;
  border:1px solid var(--line);
  background:#0b111c;
  color:var(--text);
  font-size:15px;
  font-weight:600;
  letter-spacing:.3px;
  outline:none;
  transition:.15s;
}
.gate-form input:focus{border-color:var(--accent);box-shadow:0 0 0 3px rgba(59,130,246,.18);}
.gate-form button{
  height:44px;
  padding:0 18px;
  border-radius:12px;
  border:none;
  background:var(--accent);
  color:#fff;
  font-size:14px;
  font-weight:700;
  cursor:pointer;
  white-space:nowrap;
  transition:.15s;
}
.gate-form button:hover{background:var(--accent-h);}
.gate-form button:disabled{opacity:.6;cursor:wait;}
.gate-err{
  margin:12px 0 0;
  min-height:18px;
  font-size:13px;
  color:#fca5a5;
}
@keyframes shake{
  0%,100%{transform:translateX(0);}
  25%{transform:translateX(-6px);}
  75%{transform:translateX(6px);}
}
.shake{animation:shake .28s ease-in-out;}

/* ===== SCREEN 2: MAIN CONTROL PANEL ===== */
.app-wrap{
  max-width:860px;
  margin:0 auto;
  padding:18px 14px 54px;
}
.topbar{
  display:flex;
  justify-content:space-between;
  align-items:center;
  gap:10px;
  margin-bottom:16px;
}
.brand{
  display:flex;
  align-items:center;
  gap:10px;
  font-size:18px;
  font-weight:800;
}
.dot{width:10px;height:10px;border-radius:50%;background:#64748b;flex-shrink:0;}
.dot.on{background:var(--green);box-shadow:0 0 10px var(--green);}
.dot.off{background:var(--orange);}
.id-pill{
  font-size:12px;
  font-weight:700;
  padding:4px 10px;
  border-radius:999px;
  background:#162033;
  border:1px solid var(--line);
  color:#93c5fd;
  letter-spacing:.3px;
}
.top-actions{display:flex;gap:8px;align-items:center;}
.btn{
  border:1px solid var(--line);
  background:var(--card-2);
  color:var(--text);
  padding:8px 13px;
  border-radius:10px;
  cursor:pointer;
  font-size:13px;
  font-weight:600;
  transition:.15s;
}
.btn:hover{border-color:var(--accent);background:#1e2c44;}
.btn.primary{background:var(--accent);border-color:var(--accent);color:#fff;}
.btn.primary:hover{background:var(--accent-h);}
.btn.danger{background:rgba(239,68,68,.12);border-color:rgba(239,68,68,.35);color:#fca5a5;}
.btn.danger:hover{background:rgba(239,68,68,.22);}
.btn.sm{padding:6px 10px;font-size:12px;border-radius:8px;}
.btn.active{background:var(--accent);border-color:var(--accent);color:#fff;}

.card{
  background:var(--card);
  border:1px solid var(--line);
  border-radius:18px;
  padding:16px 18px;
  margin-bottom:14px;
}
.card-title{
  display:flex;
  justify-content:space-between;
  align-items:center;
  margin-bottom:12px;
}
.card-title h2{
  margin:0;
  font-size:12px;
  text-transform:uppercase;
  letter-spacing:.7px;
  color:var(--muted);
}

/* Power row */
.power-row{
  display:flex;
  justify-content:space-between;
  align-items:center;
  gap:14px;
}
.power-info strong{display:block;font-size:16px;margin-bottom:3px;}
.meta{font-size:12.5px;color:var(--muted);word-break:break-word;}
.sw{position:relative;width:54px;height:31px;display:inline-block;flex-shrink:0;}
.sw input{opacity:0;width:0;height:0;}
.sl{position:absolute;inset:0;background:#334155;border-radius:999px;cursor:pointer;transition:.2s;}
.sl:before{content:'';position:absolute;width:25px;height:25px;left:3px;top:3px;background:#fff;border-radius:50%;transition:.2s;box-shadow:0 2px 6px rgba(0,0,0,.3);}
.sw input:checked+.sl{background:var(--green);}
.sw input:checked+.sl:before{transform:translateX(23px);}

/* Source box */
.drop{
  border:2px dashed #314361;
  border-radius:14px;
  padding:22px 14px;
  text-align:center;
  cursor:pointer;
  transition:.18s;
  background:rgba(59,130,246,.04);
}
.drop:hover,.drop.over{border-color:var(--accent);background:rgba(59,130,246,.12);}
.drop strong{display:block;font-size:14px;}
.drop p{margin:5px 0 0;font-size:12px;color:var(--muted);}
.prog-wrap{display:none;margin-top:10px;}
.prog-bar{height:7px;background:#1f2937;border-radius:999px;overflow:hidden;}
.prog-fill{height:100%;width:0%;background:linear-gradient(90deg,#3b82f6,#22c55e);transition:width .1s;}
.prog-txt{font-size:11.5px;color:var(--muted);margin-top:5px;text-align:right;}
.src-bar{
  display:flex;
  justify-content:space-between;
  align-items:center;
  gap:10px;
  margin-top:12px;
  padding:10px 12px;
  border-radius:11px;
  background:#0d1420;
  border:1px solid rgba(255,255,255,.06);
}
.inp-row{display:flex;gap:8px;margin-top:10px;}
.inp-row input{
  flex:1;min-width:0;
  padding:9px 12px;
  border-radius:10px;
  border:1px solid var(--line);
  background:#0b111c;
  color:var(--text);
  font-size:13px;
  outline:none;
}
.inp-row input:focus{border-color:var(--accent);}

/* ===== ADVANCED SECTION: LIVE IPHONE SE PREVIEW + MANUAL GRID ===== */
.adv-grid{
  display:grid;
  grid-template-columns:264px 1fr;
  gap:22px;
  align-items:start;
}
@media (max-width:720px){
  .adv-grid{grid-template-columns:1fr;justify-items:center;}
  .adv-controls{width:100%;}
}

/* iPhone SE 2 Bezel */
.se-col{display:flex;flex-direction:column;align-items:center;width:264px;}
.se-bezel{
  width:254px;
  background:linear-gradient(160deg,#1f2937,#0b0f17);
  border:2px solid #334155;
  border-radius:36px;
  padding:16px 12px 14px;
  box-shadow:0 20px 44px rgba(0,0,0,.55),inset 0 1px 0 rgba(255,255,255,.08);
  user-select:none;
}
.se-top{
  display:flex;
  align-items:center;
  justify-content:center;
  gap:10px;
  margin-bottom:12px;
}
.se-cam{width:8px;height:8px;border-radius:50%;background:#1e3a5f;border:1px solid #334155;}
.se-speaker{width:46px;height:5px;border-radius:999px;background:#0f172a;border:1px solid #273449;}

.se-screen{
  position:relative;
  width:226px;
  aspect-ratio:9 / 16;
  background:#000;
  border-radius:6px;
  overflow:hidden;
  border:1px solid #263245;
  cursor:grab;
  touch-action:none;
}
.se-screen.dragging{cursor:grabbing;}
.se-stage{
  position:absolute;
  inset:0;
  transform-origin:center center;
  will-change:transform;
}
.se-media{
  width:100%;
  height:100%;
  display:block;
  pointer-events:none;
  user-select:none;
  -webkit-user-drag:none;
  transform-origin:center center;
}
.se-empty{
  position:absolute;
  inset:0;
  display:flex;
  flex-direction:column;
  align-items:center;
  justify-content:center;
  padding:16px;
  text-align:center;
  color:#64748b;
  font-size:12.5px;
  pointer-events:none;
}
.se-empty svg{margin-bottom:8px;opacity:.55;}

/* 3x3 Alignment Grid & Center Crosshair */
.se-grid{
  position:absolute;
  inset:0;
  pointer-events:none;
  z-index:4;
  transition:opacity .15s;
}
.se-grid.off{opacity:0;}
.se-grid:before,.se-grid:after{
  content:'';
  position:absolute;
  inset:0;
}
.se-grid:before{
  background:
    linear-gradient(to right,transparent 33.1%,rgba(255,255,255,.32) 33.3%,transparent 33.6%,transparent 66.4%,rgba(255,255,255,.32) 66.6%,transparent 66.9%),
    linear-gradient(to bottom,transparent 33.1%,rgba(255,255,255,.32) 33.3%,transparent 33.6%,transparent 66.4%,rgba(255,255,255,.32) 66.6%,transparent 66.9%);
}
.se-cross{
  position:absolute;
  left:50%;top:50%;
  width:22px;height:22px;
  transform:translate(-50%,-50%);
}
.se-cross:before,.se-cross:after{
  content:'';position:absolute;background:rgba(59,130,246,.9);box-shadow:0 0 4px rgba(0,0,0,.8);
}
.se-cross:before{left:10px;top:0;width:2px;height:22px;}
.se-cross:after{top:10px;left:0;height:2px;width:22px;}

.se-hud{
  position:absolute;
  left:8px;right:8px;bottom:8px;
  z-index:5;
  display:flex;
  justify-content:space-between;
  align-items:center;
  pointer-events:none;
}
.se-badge{
  font-size:10.5px;
  font-weight:700;
  padding:3px 7px;
  border-radius:999px;
  background:rgba(9,13,20,.72);
  border:1px solid rgba(255,255,255,.16);
  color:#e2e8f0;
  backdrop-filter:blur(4px);
}
.se-home{
  width:34px;height:34px;
  margin:12px auto 0;
  border-radius:50%;
  border:2px solid #334155;
  background:#090d14;
}
.se-tools{
  display:flex;
  gap:8px;
  margin-top:10px;
  width:254px;
}
.se-tools .btn{flex:1;text-align:center;}
.se-hint{
  margin-top:7px;
  font-size:11.5px;
  color:var(--muted);
  text-align:center;
}

/* Right Controls Column */
.adv-controls{display:flex;flex-direction:column;gap:14px;}
.ctrl-group label{
  display:flex;
  justify-content:space-between;
  align-items:center;
  font-size:12.5px;
  font-weight:600;
  color:var(--muted);
  margin-bottom:7px;
}
.ctrl-group label span.val{color:var(--text);font-variant-numeric:tabular-nums;}
.zoom-row{display:flex;align-items:center;gap:8px;}
.zoom-row input[type=range]{flex:1;accent-color:var(--accent);cursor:pointer;}
.seg{display:flex;gap:6px;flex-wrap:wrap;}
.seg button{
  flex:1;min-width:56px;
  padding:8px 8px;
  border-radius:9px;
  border:1px solid var(--line);
  background:#0d1420;
  color:var(--muted);
  cursor:pointer;
  font-size:12.5px;
  font-weight:600;
  transition:.12s;
}
.seg button:hover{border-color:#3b82f6;color:var(--text);}
.seg button.active{background:var(--accent);border-color:var(--accent);color:#fff;}

.sync-pill{
  font-size:11.5px;
  color:var(--muted);
  display:flex;
  align-items:center;
  gap:6px;
}
.sync-pill.saving{color:#93c5fd;}
.sync-pill.ok{color:#86efac;}

.toast{
  position:fixed;bottom:20px;left:50%;
  transform:translateX(-50%);
  background:#1e293b;border:1px solid #334155;color:#fff;
  padding:10px 18px;border-radius:999px;
  font-size:13px;font-weight:600;
  opacity:0;pointer-events:none;transition:.22s;z-index:99;
}
.toast.show{opacity:1;}
</style>
</head>
<body>

<!-- SCREEN 1: STRICT DEVICE ID GATE -->
<div id="gateScreen" class="gate-wrap">
  <div id="gateCard" class="gate-card">
    <div class="gate-logo" aria-hidden="true">
      <svg width="30" height="30" viewBox="0 0 64 64" fill="none">
        <circle cx="32" cy="32" r="28" stroke="#e2e8f0" stroke-width="3.5"/>
        <path d="M32 4A28 28 0 0 1 32 60A14 14 0 0 1 32 32A14 14 0 0 0 32 4Z" fill="#e2e8f0"/>
        <circle cx="32" cy="18" r="4.2" fill="#090d14"/>
        <circle cx="32" cy="46" r="4.2" fill="#e2e8f0"/>
      </svg>
    </div>
    <p class="gate-label" data-t="gateLabel">Nhập mã máy</p>
    <form class="gate-form" onsubmit="event.preventDefault();verifyAndEnter();">
      <input id="gateInput" type="text" autocomplete="off" spellcheck="false" placeholder="SE2-XXXX">
      <button id="gateBtn" type="submit" data-t="enterBtn">Truy cập</button>
    </form>
    <div id="gateErr" class="gate-err"></div>
  </div>
</div>

<!-- SCREEN 2: MINIMALIST CONTROL PANEL -->
<div id="appScreen" class="app-wrap hidden">
  <div class="topbar">
    <div class="brand">
      <span id="dot" class="dot"></span>
      <span>VCAM</span>
      <span id="idPill" class="id-pill"></span>
    </div>
    <div class="top-actions">
      <button class="btn sm" onclick="toggleLang()">VI / EN</button>
      <button class="btn sm" data-t="logoutBtn" onclick="logoutDevice()">Thoát</button>
    </div>
  </div>

  <!-- 1. POWER SWITCH -->
  <div class="card">
    <div class="power-row">
      <div class="power-info">
        <strong data-t="powerTitle">Camera ảo</strong>
        <div id="statusMeta" class="meta">—</div>
      </div>
      <label class="sw" title="Bật / Tắt Camera ảo">
        <input id="enSw" type="checkbox" onchange="onToggleEnabled(this.checked)">
        <span class="sl"></span>
      </label>
    </div>
  </div>

  <!-- 2. MEDIA SOURCE -->
  <div class="card">
    <div class="card-title">
      <h2 data-t="sourceTitle">Nguồn Ảnh / Video</h2>
      <span id="resMeta" class="meta">—</span>
    </div>
    <div id="drop" class="drop" onclick="document.getElementById('fileIn').click()">
      <strong data-t="dropMain">Chọn hoặc kéo thả Ảnh / Video vào đây</strong>
      <p data-t="dropSub">MP4, MOV, JPG, PNG, HEIC, WEBP (&lt; 100 MB)</p>
      <input id="fileIn" type="file" accept="video/*,image/*,.mov,.mp4,.heic" style="display:none">
    </div>
    <div id="progWrap" class="prog-wrap">
      <div class="prog-bar"><div id="progFill" class="prog-fill"></div></div>
      <div id="progTxt" class="prog-txt">0%</div>
    </div>
    <div id="srcBar" class="src-bar hidden">
      <span id="srcText" class="meta">—</span>
      <button class="btn sm danger" data-t="clearBtn" onclick="clearSrc()">Xóa nguồn</button>
    </div>
    <div class="inp-row">
      <input id="streamIn" type="text" placeholder="https://example.com/live.m3u8">
      <button class="btn primary" data-t="useUrlBtn" onclick="applyStream()">Dùng URL</button>
    </div>
  </div>

  <!-- 3. ADVANCED PREVIEW & GRID (ONLY VISIBLE WHEN VIRTUAL CAMERA IS ON) -->
  <div id="advCard" class="card hidden">
    <div class="card-title">
      <h2 data-t="advTitle">Tùy chỉnh nâng cao — Xem trước iPhone SE</h2>
      <span id="syncPill" class="sync-pill"></span>
    </div>

    <div class="adv-grid">
      <!-- Left: iPhone SE Live Preview with 3x3 Draggable Grid -->
      <div class="se-col">
        <div class="se-bezel">
          <div class="se-top">
            <span class="se-cam"></span>
            <span class="se-speaker"></span>
          </div>
          <div id="seScreen" class="se-screen">
            <div id="seStage" class="se-stage">
              <img id="seImg" class="se-media hidden" alt="">
              <video id="seVid" class="se-media hidden" autoplay loop muted playsinline></video>
            </div>
            <div id="seEmpty" class="se-empty">
              <svg width="32" height="32" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6">
                <rect x="3" y="5" width="18" height="14" rx="2"/>
                <circle cx="8.5" cy="10.5" r="1.5"/>
                <path d="M21 15l-5-5L5 19"/>
              </svg>
              <span id="seEmptyTxt">Chưa có ảnh/video</span>
            </div>
            <div id="seGrid" class="se-grid"><div class="se-cross"></div></div>
            <div class="se-hud">
              <span id="seZoomBadge" class="se-badge">100%</span>
              <span id="sePosBadge" class="se-badge">X:0 Y:0</span>
            </div>
          </div>
          <div class="se-home"></div>
        </div>

        <div class="se-tools">
          <button id="gridBtn" class="btn sm active" data-t="gridBtn" onclick="toggleGrid()">Lưới 3×3</button>
          <button class="btn sm" data-t="resetBtn" onclick="resetTransform()">Đặt lại tâm</button>
        </div>
        <div class="se-hint" data-t="dragHint">Kéo ảnh trong khung để căn • Cuộn chuột để thu phóng</div>
      </div>

      <!-- Right: Zoom, Scale, Rotation, Mirror -->
      <div class="adv-controls">
        <div class="ctrl-group">
          <label><span data-t="zoomLabel">Thu phóng (Zoom)</span><span id="zoomVal" class="val">100%</span></label>
          <div class="zoom-row">
            <button class="btn sm" onclick="stepZoom(-0.1)">−</button>
            <input id="zoomRange" type="range" min="50" max="300" step="1" value="100" oninput="onZoomSlide(this.value)">
            <button class="btn sm" onclick="stepZoom(0.1)">+</button>
          </div>
        </div>

        <div class="ctrl-group">
          <label><span data-t="scaleLabel">Chế độ khung hình</span></label>
          <div class="seg" id="segScale"></div>
        </div>

        <div class="ctrl-group">
          <label><span data-t="rotLabel">Xoay khung hình</span></label>
          <div class="seg" id="segRot"></div>
        </div>

        <div class="ctrl-group">
          <label><span data-t="mirrorLabel">Lật ảnh (Mirror)</span></label>
          <div class="seg" id="segMir"></div>
        </div>
      </div>
    </div>
  </div>
</div>

<div id="toast" class="toast"></div>

<script>
let lang = localStorage.getItem('vcam_lang') || 'vi';
let devId = '';
let isOnline = false;
let showGrid = true;
let localPreviewUrl = '';
let localPreviewType = 0; // 1=video, 2=image
let loadedMediaVersion = -1;
let isDragging = false;
let dragStartX = 0, dragStartY = 0, dragOrigOffX = 0, dragOrigOffY = 0;
let localDirtyUntil = 0;
let syncTimer = null;
let pollTimer = null;

let S = {
  enabled: false,
  sourceType: 0,
  hasMedia: false,
  mediaName: '',
  mediaVersion: 0,
  streamURL: '',
  scaleMode: 0,
  rotationMode: 0,
  mirrorMode: 0,
  zoom: 1,
  offsetX: 0,
  offsetY: 0,
  cameraPosition: 'idle',
  targetWidth: 0,
  targetHeight: 0,
  pixelFormat: 'N/A'
};

const T = {
  vi: {
    gateLabel: 'Nhập mã máy',
    enterBtn: 'Truy cập',
    checking: 'Đang kiểm tra...',
    needCode: 'Vui lòng nhập mã máy.',
    notFound: 'Mã máy không đúng hoặc iPhone chưa bật chế độ Online.',
    netErr: 'Không kết nối được máy chủ.',
    logoutBtn: 'Thoát',
    powerTitle: 'Camera ảo',
    sourceTitle: 'Nguồn Ảnh / Video',
    dropMain: 'Chọn hoặc kéo thả Ảnh / Video vào đây',
    dropSub: 'MP4, MOV, JPG, PNG, HEIC, WEBP (< 100 MB)',
    clearBtn: 'Xóa nguồn',
    useUrlBtn: 'Dùng URL',
    advTitle: 'Tùy chỉnh nâng cao — Xem trước iPhone SE',
    gridBtn: 'Lưới 3×3',
    resetBtn: 'Đặt lại tâm',
    dragHint: 'Kéo ảnh trong khung để căn • Cuộn chuột để thu phóng',
    zoomLabel: 'Thu phóng (Zoom)',
    scaleLabel: 'Chế độ khung hình',
    rotLabel: 'Xoay khung hình',
    mirrorLabel: 'Lật ảnh (Mirror)',
    scales: ['Cắt vừa', 'Vừa khung', 'Kéo giãn'],
    rots: ['Tự động', '0°', '90°', '180°', '270°'],
    mirs: ['Tự động', 'Tắt', 'Ngang', 'Dọc'],
    online: 'iPhone đang Online',
    offline: 'Đang chờ iPhone...',
    front: 'Cam trước',
    back: 'Cam sau',
    idle: 'Cam nghỉ',
    emptyMedia: 'Chưa có ảnh/video',
    streamActive: 'Đang phát Stream URL',
    uploading: 'Đang tải lên...',
    sentOk: 'Đã gửi lên iPhone!',
    cleared: 'Đã xóa nguồn',
    saving: 'Đang đồng bộ...',
    synced: 'Đã đồng bộ iPhone'
  },
  en: {
    gateLabel: 'Enter Device ID',
    enterBtn: 'Access',
    checking: 'Verifying...',
    needCode: 'Please enter a Device ID.',
    notFound: 'Invalid Device ID or iPhone has not connected in Online mode yet.',
    netErr: 'Server connection error.',
    logoutBtn: 'Exit',
    powerTitle: 'Virtual Camera',
    sourceTitle: 'Image / Video Source',
    dropMain: 'Click or drag & drop Image / Video here',
    dropSub: 'MP4, MOV, JPG, PNG, HEIC, WEBP (< 100 MB)',
    clearBtn: 'Clear',
    useUrlBtn: 'Use URL',
    advTitle: 'Advanced — iPhone SE Live Preview',
    gridBtn: '3×3 Grid',
    resetBtn: 'Reset Center',
    dragHint: 'Drag inside screen to align • Scroll to zoom',
    zoomLabel: 'Zoom',
    scaleLabel: 'Scale Mode',
    rotLabel: 'Rotation',
    mirrorLabel: 'Mirror / Flip',
    scales: ['Fill', 'Fit', 'Stretch'],
    rots: ['Auto', '0°', '90°', '180°', '270°'],
    mirs: ['Auto', 'Off', 'H-Flip', 'V-Flip'],
    online: 'iPhone Online',
    offline: 'Waiting for iPhone...',
    front: 'Front Cam',
    back: 'Back Cam',
    idle: 'Idle',
    emptyMedia: 'No image/video yet',
    streamActive: 'Live Stream URL Active',
    uploading: 'Uploading...',
    sentOk: 'Sent to iPhone!',
    cleared: 'Source cleared',
    saving: 'Syncing...',
    synced: 'Synced to iPhone'
  }
};

const L = () => T[lang] || T.vi;

function toast(msg) {
  const el = document.getElementById('toast');
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(el._t);
  el._t = setTimeout(() => el.classList.remove('show'), 2400);
}

function toggleLang() {
  lang = lang === 'vi' ? 'en' : 'vi';
  localStorage.setItem('vcam_lang', lang);
  render();
}

function setSyncState(mode) {
  const el = document.getElementById('syncPill');
  if (!el) return;
  if (mode === 'saving') {
    el.className = 'sync-pill saving';
    el.textContent = L().saving;
  } else if (mode === 'ok') {
    el.className = 'sync-pill ok';
    el.textContent = L().synced;
  } else {
    el.className = 'sync-pill';
    el.textContent = '';
  }
}

function shakeGate(msg) {
  const err = document.getElementById('gateErr');
  const card = document.getElementById('gateCard');
  err.textContent = msg;
  card.classList.remove('shake');
  void card.offsetWidth;
  card.classList.add('shake');
}

async function verifyDeviceId(code) {
  const clean = String(code || '').trim().replace(/[^a-zA-Z0-9_-]/g, '');
  if (!clean) return { ok: false, reason: 'empty' };
  try {
    const r = await fetch('/api/device/' + encodeURIComponent(clean) + '/verify');
    if (r.status === 404) return { ok: false, reason: 'notfound' };
    const d = await r.json();
    if (d && d.ok && d.exists) return { ok: true, id: clean, online: !!d.online, state: d.state };
    return { ok: false, reason: 'notfound' };
  } catch (e) {
    return { ok: false, reason: 'network' };
  }
}

async function verifyAndEnter() {
  const inp = document.getElementById('gateInput');
  const btn = document.getElementById('gateBtn');
  const err = document.getElementById('gateErr');
  err.textContent = '';

  const raw = inp.value.trim();
  if (!raw) {
    shakeGate(L().needCode);
    inp.focus();
    return;
  }

  btn.disabled = true;
  btn.textContent = L().checking;
  const res = await verifyDeviceId(raw);
  btn.disabled = false;
  btn.textContent = L().enterBtn;

  if (!res.ok) {
    shakeGate(res.reason === 'network' ? L().netErr : L().notFound);
    inp.focus();
    inp.select();
    return;
  }

  enterApp(res.id, res.online, res.state);
}

function enterApp(id, online, state) {
  devId = id;
  isOnline = online;
  S = { ...S, ...state };
  localStorage.setItem('vcam_devId', devId);
  loadedMediaVersion = -1;
  document.getElementById('gateScreen').classList.add('hidden');
  document.getElementById('appScreen').classList.remove('hidden');
  document.getElementById('idPill').textContent = devId;
  if (S.streamURL) document.getElementById('streamIn').value = S.streamURL;
  render();
  refreshPreviewSource(true);
  clearInterval(pollTimer);
  pollTimer = setInterval(fetchStatus, 4000);
}

function logoutDevice() {
  clearInterval(pollTimer);
  clearTimeout(syncTimer);
  devId = '';
  localStorage.removeItem('vcam_devId');
  if (localPreviewUrl) {
    URL.revokeObjectURL(localPreviewUrl);
    localPreviewUrl = '';
    localPreviewType = 0;
  }
  loadedMediaVersion = -1;
  document.getElementById('appScreen').classList.add('hidden');
  document.getElementById('gateScreen').classList.remove('hidden');
  document.getElementById('gateErr').textContent = '';
  document.getElementById('gateInput').value = '';
  document.getElementById('gateInput').focus();
}

function renderSeg(id, items, cur, key) {
  const el = document.getElementById(id);
  el.innerHTML = '';
  items.forEach((txt, i) => {
    const b = document.createElement('button');
    b.textContent = txt;
    if (i === cur) b.className = 'active';
    b.onclick = () => {
      S[key] = i;
      localDirtyUntil = Date.now() + 2500;
      render();
      pushConfigNow({ [key]: i });
    };
    el.appendChild(b);
  });
}

function applyPreviewTransform() {
  const stage = document.getElementById('seStage');
  const img = document.getElementById('seImg');
  const vid = document.getElementById('seVid');

  const zoom = Math.max(0.5, Math.min(3.0, Number(S.zoom) || 1));
  const ox = Math.max(-0.85, Math.min(0.85, Number(S.offsetX) || 0));
  const oy = Math.max(-0.85, Math.min(0.85, Number(S.offsetY) || 0));

  stage.style.transform = 'translate(' + (ox * 100).toFixed(2) + '%, ' + (oy * 100).toFixed(2) + '%) scale(' + zoom.toFixed(3) + ')';

  const fitMap = ['cover', 'contain', 'fill'];
  const fit = fitMap[S.scaleMode || 0] || 'cover';

  const rotMap = [0, 0, 90, 180, 270];
  const rotDeg = rotMap[S.rotationMode || 0] || 0;

  let sx = 1, sy = 1;
  if (S.mirrorMode === 2) sx = -1;
  else if (S.mirrorMode === 3) sy = -1;

  const mediaTransform = 'rotate(' + rotDeg + 'deg) scale(' + sx + ',' + sy + ')';

  [img, vid].forEach(el => {
    el.style.objectFit = fit;
    el.style.transform = mediaTransform;
  });

  const pct = Math.round(zoom * 100);
  document.getElementById('zoomVal').textContent = pct + '%';
  document.getElementById('zoomRange').value = pct;
  document.getElementById('seZoomBadge').textContent = pct + '%';
  document.getElementById('sePosBadge').textContent = 'X:' + Math.round(ox * 100) + ' Y:' + Math.round(oy * 100);
}

function refreshPreviewSource(force) {
  const img = document.getElementById('seImg');
  const vid = document.getElementById('seVid');
  const empty = document.getElementById('seEmpty');
  const emptyTxt = document.getElementById('seEmptyTxt');

  // Prefer instant local blob right after upload
  if (localPreviewUrl && (localPreviewType === 1 || localPreviewType === 2)) {
    empty.classList.add('hidden');
    if (localPreviewType === 2) {
      vid.classList.add('hidden');
      vid.pause();
      if (img.src !== localPreviewUrl) img.src = localPreviewUrl;
      img.classList.remove('hidden');
    } else {
      img.classList.add('hidden');
      if (vid.src !== localPreviewUrl) {
        vid.src = localPreviewUrl;
        vid.play().catch(() => {});
      }
      vid.classList.remove('hidden');
    }
    return;
  }

  if (S.hasMedia && (S.sourceType === 1 || S.sourceType === 2)) {
    empty.classList.add('hidden');
    const url = '/api/device/' + encodeURIComponent(devId) + '/media?v=' + (S.mediaVersion || 0);
    if (force || loadedMediaVersion !== S.mediaVersion) {
      loadedMediaVersion = S.mediaVersion;
      if (S.sourceType === 2) {
        vid.classList.add('hidden');
        vid.pause();
        vid.removeAttribute('src');
        img.src = url;
        img.classList.remove('hidden');
      } else {
        img.classList.add('hidden');
        img.removeAttribute('src');
        vid.src = url;
        vid.classList.remove('hidden');
        vid.play().catch(() => {});
      }
    }
    return;
  }

  // Stream URL or No source
  img.classList.add('hidden');
  vid.classList.add('hidden');
  vid.pause();
  empty.classList.remove('hidden');
  emptyTxt.textContent = S.sourceType === 3 && S.streamURL ? L().streamActive : L().emptyMedia;
}

function render() {
  const l = L();
  document.querySelectorAll('[data-t]').forEach(el => {
    const k = el.getAttribute('data-t');
    if (l[k]) el.textContent = l[k];
  });

  if (!devId) return;

  const dot = document.getElementById('dot');
  dot.className = 'dot ' + (isOnline ? 'on' : 'off');

  const cam = S.cameraPosition === 'front' ? l.front : (S.cameraPosition === 'back' ? l.back : l.idle);
  document.getElementById('statusMeta').textContent = (isOnline ? l.online : l.offline) + ' • ' + cam;
  document.getElementById('resMeta').textContent = S.targetWidth > 0 ? (S.targetWidth + '×' + S.targetHeight) : '9:16 SE';

  document.getElementById('enSw').checked = !!S.enabled;

  const hasAnySrc = !!(S.mediaName || S.streamURL);
  document.getElementById('srcBar').classList.toggle('hidden', !hasAnySrc);
  document.getElementById('srcText').textContent = S.mediaName || S.streamURL || '';

  // Key requirement: Advanced preview & controls appear ONLY when Virtual Camera is ON
  const advCard = document.getElementById('advCard');
  advCard.classList.toggle('hidden', !S.enabled);

  document.getElementById('seGrid').classList.toggle('off', !showGrid);
  document.getElementById('gridBtn').classList.toggle('active', showGrid);

  renderSeg('segScale', l.scales, S.scaleMode || 0, 'scaleMode');
  renderSeg('segRot', l.rots, S.rotationMode || 0, 'rotationMode');
  renderSeg('segMir', l.mirs, S.mirrorMode || 0, 'mirrorMode');

  applyPreviewTransform();
  if (S.enabled) refreshPreviewSource(false);
}

function toggleGrid() {
  showGrid = !showGrid;
  document.getElementById('seGrid').classList.toggle('off', !showGrid);
  document.getElementById('gridBtn').classList.toggle('active', showGrid);
}

function onToggleEnabled(val) {
  S.enabled = !!val;
  localDirtyUntil = Date.now() + 2500;
  render();
  if (S.enabled) refreshPreviewSource(true);
  pushConfigNow({ enabled: S.enabled });
}

function scheduleTransformSync() {
  localDirtyUntil = Date.now() + 2500;
  setSyncState('saving');
  clearTimeout(syncTimer);
  syncTimer = setTimeout(() => {
    pushConfigNow({
      zoom: Number(S.zoom) || 1,
      offsetX: Number(S.offsetX) || 0,
      offsetY: Number(S.offsetY) || 0
    });
  }, 220);
}

function onZoomSlide(pctVal) {
  S.zoom = Math.max(0.5, Math.min(3.0, Number(pctVal) / 100));
  applyPreviewTransform();
  scheduleTransformSync();
}

function stepZoom(delta) {
  S.zoom = Math.max(0.5, Math.min(3.0, Math.round(((Number(S.zoom) || 1) + delta) * 100) / 100));
  applyPreviewTransform();
  scheduleTransformSync();
}

function resetTransform() {
  S.zoom = 1;
  S.offsetX = 0;
  S.offsetY = 0;
  localDirtyUntil = Date.now() + 2500;
  applyPreviewTransform();
  pushConfigNow({ zoom: 1, offsetX: 0, offsetY: 0 });
}

async function pushConfigNow(payload) {
  if (!devId) return;
  setSyncState('saving');
  try {
    const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/config', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });
    const d = await r.json();
    if (d && d.ok) {
      isOnline = !!d.online;
      if (Date.now() > localDirtyUntil - 1500) {
        S = { ...S, ...d.state };
      }
      setSyncState('ok');
    }
  } catch (e) {
    setSyncState('');
  }
}

async function fetchStatus() {
  if (!devId || isDragging) return;
  try {
    const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/state');
    const d = await r.json();
    if (!d || !d.ok) return;
    isOnline = !!d.online;
    if (Date.now() < localDirtyUntil) {
      // Keep local interactive controls undisturbed; only refresh telemetry
      S.cameraPosition = d.state.cameraPosition;
      S.targetWidth = d.state.targetWidth;
      S.targetHeight = d.state.targetHeight;
      S.pixelFormat = d.state.pixelFormat;
    } else {
      const mediaChanged = d.state.mediaVersion !== S.mediaVersion;
      if (mediaChanged && localPreviewUrl) {
        URL.revokeObjectURL(localPreviewUrl);
        localPreviewUrl = '';
        localPreviewType = 0;
      }
      S = { ...S, ...d.state };
    }
    render();
  } catch (e) {}
}

async function clearSrc() {
  if (!devId) return;
  const r = await fetch('/api/device/' + encodeURIComponent(devId) + '/clear', { method: 'POST' });
  const d = await r.json();
  if (d && d.ok) {
    if (localPreviewUrl) {
      URL.revokeObjectURL(localPreviewUrl);
      localPreviewUrl = '';
      localPreviewType = 0;
    }
    loadedMediaVersion = -1;
    S = { ...S, ...d.state };
    document.getElementById('streamIn').value = '';
    render();
    refreshPreviewSource(true);
    toast(L().cleared);
  }
}

async function applyStream() {
  if (!devId) return;
  const url = document.getElementById('streamIn').value.trim();
  if (!url) return;
  if (localPreviewUrl) {
    URL.revokeObjectURL(localPreviewUrl);
    localPreviewUrl = '';
    localPreviewType = 0;
  }
  S.streamURL = url;
  S.sourceType = 3;
  S.enabled = true;
  localDirtyUntil = Date.now() + 2500;
  render();
  refreshPreviewSource(true);
  await pushConfigNow({ streamURL: url, enabled: true });
  toast(L().sentOk);
}

function uploadFile(file) {
  if (!file || !devId) return;
  const ext = (file.name.split('.').pop() || '').toLowerCase();
  const isImg = file.type.startsWith('image/') || ['jpg', 'jpeg', 'png', 'heic', 'heif', 'webp'].includes(ext);
  const type = isImg ? 'image' : 'video';

  // Instant local preview inside the iPhone SE frame
  if (localPreviewUrl) URL.revokeObjectURL(localPreviewUrl);
  localPreviewUrl = URL.createObjectURL(file);
  localPreviewType = isImg ? 2 : 1;

  const pw = document.getElementById('progWrap');
  const pf = document.getElementById('progFill');
  const pt = document.getElementById('progTxt');
  pw.style.display = 'block';
  pf.style.width = '0%';
  pt.textContent = L().uploading + ' 0%';

  const xhr = new XMLHttpRequest();
  xhr.open('POST', '/api/device/' + encodeURIComponent(devId) + '/upload?type=' + type + '&ext=' + encodeURIComponent(ext) + '&name=' + encodeURIComponent(file.name));
  xhr.setRequestHeader('Content-Type', 'application/octet-stream');
  xhr.upload.onprogress = e => {
    if (e.lengthComputable) {
      const p = Math.round(e.loaded * 100 / e.total);
      pf.style.width = p + '%';
      pt.textContent = L().uploading + ' ' + p + '% (' + (e.loaded / 1048576).toFixed(1) + '/' + (e.total / 1048576).toFixed(1) + ' MB)';
    }
  };
  xhr.onload = () => {
    try {
      const d = JSON.parse(xhr.responseText);
      if (d && d.ok) {
        S = { ...S, ...d.state };
        loadedMediaVersion = S.mediaVersion;
        localDirtyUntil = Date.now() + 2500;
        render();
        refreshPreviewSource(true);
        toast(L().sentOk);
      } else {
        toast('Error: ' + (d && d.error ? d.error : xhr.status));
      }
    } catch (e) {
      toast('Error: ' + xhr.status);
    }
    setTimeout(() => { pw.style.display = 'none'; }, 900);
  };
  xhr.onerror = () => {
    toast(L().netErr);
    pw.style.display = 'none';
  };
  xhr.send(file);
}

// Drag & Drop Upload
const drop = document.getElementById('drop');
const fi = document.getElementById('fileIn');
fi.onchange = () => { if (fi.files[0]) uploadFile(fi.files[0]); fi.value = ''; };
drop.ondragover = e => { e.preventDefault(); drop.classList.add('over'); };
drop.ondragleave = () => drop.classList.remove('over');
drop.ondrop = e => {
  e.preventDefault();
  drop.classList.remove('over');
  if (e.dataTransfer.files[0]) uploadFile(e.dataTransfer.files[0]);
};

// Direct Drag-to-Pan + Scroll-to-Zoom + Double-click Reset on iPhone SE Screen
const seScreen = document.getElementById('seScreen');
seScreen.addEventListener('pointerdown', e => {
  isDragging = true;
  seScreen.classList.add('dragging');
  seScreen.setPointerCapture(e.pointerId);
  dragStartX = e.clientX;
  dragStartY = e.clientY;
  dragOrigOffX = Number(S.offsetX) || 0;
  dragOrigOffY = Number(S.offsetY) || 0;
});
seScreen.addEventListener('pointermove', e => {
  if (!isDragging) return;
  const rect = seScreen.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return;
  const dx = (e.clientX - dragStartX) / rect.width;
  const dy = (e.clientY - dragStartY) / rect.height;
  S.offsetX = Math.max(-0.85, Math.min(0.85, Math.round((dragOrigOffX + dx) * 1000) / 1000));
  S.offsetY = Math.max(-0.85, Math.min(0.85, Math.round((dragOrigOffY + dy) * 1000) / 1000));
  applyPreviewTransform();
  scheduleTransformSync();
});
function endDrag(e) {
  if (!isDragging) return;
  isDragging = false;
  seScreen.classList.remove('dragging');
  try { seScreen.releasePointerCapture(e.pointerId); } catch (_) {}
}
seScreen.addEventListener('pointerup', endDrag);
seScreen.addEventListener('pointercancel', endDrag);
seScreen.addEventListener('wheel', e => {
  e.preventDefault();
  const step = e.deltaY < 0 ? 0.08 : -0.08;
  stepZoom(step);
}, { passive: false });
seScreen.addEventListener('dblclick', () => resetTransform());

// Boot: check ?id= or remembered Device ID (strictly verified on server)
(async function boot() {
  render();
  const qsId = new URLSearchParams(location.search).get('id');
  const saved = qsId || localStorage.getItem('vcam_devId') || '';
  if (saved) {
    document.getElementById('gateInput').value = saved;
    const res = await verifyDeviceId(saved);
    if (res.ok) {
      enterApp(res.id, res.online, res.state);
      return;
    }
    localStorage.removeItem('vcam_devId');
    if (qsId) shakeGate(L().notFound);
  }
  document.getElementById('gateInput').focus();
})();
</script>
</body>
</html>`;

// Re:PIUM 공통: Supabase RPC 호출, 사진 압축·업로드
const SU = 'https://dvlrzbckneucpvlacdll.supabase.co';
const SK = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImR2bHJ6YmNrbmV1Y3B2bGFjZGxsIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzQ5ODE0OTUsImV4cCI6MjA5MDU1NzQ5NX0.ofzGfyjndiT-FAIcG9TCFtUSXsagTBYOnhsP91vx0sE';
const HDR = { apikey: SK, Authorization: 'Bearer ' + SK };

async function rpc(name, args = {}) {
  const r = await fetch(`${SU}/rest/v1/rpc/${name}`, {
    method: 'POST', headers: { ...HDR, 'Content-Type': 'application/json' }, body: JSON.stringify(args)
  });
  const t = await r.text();
  const j = t ? JSON.parse(t) : null;
  if (!r.ok) throw new Error(j?.message || '요청 실패');
  return j;
}

const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

// 사진 압축: 긴 변 max(px), 목표 용량 target(byte) 이하 WebP. square=true면 가운데 정사각 자르기.
// 캔버스로 다시 그리므로 위치정보(EXIF)는 남지 않는다.
async function decodeImage(file) {
  const heic = /heic|heif/i.test(file.type) || /\.hei[cf]$/i.test(file.name);
  try {
    return await createImageBitmap(file, { imageOrientation: 'from-image' });
  } catch (e) {
    if (!heic) throw new Error('이미지를 읽을 수 없습니다.');
    if (!window.heic2any) await new Promise((ok, no) => {
      const s = document.createElement('script');
      s.src = 'https://cdn.jsdelivr.net/npm/heic2any@0.0.4/dist/heic2any.min.js';
      s.onload = ok; s.onerror = () => no(new Error('아이폰 사진 변환기를 불러오지 못했습니다.'));
      document.head.appendChild(s);
    });
    const jpg = await window.heic2any({ blob: file, toType: 'image/jpeg', quality: 0.9 });
    return await createImageBitmap(jpg);
  }
}

async function compressImage(file, { max = 1600, target = 300 * 1024, square = false } = {}) {
  const img = file instanceof Blob ? await decodeImage(file) : file;
  let sx = 0, sy = 0, sw = img.width, sh = img.height;
  if (square) { const s = Math.min(sw, sh); sx = (sw - s) / 2; sy = (sh - s) / 2; sw = sh = s; }
  let scale = Math.min(1, max / Math.max(sw, sh));
  const canvas = document.createElement('canvas'), ctx = canvas.getContext('2d');
  const enc = (type, q) => new Promise(r => canvas.toBlob(r, type, q));
  for (let round = 0; round < 6; round++) {
    canvas.width = Math.round(sw * scale); canvas.height = Math.round(sh * scale);
    ctx.drawImage(img, sx, sy, sw, sh, 0, 0, canvas.width, canvas.height);
    for (let q = 0.82; q >= 0.5; q -= 0.08) {
      let b = await enc('image/webp', q);
      if (!b || b.type !== 'image/webp') b = await enc('image/jpeg', q);
      if (b.size <= target) return b;
    }
    scale *= 0.82;
  }
  throw new Error('사진을 충분히 줄이지 못했습니다. 다른 사진을 골라 주세요.');
}

async function uploadPhoto(blob, folder) {
  const ext = blob.type === 'image/webp' ? 'webp' : 'jpg';
  const path = `${folder}/${crypto.randomUUID()}.${ext}`;
  const r = await fetch(`${SU}/storage/v1/object/rp-photos/${path}`, {
    method: 'POST', headers: { ...HDR, 'Content-Type': blob.type, 'x-upsert': 'false' }, body: blob
  });
  if (!r.ok) throw new Error('사진 업로드 실패 (' + r.status + ')');
  return `${SU}/storage/v1/object/public/rp-photos/${path}`;
}

const kb = n => Math.round(n / 1024) + 'KB';

// ── 사진 맞추기(자르기·확대·이동) ──
// 틀(aspect) 안에서 끌어 옮기고, 막대·휠·두 손가락으로 확대한다. 취소하면 null.
function cropEditor(src, { aspect = 3 / 4, rect = null } = {}) {
  return new Promise(done => {
    const w = document.createElement('div'); w.className = 'modal';
    w.innerHTML = `<div role="dialog" aria-modal="true" aria-label="사진 맞추기" style="max-width:420px">
      <h2>사진 맞추기</h2><p class="note" style="margin:0 0 14px">사진을 끌어 옮기고, 아래 막대나 두 손가락으로 확대·축소합니다.</p>
      <div class="crop"><canvas></canvas></div>
      <div class="crop-zoom"><span aria-hidden="true">−</span><input type="range" min="1" max="4" step="0.01" value="1" aria-label="확대"><span aria-hidden="true">+</span></div>
      <div class="bar" style="margin:16px 0 0;justify-content:flex-end"><button class="btn" type="button" data-x>취소</button><button class="btn pri" type="button" data-ok>적용</button></div></div>`;
    document.body.append(w);
    const box = w.querySelector('.crop'), cv = box.querySelector('canvas'), zr = w.querySelector('input[type=range]');
    box.style.aspectRatio = aspect;
    const iw = src.width, ih = src.height;
    cv.width = iw; cv.height = ih; cv.getContext('2d').drawImage(src, 0, 0);
    const W = box.clientWidth, H = box.clientHeight, base = Math.max(W / iw, H / ih);
    let z = 1, x = (W - iw * base) / 2, y = (H - ih * base) / 2;
    if (rect) { z = Math.min(4, Math.max(1, W / (rect.w * iw) / base)); x = -rect.l * iw * base * z; y = -rect.t * ih * base * z; }
    const draw = () => {
      const k = base * z;
      x = Math.min(0, Math.max(W - iw * k, x)); y = Math.min(0, Math.max(H - ih * k, y));
      cv.style.width = iw * k + 'px'; cv.style.height = ih * k + 'px'; cv.style.transform = `translate(${x}px,${y}px)`; zr.value = z;
    };
    const zoomAt = (nz, px, py) => { nz = Math.min(4, Math.max(1, nz)); const r = nz / z; x = px - (px - x) * r; y = py - (py - y) * r; z = nz; draw(); };
    draw();
    zr.oninput = () => zoomAt(+zr.value, W / 2, H / 2);
    box.addEventListener('wheel', e => { e.preventDefault(); const b = box.getBoundingClientRect(); zoomAt(z * Math.exp(-e.deltaY * 0.002), e.clientX - b.left, e.clientY - b.top); }, { passive: false });
    const pts = new Map(); let last = null;
    const state = () => { const b = box.getBoundingClientRect(), p = [...pts.values()];
      const mx = p.reduce((s, q) => s + q.x, 0) / p.length - b.left, my = p.reduce((s, q) => s + q.y, 0) / p.length - b.top;
      return { mx, my, d: p.length > 1 ? Math.hypot(p[0].x - p[1].x, p[0].y - p[1].y) : 0, n: p.length }; };
    box.onpointerdown = e => { box.setPointerCapture(e.pointerId); pts.set(e.pointerId, { x: e.clientX, y: e.clientY }); last = state(); };
    box.onpointermove = e => {
      if (!pts.has(e.pointerId)) return; pts.set(e.pointerId, { x: e.clientX, y: e.clientY });
      const s = state(); if (last && s.n === last.n) { x += s.mx - last.mx; y += s.my - last.my; if (s.n > 1 && last.d) zoomAt(z * s.d / last.d, s.mx, s.my); else draw(); } last = s;
    };
    box.onpointerup = box.onpointercancel = e => { pts.delete(e.pointerId); last = pts.size ? state() : null; };
    const close = v => { w.remove(); done(v); };
    w.querySelector('[data-x]').onclick = () => close(null);
    w.querySelector('[data-ok]').onclick = () => {
      const k = base * z, r = { l: -x / (iw * k), t: -y / (ih * k), w: W / (iw * k) };
      const sw = r.w * iw, sh = sw / aspect, ow = Math.round(Math.min(600, sw)), oh = Math.round(ow / aspect);
      const out = document.createElement('canvas'); out.width = ow; out.height = oh;
      out.getContext('2d').drawImage(src, r.l * iw, r.t * ih, sw, sh, 0, 0, ow, oh);
      close({ canvas: out, rect: r });
    };
  });
}

// 프로필 사진 URL 뒤에 원본 위치와 자른 범위를 붙여 둔다: 자른사진#src=원본&r=l,t,w
const photoSrcOf = u => {
  const m = /#src=([^&]+)(?:&r=([\d.,-]+))?/.exec(u || '');
  if (!m) return null; const r = m[2] ? m[2].split(',').map(Number) : null;
  return { src: decodeURIComponent(m[1]), rect: r && r.length === 3 ? { l: r[0], t: r[1], w: r[2] } : null };
};
const photoUrlWith = (crop, src, r) => `${crop}#src=${encodeURIComponent(src)}&r=${[r.l, r.t, r.w].map(n => n.toFixed(4)).join(',')}`;

// 새 파일이면 원본(1600px)을 따로 올려 두고, 기존 사진이면 그 원본에서 다시 자른다
async function editProfilePhoto({ file, current, folder, note = () => {} }) {
  let srcBlob = null, srcUrl, rect = null, src;
  if (file) { note('사진을 읽는 중…'); srcBlob = await compressImage(file, { max: 1600, target: 300 * 1024 }); src = await decodeImage(srcBlob); }
  else {
    const p = photoSrcOf(current); srcUrl = p ? p.src : current.split('#')[0]; rect = p?.rect || null;
    note('사진을 불러오는 중…'); const r = await fetch(srcUrl); if (!r.ok) throw new Error('사진을 불러오지 못했습니다.'); src = await decodeImage(await r.blob());
  }
  note('');
  const c = await cropEditor(src, { aspect: 3 / 4, rect }); if (!c) return null;
  note('올리는 중…');
  if (srcBlob) srcUrl = await uploadPhoto(srcBlob, folder);
  const out = await compressImage(c.canvas, { max: 800, target: 150 * 1024 });
  return { url: photoUrlWith(await uploadPhoto(out, folder), srcUrl, c.rect), size: out.size };
}

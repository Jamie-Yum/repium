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
  const img = await decodeImage(file);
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

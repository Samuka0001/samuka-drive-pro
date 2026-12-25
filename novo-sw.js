// Abre o app sem internet e transmite vídeos do Drive em partes, sem baixar o arquivo inteiro.
const CACHE = 'samuka-novo-4';
const SHELL = ['novo.html', 'novo.webmanifest', 'novo-icon.png', 'transcribe.js', 'vendor/media.mjs'].map(x => new URL(x, self.location).href);
const STREAM = new URL('novo-stream/', self.location).pathname;

self.addEventListener('install', e => e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting())));
self.addEventListener('activate', e => e.waitUntil(
  caches.keys().then(ks => Promise.all(ks.filter(k => k.startsWith('samuka-novo-') && k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim())
));

// O token fica só na página; o worker pede quando precisa e não guarda.
async function askToken(clientId, stale) {
  // O Safari às vezes não informa qual página pediu o vídeo.
  const client = (clientId && await self.clients.get(clientId)) || (await self.clients.matchAll({ type: 'window' })).find(c => c.url.includes('/novo.html'));
  if (!client) return '';
  return new Promise(resolve => {
    const ch = new MessageChannel(), timer = setTimeout(() => resolve(''), 60000);
    ch.port1.onmessage = e => { clearTimeout(timer); resolve(e.data || ''); };
    client.postMessage({ type: 'token', stale }, [ch.port2]);
  });
}

async function stream(e, u) {
  const id = decodeURIComponent(u.pathname.slice(STREAM.length)), size = Number(u.searchParams.get('size')), rk = u.searchParams.get('rk');
  if (!id || !Number.isSafeInteger(size) || size <= 0) return new Response(null, { status: 400 });
  const m = /^bytes=(\d*)-(\d*)$/.exec(e.request.headers.get('range') || '');
  let a = 0, b = size - 1;
  if (m && m[1]) { a = Number(m[1]); if (m[2]) b = Math.min(b, Number(m[2])); }
  else if (m && m[2]) a = Math.max(0, size - Number(m[2]));
  if (a > b) return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + size } });
  let r, token = '';
  for (let i = 0; i < 2; i++) {
    token = await askToken(e.clientId, token);
    if (!token) return new Response(null, { status: 401 });
    r = await fetch('https://www.googleapis.com/drive/v3/files/' + encodeURIComponent(id) + '?alt=media&supportsAllDrives=true', {
      signal: e.request.signal, cache: 'no-store',
      headers: { Authorization: 'Bearer ' + token, Range: `bytes=${a}-${b}`, ...(rk ? { 'X-Goog-Drive-Resource-Keys': id + '/' + rk } : {}) }
    });
    if (r.status !== 401) break;
  }
  if (r.status !== 206 && !(r.status === 200 && a === 0 && b === size - 1)) { r.body?.cancel(); return new Response(null, { status: 502 }); }
  const headers = { 'Content-Type': u.searchParams.get('type') || 'application/octet-stream', 'Content-Length': String(b - a + 1), 'Accept-Ranges': 'bytes', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' };
  if (m) headers['Content-Range'] = `bytes ${a}-${b}/${size}`;
  return new Response(r.body, { status: m ? 206 : 200, headers });
}

self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET') return;
  const u = new URL(e.request.url);
  if (u.origin !== self.location.origin) return;
  if (u.pathname.startsWith(STREAM)) return e.respondWith(stream(e, u).catch(() => Response.error()));
  u.search = ''; u.hash = '';
  if (!SHELL.includes(u.href)) return;
  e.respondWith(fetch(e.request, { cache: 'no-cache' }).then(async r => {
    if (r.ok) await (await caches.open(CACHE)).put(u.href, r.clone());
    return r;
  }).catch(async () => await (await caches.open(CACHE)).match(u.href) || Response.error()));
});

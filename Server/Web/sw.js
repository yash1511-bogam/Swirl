// Swirl's web page without the server: the service worker keeps the page's own files, the ones /files.json lists, each
// checked by its SHA-256, so the page opens at once and shows the last known state. It never keeps an answer: /api/,
// /play/ and everything that isn't one of the page's files always go to the server (Docs/REMOTE.md, "What the page keeps").

const PREFIX = 'swirl-page-';
const META = 'swirl-meta';
const ACTIVE = '/active';
// A newer version that's complete and waits for the open pages; kept in the cache, since the worker may stop in between.
const READY = '/ready';
const COMPLETE = '/files.json';
const MAX_MANIFEST = 1024 * 1024;
const MAX_FILES = 500;
const CHECK_EVERY = 60 * 1000;

let lastCheck = 0;
let checking = null;

function base64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

async function hashOf(buffer) {
  return `sha256-${base64(await crypto.subtle.digest('SHA-256', buffer))}`;
}

// The server's list, read strictly: a version, and at most a few hundred of the page's own paths with their hashes.
async function manifest() {
  const response = await fetch('/files.json', { cache: 'no-store', credentials: 'same-origin', redirect: 'error' });
  if (!response.ok) throw new Error('files.json');
  const text = await response.text();
  if (text.length > MAX_MANIFEST) throw new Error('files.json too large');
  const data = JSON.parse(text);
  if (!data || typeof data.version !== 'string' || !/^[0-9a-f]{16,128}$/.test(data.version) || !data.files || typeof data.files !== 'object') throw new Error('files.json');
  const files = Object.entries(data.files);
  if (files.length > MAX_FILES) throw new Error('files.json too long');
  for (const [path, hash] of files) {
    if (!/^\/[A-Za-z0-9._\/-]+$/.test(path) || path.includes('..') || path.startsWith('/api/') || path.startsWith('/play/')) throw new Error('files.json path');
    if (typeof hash !== 'string' || !/^sha256-[A-Za-z0-9+/]{43}=$/.test(hash)) throw new Error('files.json hash');
  }
  return { version: data.version, files };
}

async function metaValue(key) {
  const meta = await caches.open(META);
  const response = await meta.match(key);
  return response ? response.text() : null;
}

function activeVersion() {
  return metaValue(ACTIVE);
}

async function activate(version) {
  const meta = await caches.open(META);
  await meta.put(ACTIVE, new Response(version));
  await meta.delete(READY);
  for (const name of await caches.keys()) {
    if (name.startsWith(PREFIX) && name !== PREFIX + version) await caches.delete(name);
  }
}

// Every file of a version, each compared with its hash; the version only counts once all of them are there.
async function download(version, files) {
  const cache = await caches.open(PREFIX + version);
  if (await cache.match(COMPLETE)) return;
  for (const [path, hash] of files) {
    if (await cache.match(path)) continue;
    const response = await fetch(path, { cache: 'no-store', credentials: 'same-origin', redirect: 'error' });
    if (!response.ok) throw new Error(`${path}: ${response.status}`);
    // The copy keeps the server's headers, its policy among them, for when the page comes from here.
    const kept = response.clone();
    if ((await hashOf(await response.arrayBuffer())) !== hash) throw new Error(`${path}: not the file the server listed`);
    await cache.put(path, kept);
  }
  await cache.put(COMPLETE, new Response(version));
}

// Looks for a newer page and downloads it whole. Only the first one is used at once; a later one waits until a page asks for
// it or a page opens while no other is open, so that no page ever mixes the files of two versions.
async function update() {
  const { version, files } = await manifest();
  const current = await activeVersion();
  if (current === version) return;
  await download(version, files);
  if (!current) {
    await activate(version);
    return;
  }
  const meta = await caches.open(META);
  await meta.put(READY, new Response(version));
  for (const client of await self.clients.matchAll({ type: 'window' })) client.postMessage({ type: 'ready', version });
}

// A page that opens while no other one is, starts with the newest complete version.
async function beforeNavigation() {
  const waiting = await metaValue(READY);
  if (!waiting) return;
  const windows = await self.clients.matchAll({ type: 'window' });
  if (windows.length === 0) await activate(waiting);
}

function check() {
  const now = Date.now();
  if (checking || now - lastCheck < CHECK_EVERY) return checking;
  lastCheck = now;
  checking = update()
    .catch(() => {
      // The server can't be reached or listed something wrong: the page stays as it was.
    })
    .finally(() => {
      checking = null;
    });
  return checking;
}

self.addEventListener('install', (event) => {
  event.waitUntil(update().catch(() => {}).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

// The page asks for the newest version, such as from its "Reload" button: whatever is complete becomes the one in use.
self.addEventListener('message', (event) => {
  if (event.data?.type !== 'activate') return;
  event.waitUntil(
    update()
      .catch(() => {})
      .then(async () => {
        const waiting = await metaValue(READY);
        if (waiting) await activate(waiting);
        event.source?.postMessage({ type: 'activated', version: waiting ?? (await activeVersion()) });
      }),
  );
});

// Ranges of a stream that the page reads through its connection to the server, for the browser's player.
const PIECE = 1024 * 1024;

function bytesOf(text) {
  const binary = atob(text);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

async function streamResponse(event, path) {
  const match = /^\/stream\/([0-9a-f]{32})\//.exec(path);
  const client = match && event.clientId ? await self.clients.get(event.clientId) : null;
  if (!client) return new Response(null, { status: 404 });
  const range = /^bytes=(\d+)-(\d*)$/.exec(event.request.headers.get('Range') ?? 'bytes=0-');
  if (!range) return new Response(null, { status: 416 });
  const start = Number(range[1]);
  const end = range[2] ? Number(range[2]) : start + PIECE - 1;
  const length = Math.max(1, Math.min(PIECE, end - start + 1));
  const piece = await new Promise((resolve) => {
    const channel = new MessageChannel();
    const timer = setTimeout(() => resolve({ error: 'timeout' }), 35_000);
    channel.port1.onmessage = (message) => {
      clearTimeout(timer);
      resolve(message.data ?? { error: 'failed' });
    };
    client.postMessage({ type: 'stream-read', id: match[1], offset: start, length }, [channel.port2]);
  });
  if (piece.error || typeof piece.data !== 'string') return new Response(null, { status: piece.error === 'notFound' ? 404 : 502 });
  const body = bytesOf(piece.data);
  const size = Number.isInteger(piece.size) ? piece.size : null;
  // Past the end there's nothing, which a range can't say.
  if ((size !== null && start >= size) || body.length === 0) {
    return new Response(null, { status: 416, headers: size === null ? {} : { 'Content-Range': `bytes */${size}` } });
  }
  const last = start + body.length - 1;
  return new Response(body, {
    status: 206,
    headers: {
      'Content-Type': piece.type || 'application/octet-stream',
      'Content-Range': `bytes ${start}-${last}/${size ?? '*'}`,
      'Content-Length': String(body.length),
      'Accept-Ranges': 'bytes',
      'Cache-Control': 'no-store',
    },
  });
}

async function fromCache(request, path) {
  const version = await activeVersion();
  if (version) {
    const cache = await caches.open(PREFIX + version);
    const hit = await cache.match(path);
    if (hit) return hit;
  }
  return fetch(request);
}

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  const path = url.pathname;
  if (path.startsWith('/stream/')) {
    event.respondWith(streamResponse(event, path));
    return;
  }
  if (path.startsWith('/api/') || path.startsWith('/play/') || path === '/files.json' || path === '/sw.js') return;
  if (request.mode === 'navigate') {
    if (path !== '/' && path !== '/index.html') return;
    event.respondWith(beforeNavigation().catch(() => {}).then(() => fromCache(request, '/index.html')));
    event.waitUntil(check());
    return;
  }
  event.respondWith(fromCache(request, path));
});

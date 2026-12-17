// Makes the app installable and lets it open on a weak connection. Records still need internet.
const CACHE = 'stayledger-v1';
const LIB = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.45.4/dist/umd/supabase.js';
const FILES = ['./', './manifest.webmanifest', './icon-192.png', './icon-512.png', './favicon.png'];

self.addEventListener('install', e => e.waitUntil(caches.open(CACHE)
  .then(async c => { await c.addAll(FILES); await c.add(LIB).catch(() => {}); }).then(() => self.skipWaiting())));
self.addEventListener('activate', e => e.waitUntil(caches.keys()
  .then(keys => Promise.all(keys.filter(k => k.startsWith('stayledger-') && k !== CACHE).map(k => caches.delete(k))))   // leave other apps' caches alone
  .then(() => self.clients.claim())));
// Newest copy first, saved copy if offline. Database requests are never stored.
self.addEventListener('fetch', e => {
  const r = e.request;
  if (r.method !== 'GET' || (new URL(r.url).origin !== location.origin && r.url !== LIB)) return;
  e.respondWith(fetch(r).then(res => {
    if (res.ok) { const copy = res.clone(); e.waitUntil(caches.open(CACHE).then(c => c.put(r, copy))); }
    return res;
  }).catch(async () => (await caches.match(r, {ignoreSearch: true})) || Response.error()));
});

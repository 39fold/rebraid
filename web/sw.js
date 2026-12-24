const VERSION = "BUILD_VERSION";
const PREFIX = "rebraid-app-";
const CACHE = PREFIX + VERSION;
const ASSETS = ["BUILD_ASSETS"];
// Research, credentials and model responses never enter the service-worker cache.
self.addEventListener("install", event => event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(ASSETS))));
// Wait for existing tabs to close; do not replace code beneath a live draft.
self.addEventListener("activate", event => event.waitUntil(caches.keys().then(keys => Promise.all(
  keys.filter(key => key !== CACHE && key.startsWith(PREFIX))
    .map(key => caches.delete(key))
))));
self.addEventListener("fetch", event => {
  if (event.request.method !== "GET") return;
  const url = new URL(event.request.url), allowed = new Set(ASSETS.map(path => new URL(path, self.registration.scope).href));
  if (url.origin !== self.location.origin || !allowed.has(url.href)) return;
  event.respondWith(caches.open(CACHE).then(async cache => (await cache.match(event.request)) ?? fetch(event.request)));
});

const CACHE_VERSION = 'v2';
const OFFLINE_ASSETS = [
  '/offline.html',
  '/logo-offline.svg'
];
// A proxy in front of the app answers these while it is down or restarting.
// An installed app has no browser controls to retry from that proxy's page.
// public/offline.html and gateway_error_reload.mjs hold the same list, and
// test/javascript/service_worker_offline_test.mjs keeps the three equal.
const GATEWAY_ERROR_STATUSES = [502, 503, 504];

// Install event - cache the offline page and assets
self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE_VERSION).then((cache) => {
      // From the network, not a stale HTTP-cached copy.
      return cache.addAll(OFFLINE_ASSETS.map((asset) => new Request(asset, { cache: 'reload' })));
    })
  );
  // Activate immediately
  self.skipWaiting();
});

// Activate event - clean up old caches
self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys().then((cacheNames) => {
      return Promise.all(
        cacheNames.map((cacheName) => {
          if (cacheName !== CACHE_VERSION) {
            return caches.delete(cacheName);
          }
        })
      );
    }).then(() => {
      // Take control of all pages immediately
      return self.clients.claim();
    })
  );
});

// Fetch event - serve offline page when the network or a gateway fails
self.addEventListener('fetch', (event) => {
  // Handle navigation requests (page loads)
  if (event.request.mode === 'navigate') {
    event.respondWith(
      fetch(event.request).then((response) => {
        // Not for a form submission: the offline page reloads itself,
        // which would submit it again.
        if (event.request.method === 'GET' && GATEWAY_ERROR_STATUSES.includes(response.status)) {
          return caches.match('/offline.html').then((offline) => offline || response);
        }
        return response;
      }).catch((error) => {
        // Only show offline page for network errors, and not for a form
        // submission, for the same reason as above
        if (event.request.method === 'GET' && (error.name === 'TypeError' || !navigator.onLine)) {
          return caches.match('/offline.html').then((offline) => {
            if (offline) return offline;
            throw error;
          });
        }
        throw error;
      })
    );
  }
  // Handle offline assets (logo, etc.)
  else if (OFFLINE_ASSETS.some(asset => new URL(event.request.url).pathname === asset)) {
    event.respondWith(
      caches.match(event.request).then((response) => {
        return response || fetch(event.request);
      })
    );
  }
});

// Only notification links into the insight feed are accepted. Provider payloads
// never grant an arbitrary URL permission to open or navigate a browser window.
function insightNotificationPath(value) {
  try {
    const url = new URL(value, self.location.origin);
    if (url.origin === self.location.origin && url.pathname === "/insights") {
      const anchor = /^#insight_[0-9a-f-]{36}$/i.test(url.hash) ? url.hash : "";
      return `/insights${anchor}`;
    }
  } catch {
    // A malformed or absent destination returns to the feed.
  }
  return "/insights";
}

self.addEventListener("push", (event) => {
  let payload = {};
  try {
    const data = event.data?.json();
    if (data && typeof data === "object") payload = data;
  } catch {
    // Even an empty or malformed push must display a visible notification.
  }

  event.waitUntil(
    self.registration.showNotification(typeof payload.title === "string" && payload.title ? payload.title : "Sure", {
      body: typeof payload.body === "string" ? payload.body : "",
      icon: "/android-chrome-192x192.png",
      tag: typeof payload.tag === "string" ? payload.tag : "sure-financial-alert",
      data: { path: insightNotificationPath(payload.data?.path) },
    }),
  );
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const path = insightNotificationPath(event.notification.data?.path);
  const destination = new URL(path, self.location.origin);

  event.waitUntil(
    self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(async (windows) => {
      for (const client of windows) {
        const url = new URL(client.url);
        if (url.origin === destination.origin && url.pathname === destination.pathname && "focus" in client) {
          if ("navigate" in client) {
            try {
              await client.navigate(destination.href);
            } catch {
              continue;
            }
          }
          return client.focus();
        }
      }
      return self.clients.openWindow(destination.href);
    }),
  );
});

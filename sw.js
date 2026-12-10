// LSC Safety Unit — Service Worker v11
// Handles: caching + push notifications + notification clicks

const CACHE_NAME = 'lsc-safety-v11';
const CACHE_URLS = [
  '/',
  '/index.html',
  '/manifest.json',
  'https://unpkg.com/react@18/umd/react.production.min.js',
  'https://unpkg.com/react-dom@18/umd/react-dom.production.min.js',
  'https://unpkg.com/@babel/standalone/babel.min.js',
];

// ── INSTALL ──
self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(CACHE_NAME).then(cache =>
      Promise.allSettled(CACHE_URLS.map(url => cache.add(url).catch(() => null)))
    ).then(() => self.skipWaiting())
  );
});

// ── ACTIVATE ──
self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys().then(keys =>
      Promise.all(keys.filter(k => k !== CACHE_NAME).map(k => caches.delete(k)))
    ).then(() => self.clients.claim())
     // A phone still showing a page from an older worker/cache gets reloaded once onto the
     // current page. Runs only when a new worker version activates, so it can't loop.
     .then(() => self.clients.matchAll({ type: 'window' }))
     .then(clients => Promise.all(clients.map(c => c.navigate(c.url).catch(() => null))))
  );
});

// ── FETCH ──
// App page: network first (so updates reach phones), cached copy when offline.
// Everything else: cache first.
self.addEventListener('fetch', event => {
  const req = event.request;
  if (req.method !== 'GET') return;
  if (req.url.includes('supabase.co') || req.url.includes('/api/')) return;

  if (req.mode === 'navigate' || req.destination === 'document') {
    event.respondWith(
      fetch(req).then(res => {
        if (res.ok) { const c = res.clone(); caches.open(CACHE_NAME).then(cache => cache.put('/index.html', c)); }
        return res;
      }).catch(() => caches.match('/index.html'))
    );
    return;
  }

  event.respondWith(
    caches.match(req).then(cached => cached || fetch(req).then(res => {
      if (res.ok) { const c = res.clone(); caches.open(CACHE_NAME).then(cache => cache.put(req, c)); }
      return res;
    }))
  );
});

// ── PUSH RECEIVED ──
self.addEventListener('push', event => {
  if (!event.data) return;

  let payload;
  try { payload = event.data.json(); }
  catch (e) { payload = { title: '🛡️ LSC Safety', body: event.data.text(), type: 'general' }; }

  const isEmergency = payload.type === 'emergency';

  const options = {
    body: payload.body,
    icon: '/icon.png',
    badge: '/icon.png',
    vibrate: isEmergency ? [400, 100, 400, 100, 400, 100, 600, 100, 600] : [200, 100, 200],
    tag: isEmergency ? 'emergency-alert' : 'chat-group',
    requireInteraction: isEmergency,
    renotify: true,
    silent: false,
    data: { url: '/', type: payload.type, timestamp: payload.timestamp, ...(payload.data || {}) },
    actions: isEmergency
      ? [{ action: 'open', title: '🚨 Open App NOW' }]
      : [{ action: 'open', title: 'View' }, { action: 'dismiss', title: 'Dismiss' }]
  };

  if (isEmergency) {
    // Server repeats emergencies (wave 1..3). Distinct tags so every wave alerts again
    // (iOS may not re-alert a replaced notification).
    options.tag = `emergency-alert-${payload.refId || ''}-${payload.wave || 1}`;
    event.waitUntil(self.registration.showNotification(payload.title || '🚨 EMERGENCY ALERT', options));
    return;
  }

  // Duty reminders: always shown, one per reminder, never grouped with chat.
  if (payload.type === 'duty') {
    options.tag = `duty-${payload.kind}-${payload.timestamp}`;
    options.requireInteraction = payload.kind === 'hour';
    options.vibrate = [300, 100, 300];
    options.actions = [{ action: 'open', title: 'Open roster' }];
    event.waitUntil(self.registration.showNotification(payload.title || '🛡️ Duty reminder', options));
    return;
  }

  // Chat: one notification per message, WhatsApp-style — title is the sender, body is the text.
  // Every push MUST show a notification: iOS revokes the subscription after a few silent pushes.
  // If the app is already on screen (it beeps itself), show it silently and close it at once.
  options.tag = payload.refId ? `chat-${payload.refId}` : `chat-${payload.timestamp || Date.now()}`;
  options.data.type = 'chat';
  event.waitUntil((async () => {
    const wins = await clients.matchAll({ type: 'window', includeUncontrolled: true });
    // Only treat the app as on screen when it's visible AND focused. iOS can report a backgrounded
    // Home Screen app as 'visible', which silenced real notifications. A rare double alert
    // (banner + in-app beep) is better than a silent one.
    const onScreen = wins.some(w => w.visibilityState === 'visible' && w.focused === true);
    if (onScreen) { options.silent = true; options.vibrate = []; options.renotify = false; }
    await self.registration.showNotification(payload.title || '💬 LSC Safety Unit', options);
    if (onScreen) {
      const shown = await self.registration.getNotifications({ tag: options.tag });
      shown.forEach(n => n.close());
    }
  })());
});

// ── NOTIFICATION CLICK ──
self.addEventListener('notificationclick', event => {
  event.notification.close();

  if (event.action === 'dismiss') return;

  const isChat = event.notification.data?.type === 'chat';
  event.waitUntil(
    clients.matchAll({ type: 'window', includeUncontrolled: true }).then(clientList => {
      // If app already open, focus it (and switch to chat for chat notifications)
      for (const client of clientList) {
        if (client.url.includes(self.location.origin) && 'focus' in client) {
          if (isChat) client.postMessage({ type: 'open-chat' });
          return client.focus();
        }
      }
      // Otherwise open app
      return clients.openWindow(isChat ? '/#chat' : '/');
    })
  );
});

// ── PUSH SUBSCRIPTION CHANGE ──
// Handles when browser rotates push subscription keys
const VAPID_PUBLIC_KEY = 'BJfXrCDnnTm1wkQMxrr5Ft988QOPfHLaYjY_oiYTcTm4aT8Gb2mGnoP2iZM86LOc7_kUiiRefSqUOf4Fdeqm4rk';

function urlB64ToUint8Array(b64) {
  const pad = '='.repeat((4 - b64.length % 4) % 4);
  const base64 = (b64 + pad).replace(/-/g, '+').replace(/_/g, '/');
  const raw = atob(base64);
  return Uint8Array.from([...raw].map(c => c.charCodeAt(0)));
}

self.addEventListener('pushsubscriptionchange', event => {
  const oldEndpoint = event.oldSubscription && event.oldSubscription.endpoint;
  if (!oldEndpoint) return; // app re-registers on next open
  event.waitUntil(
    (event.newSubscription ? Promise.resolve(event.newSubscription) : self.registration.pushManager.subscribe({
      userVisibleOnly: true,
      applicationServerKey: urlB64ToUint8Array(VAPID_PUBLIC_KEY)
    })).then(sub => {
      // Straight to Supabase (Vercel is unreachable on some networks). Knowing the old endpoint
      // authorises the swap inside lsc_push_rotate; the publishable key is public.
      const k = sub.toJSON().keys || {};
      return fetch('https://rpgskgleoltfaiadeyot.supabase.co/rest/v1/rpc/lsc_push_rotate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', apikey: 'sb_publishable_ka3e0ngwN0PeLMeRYqgD6w_1FrDeiVW' },
        body: JSON.stringify({ p_old_endpoint: oldEndpoint, p_endpoint: sub.endpoint, p_p256dh: k.p256dh, p_auth: k.auth })
      });
    })
  );
});

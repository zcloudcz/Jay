// Jay push service worker (notifications spec 2026-11-06, section 2, web).
//
// Registered by the app (lib/features/notifications/web_platform_web.dart)
// with the NARROW scope "/push/": Flutter's own flutter_service_worker.js owns
// "/" and a scope holds one worker. This worker controls no page and has no
// fetch handler, so it can never affect the app or /admin/.
//
// It does two things:
// - "push": shows the server's generic notification (contract 1.3). Browsers
//   require a visible notification for every push (userVisibleOnly).
// - "notificationclick": focuses an open Jay tab and tells it which
//   conversation to open, or opens a new tab at that route.
//
// The routing below mirrors NotificationTarget in notification_content.dart;
// test/web/push_sw.test.mjs covers it.
//
// Private push (arch-private-push.md 5, 6.2): a push through the gateway
// carries {"v":"2","d":"<AES-256-GCM>"} instead of type and conversation id.
// The worker decrypts "d" with the device's push key, which the app stores
// in IndexedDB as a non-extractable AES-GCM key (WebPlatform.storePushKey).
// Anything that does not decrypt still shows the generic notification; its
// click opens the chat list.

/* eslint-env serviceworker */

const ID = /^[A-Za-z0-9-]{1,64}$/;
const TYPES = ['message', 'group_message', 'incoming_call', 'channel_post'];

/** App route for push data, "/chats" when the data is unusable. */
function routeFor(data) {
  if (!data || !TYPES.includes(data.type) || typeof data.conversationId !== 'string' || !ID.test(data.conversationId)) {
    return '/chats';
  }
  return data.type === 'channel_post'
    ? '/channels/feed/' + data.conversationId
    : '/chats/' + data.conversationId +
      (data.type === 'group_message' && typeof data.threadRoot === 'string' && ID.test(data.threadRoot)
        ? '?thread=' + data.threadRoot : '');
}

/** Only the three contract keys travel on: nothing else is trusted. */
function pickData(data) {
  const out = {};
  if (data && typeof data === 'object') {
    for (const key of ['type', 'conversationId', 'v']) {
      if (typeof data[key] === 'string') out[key] = data[key];
    }
  }
  return out;
}

/** Where the app lives: the directory of this script (the site root). */
function appRoot() {
  return new URL('./', self.location.href).href;
}

const PUSH_DB = 'jay-push';
const PUSH_STORE = 'keys';
const PUSH_RECORD = 'push';
const PUSH_AAD = 'CallType-PushData-v1';
const TYPE = /^[a-z_]{1,32}$/;

/** The push key from IndexedDB (a CryptoKey, or raw bytes), null if none. */
function loadPushKey() {
  return new Promise((resolve) => {
    let request;
    try {
      request = self.indexedDB.open(PUSH_DB, 1);
    } catch (_) {
      resolve(null);
      return;
    }
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains(PUSH_STORE)) db.createObjectStore(PUSH_STORE);
    };
    request.onerror = () => resolve(null);
    request.onsuccess = () => {
      const db = request.result;
      try {
        const get = db.transaction(PUSH_STORE, 'readonly').objectStore(PUSH_STORE).get(PUSH_RECORD);
        get.onsuccess = () => { db.close(); resolve(get.result || null); };
        get.onerror = () => { db.close(); resolve(null); };
      } catch (_) {
        db.close();
        resolve(null);
      }
    };
  });
}

function base64UrlBytes(value) {
  const b64 = value.replace(/-/g, '+').replace(/_/g, '/');
  const binary = atob(b64 + '='.repeat((4 - (b64.length % 4)) % 4));
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

/**
 * Decrypts push data "d" (nonce(12) || ciphertext || tag(16), AAD
 * "CallType-PushData-v1") to {type, conversationId, callId?}; null when it
 * does not decrypt or is not valid push data. Same rules as PushDataCipher.
 */
async function decryptPushData(key, d) {
  try {
    if (!key || typeof d !== 'string' || !d || d.length > 1024) return null;
    let cryptoKey = key;
    if (key instanceof ArrayBuffer || ArrayBuffer.isView(key)) {
      cryptoKey = await crypto.subtle.importKey('raw', key, { name: 'AES-GCM' }, false, ['decrypt']);
    }
    const bytes = base64UrlBytes(d);
    if (bytes.length < 28) return null;
    const plain = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: bytes.slice(0, 12), additionalData: new TextEncoder().encode(PUSH_AAD), tagLength: 128 },
      cryptoKey,
      bytes.slice(12),
    );
    const json = JSON.parse(new TextDecoder().decode(plain));
    if (!json || json.v !== 1 || typeof json.type !== 'string' || !TYPE.test(json.type)) return null;
    if (typeof json.conversationId !== 'string' || !json.conversationId || json.conversationId.length > 64) return null;
    const out = { type: json.type, conversationId: json.conversationId };
    if (typeof json.callId === 'string' && json.callId && json.callId.length <= 64) out.callId = json.callId;
    return out;
  } catch (_) {
    return null;
  }
}

/** The routing data of a push payload: v1 keys in clear, or decrypted v2. */
async function pushData(payload) {
  if (payload && payload.v === '2') {
    const inner = await decryptPushData(await loadPushKey(), payload.d);
    // Unreadable: no type, so the click opens the chat list (6.2).
    return inner ? { type: inner.type, conversationId: inner.conversationId, v: '2' } : { v: '2' };
  }
  return pickData(payload);
}

async function showPush(payload) {
  const title = typeof payload.title === 'string' && payload.title ? payload.title : 'Jay';
  const body = typeof payload.body === 'string' ? payload.body : '';
  const data = await pushData(payload);
  // v2: the gateway's tag is the per-device collapse value, never an id.
  const tag = typeof payload.tag === 'string' && payload.tag ? payload.tag : data.conversationId;
  const options = { body: body, data: data, icon: appRoot() + 'icons/Icon-192.png' };
  // Same tag per conversation: a newer push replaces the older one (N4).
  if (tag) options.tag = tag;
  await self.registration.showNotification(title, options);
}

function onPush(event) {
  let payload = {};
  try {
    payload = event.data ? event.data.json() : {};
  } catch (_) {
    payload = {};
  }
  if (!payload || typeof payload !== 'object') payload = {};
  event.waitUntil(showPush(payload));
}

async function openOrFocus(data) {
  const root = appRoot();
  const route = routeFor(data);
  const windows = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
  // An app tab: same origin, not the operator console under /admin/.
  const tabs = windows.filter((c) => c.url.startsWith(root) && !c.url.startsWith(root + 'admin'));
  const tab = tabs.find((c) => c.focused) || tabs.find((c) => c.visibilityState === 'visible') || tabs[0];
  if (tab) {
    // The tab routes itself (keeps its state, no reload).
    tab.postMessage({ jay: 'notification-click', data: data });
    if ('focus' in tab) await tab.focus();
    return;
  }
  // Hash routing: the Flutter app reads the route after "#".
  const separator = route.includes('?') ? '&' : '?';
  await self.clients.openWindow(root + '#' + route + separator + 'notificationTap=launch');
}

function onNotificationClick(event) {
  event.notification.close();
  const raw = event.notification.data;
  const data = pickData(raw);
  // Only local notifications carry a decrypted thread target. onPush
  // strips all fields outside the server contract before showing anything.
  if (raw && typeof raw.threadRoot === 'string' && ID.test(raw.threadRoot)) {
    data.threadRoot = raw.threadRoot;
  }
  event.waitUntil(openOrFocus(data));
}

// A new version replaces the old one at once: it holds no state or cache.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('push', onPush);
self.addEventListener('notificationclick', onNotificationClick);
// "pushsubscriptionchange" is deliberately not handled: re-registering needs
// the device's API token, which only the app has. The app re-subscribes and
// re-registers on every start and reconnect.

// Exposed for the Node unit test only (no effect in a browser).
if (typeof module !== 'undefined') {
  module.exports = { routeFor, pickData, onPush, onNotificationClick, openOrFocus, decryptPushData, loadPushKey, pushData };
}

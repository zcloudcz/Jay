// Unit test of web/push-sw.js (notifications spec section 3: "SW click
// handler logic covered by a small JS test"). Runs the worker in a Node VM
// with a fake ServiceWorkerGlobalScope. Run: node --test test/web/push_sw.test.mjs
// (test/web/push_sw_test.dart runs it from `flutter test` when node exists).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const source = readFileSync(
  fileURLToPath(new URL('../../web/push-sw.js', import.meta.url)),
  'utf8',
);

function load({ windows = [], indexedDB = undefined } = {}) {
  const listeners = {};
  const shown = [];
  const opened = [];
  const self = {
    location: { href: 'https://jay.example/push-sw.js' },
    addEventListener: (type, fn) => { listeners[type] = fn; },
    skipWaiting: () => {},
    registration: {
      showNotification: async (title, options) => { shown.push({ title, options }); },
    },
    clients: {
      matchAll: async () => windows,
      openWindow: async (url) => { opened.push(url); },
    },
  };
  const module = { exports: {} };
  if (indexedDB) self.indexedDB = indexedDB;
  // The browser globals a worker has; Node keeps them outside a new context.
  vm.runInNewContext(source, { self, module, URL, crypto, atob, TextEncoder, TextDecoder });
  return { api: module.exports, listeners, shown, opened };
}

function tab(url, extra = {}) {
  const t = { url, focused: false, visibilityState: 'hidden', messages: [], focusCalls: 0, ...extra };
  t.postMessage = (m) => t.messages.push(m);
  t.focus = async () => { t.focusCalls++; };
  return t;
}

async function click(listeners, data) {
  let waited;
  let closed = false;
  listeners.notificationclick({
    notification: { data, close: () => { closed = true; } },
    waitUntil: (p) => { waited = p; },
  });
  await waited;
  return closed;
}

test('routeFor maps every contract type and rejects unsafe ids', () => {
  const { api } = load();
  assert.equal(api.routeFor({ type: 'message', conversationId: 'abc-1' }), '/chats/abc-1');
  assert.equal(api.routeFor({ type: 'group_message', conversationId: 'g1' }), '/chats/g1');
  assert.equal(api.routeFor({ type: 'incoming_call', conversationId: 'p1' }), '/chats/p1');
  assert.equal(api.routeFor({ type: 'channel_post', conversationId: 'c1' }), '/channels/feed/c1');
  assert.equal(api.routeFor({ type: 'message', conversationId: '../settings' }), '/chats');
  assert.equal(api.routeFor({ type: 'other', conversationId: 'x' }), '/chats');
  assert.equal(api.routeFor(undefined), '/chats');
});

test('push shows the server text with the conversation as tag', async () => {
  const { listeners, shown } = load();
  let waited;
  listeners.push({
    data: { json: () => ({ title: 'Jay', body: 'New message', type: 'message', conversationId: 'abc', v: '1', tag: 'abc', extra: 'dropped' }) },
    waitUntil: (p) => { waited = p; },
  });
  await waited;
  assert.equal(shown.length, 1);
  assert.equal(shown[0].title, 'Jay');
  assert.equal(shown[0].options.body, 'New message');
  assert.equal(shown[0].options.tag, 'abc');
  assert.deepEqual({ ...shown[0].options.data }, { type: 'message', conversationId: 'abc', v: '1' });
});

test('a push without a readable payload still shows a notification', async () => {
  const { listeners, shown } = load();
  let waited;
  listeners.push({ data: { json: () => { throw new Error('not json'); } }, waitUntil: (p) => { waited = p; } });
  await waited;
  assert.equal(shown.length, 1);
  assert.equal(shown[0].title, 'Jay');
});

test('click focuses an open app tab and posts the target to it', async () => {
  const app = tab('https://jay.example/#/chats', { visibilityState: 'visible' });
  const admin = tab('https://jay.example/admin/', { focused: true });
  const { listeners, opened } = load({ windows: [admin, app] });
  const closed = await click(listeners, { type: 'channel_post', conversationId: 'c1', v: '1' });
  assert.equal(closed, true);
  assert.equal(opened.length, 0);
  assert.equal(admin.messages.length, 0, 'the operator console is never used');
  assert.equal(app.focusCalls, 1);
  assert.deepEqual(JSON.parse(JSON.stringify(app.messages)), [
    { jay: 'notification-click', data: { type: 'channel_post', conversationId: 'c1', v: '1' } },
  ]);
});

test('click without an app tab opens the conversation route', async () => {
  const { listeners, opened } = load({ windows: [tab('https://other.example/')] });
  await click(listeners, { type: 'group_message', conversationId: 'g-9', v: '1' });
  assert.deepEqual(opened, ['https://jay.example/#/chats/g-9?notificationTap=launch']);
});

// -- Private push v2 (arch-private-push.md 6.2) --------------------------------

const vectors = JSON.parse(readFileSync(
  fileURLToPath(new URL('../../../calltype_protocol/test/vectors/push_seal_v1.json', import.meta.url)),
  'utf8',
));

function bytesOf(b64url) {
  return new Uint8Array(Buffer.from(b64url, 'base64url'));
}

/** A one-record IndexedDB stand-in: open -> transaction -> get. */
function fakeIndexedDB(record) {
  return {
    open: () => {
      const request = {};
      setTimeout(() => {
        request.result = {
          objectStoreNames: { contains: () => true },
          close: () => {},
          transaction: (store, mode) => {
            assert.equal(store, 'keys');
            assert.equal(mode, 'readonly');
            return {
              objectStore: () => ({
                get: (key) => {
                  assert.equal(key, 'push');
                  const get = { result: record };
                  setTimeout(() => get.onsuccess(), 0);
                  return get;
                },
              }),
            };
          },
        };
        request.onsuccess();
      }, 0);
      return request;
    },
  };
}

async function nonExtractableKey() {
  return crypto.subtle.importKey('raw', bytesOf(vectors.pushData.pushKey), { name: 'AES-GCM' }, false, ['decrypt']);
}

async function push(listeners, payload) {
  let waited;
  listeners.push({ data: { json: () => payload }, waitUntil: (p) => { waited = p; } });
  await waited;
}

test('v2 push decrypts d with the IndexedDB key and keeps the collapse tag', async () => {
  const { listeners, shown, opened } = load({ indexedDB: fakeIndexedDB(await nonExtractableKey()) });
  await push(listeners, { title: 'Jay', body: 'New message in a group', v: '2', d: vectors.pushData.message.d, tag: 'c0ffee' });
  const message = JSON.parse(vectors.pushData.message.plaintext);
  assert.equal(shown[0].options.tag, 'c0ffee');
  assert.deepEqual({ ...shown[0].options.data }, { type: message.type, conversationId: message.conversationId, v: '2' });
  // Nothing of the ciphertext is kept on the notification.
  assert.equal(JSON.stringify(shown[0].options.data).includes(vectors.pushData.message.d), false);
  await click(listeners, shown[0].options.data);
  assert.deepEqual(opened, ['https://jay.example/#/chats/' + message.conversationId + '?notificationTap=launch']);
});

test('v2 push data decrypts with a raw key too, including the call id', async () => {
  const { api } = load();
  const call = JSON.parse(vectors.pushData.call.plaintext);
  const out = await api.decryptPushData(bytesOf(vectors.pushData.pushKey), vectors.pushData.call.d);
  assert.deepEqual({ ...out }, { type: call.type, conversationId: call.conversationId, callId: call.callId });
});

test('v2 push without a key shows the generic text and opens the chat list', async () => {
  const { listeners, shown, opened } = load({ indexedDB: fakeIndexedDB(undefined) });
  await push(listeners, { title: 'Jay', body: 'New message', v: '2', d: vectors.pushData.message.d, tag: 'c0ffee' });
  assert.equal(shown.length, 1);
  assert.equal(shown[0].options.body, 'New message');
  assert.deepEqual({ ...shown[0].options.data }, { v: '2' });
  await click(listeners, shown[0].options.data);
  assert.deepEqual(opened, ['https://jay.example/#/chats?notificationTap=launch']);
});

test('v2 push with tampered d or no IndexedDB at all stays generic', async () => {
  const d = vectors.pushData.message.d;
  const tampered = d.slice(0, 20) + (d[20] === 'A' ? 'B' : 'A') + d.slice(21);
  const withKey = load({ indexedDB: fakeIndexedDB(await nonExtractableKey()) });
  await push(withKey.listeners, { v: '2', d: tampered });
  assert.deepEqual({ ...withKey.shown[0].options.data }, { v: '2' });
  const noDb = load();
  await push(noDb.listeners, { v: '2', d });
  assert.deepEqual({ ...noDb.shown[0].options.data }, { v: '2' });
  assert.equal(await noDb.api.decryptPushData(null, d), null);
});

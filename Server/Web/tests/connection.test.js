// The page's connection: greeting, rights, calls that are sent again after a lost connection with the same `once` key and
// a higher id, and the ends after which it doesn't connect again. A socket and timers of its own, so nothing waits for time.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Connection, RemoteError, PROTOCOL } from '../js/connection.js';

class FakeSocket {
  constructor(url, protocol) {
    this.url = url;
    this.protocol = protocol;
    this.readyState = 0;
    this.sent = [];
  }
  open() {
    this.readyState = 1;
    this.onopen?.();
  }
  send(text) {
    this.sent.push(JSON.parse(text));
  }
  receive(message) {
    this.onmessage?.({ data: JSON.stringify(message) });
  }
  close() {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.onclose?.({ code: 1006 });
  }
  messages(type) {
    return this.sent.filter((message) => message.type === type);
  }
}

function harness({ session = 'signedIn', now = () => 1_000 } = {}) {
  const sockets = [];
  const later = [];
  let keys = 0;
  const timers = {
    // Only waits that are short come back here; the nine minutes after which a change is given up don't pass in a test.
    set: (f, ms) => { if (ms < 60_000) later.push(f); return later.length; },
    clear: () => {},
    every: () => 0,
    stop: () => {},
  };
  const connection = new Connection({
    url: 'wss://nas.example:7444/api/socket',
    device: { name: 'Firefox on Linux', system: 'web', app: 'web 1' },
    checkSession: async () => session,
    open: (url, protocol) => {
      const socket = new FakeSocket(url, protocol);
      sockets.push(socket);
      return socket;
    },
    now,
    uuid: () => `key-${++keys}`,
    timers,
  });
  const welcome = (socket, methods = ['torrent.pause', 'torrent.details'], topics = ['update', 'settings']) =>
    socket.receive({ type: 'welcome', version: 1, capabilities: ['patch', 'once'], server: { id: 's', name: 'NAS' }, device: { id: 'd', name: 'Firefox', rights: 'control' }, methods, topics, limits: {} });
  const flushLater = async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
    while (later.length) later.shift()();
  };
  return { connection, sockets, welcome, flushLater };
}

test('greets, then watches what the server has', () => {
  const { connection, sockets, welcome } = harness();
  connection.watch(['update', 'media', 'settings']);
  connection.start();
  const socket = sockets[0];
  assert.equal(socket.protocol, PROTOCOL);
  socket.open();
  assert.deepEqual(socket.messages('hello')[0], { type: 'hello', versions: [1], capabilities: ['patch', 'once'], device: { name: 'Firefox on Linux', system: 'web', app: 'web 1' } });
  welcome(socket);
  assert.equal(connection.phase, 'open');
  assert.deepEqual(socket.messages('watch')[0].topics, ['update', 'settings']);
});

test('a method the server doesn’t allow isn’t sent', async () => {
  const { connection, sockets, welcome } = harness();
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  await assert.rejects(connection.call('settings.set', { downloadLimit: 1 }, { changes: true }), (error) => error instanceof RemoteError && error.code === 'unknownMethod' && error.detail === 'settings.set');
  assert.equal(sockets[0].messages('call').length, 0);
});

test('only changes get a once key, and answers settle their calls', async () => {
  const { connection, sockets, welcome } = harness();
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  const reading = connection.call('torrent.details', { id: 'a' });
  const changing = connection.call('torrent.pause', { ids: ['a'] }, { changes: true });
  const [first, second] = sockets[0].messages('call');
  assert.equal(first.once, undefined);
  assert.equal(second.once, 'key-1');
  assert.ok(second.id > first.id);
  sockets[0].receive({ type: 'answer', id: first.id, ok: { snapshot: {} } });
  sockets[0].receive({ type: 'answer', id: second.id, error: { code: 'forbidden', message: 'No' } });
  assert.deepEqual(await reading, { snapshot: {} });
  await assert.rejects(changing, (error) => error.code === 'forbidden');
});

test('a lost connection sends unanswered calls again, with the same key and a higher id', async () => {
  const { connection, sockets, welcome, flushLater } = harness();
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  const pause = connection.call('torrent.pause', { ids: ['a'] }, { changes: true });
  const before = sockets[0].messages('call')[0];
  sockets[0].close();
  assert.equal(connection.phase, 'waiting');
  await flushLater();
  assert.equal(sockets.length, 2);
  sockets[1].open();
  welcome(sockets[1]);
  const again = sockets[1].messages('call')[0];
  assert.equal(again.once, before.once);
  assert.equal(again.method, 'torrent.pause');
  assert.ok(again.id > before.id);
  sockets[1].receive({ type: 'answer', id: again.id, ok: null });
  assert.equal(await pause, null);
});

test('a change sent nine minutes ago that a lost connection left unanswered isn’t sent again', async () => {
  let time = 1_000;
  const { connection, sockets, welcome } = harness({ now: () => time });
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  const pause = connection.call('torrent.pause', { ids: ['a'] }, { changes: true });
  assert.equal(sockets[0].messages('call').length, 1);
  time += 9 * 60_000 + 1;
  sockets[0].close();
  await assert.rejects(pause, (error) => error instanceof RemoteError && error.code === 'lost');
});

test('removed, the page stops and doesn’t connect again', async () => {
  const { connection, sockets, welcome, flushLater } = harness();
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  const pending = connection.call('torrent.pause', { ids: ['a'] }, { changes: true });
  let ended = null;
  connection.addEventListener('ended', (event) => { ended = event.detail.reason; });
  sockets[0].receive({ type: 'bye', reason: 'removed' });
  await assert.rejects(pending, (error) => error.code === 'removed');
  assert.equal(ended, 'removed');
  await flushLater();
  assert.equal(sockets.length, 1);
  await assert.rejects(connection.call('torrent.details', { id: 'a' }), (error) => error.code === 'removed');
});

test('a socket that never opens asks whether the session ended', async () => {
  const { connection, sockets } = harness({ session: 'signedOut' });
  let ended = null;
  connection.addEventListener('ended', (event) => { ended = event.detail.reason; });
  connection.start();
  sockets[0].close();
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(ended, 'expired');
});

test('pings are answered, and messages that aren’t the language end the connection', () => {
  const { connection, sockets, welcome } = harness();
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  sockets[0].receive({ type: 'ping', n: 7 });
  assert.deepEqual(sockets[0].messages('pong')[0], { type: 'pong', n: 7 });
  sockets[0].onmessage({ data: '{"type":' });
  assert.equal(sockets[0].readyState, 3);
});

test('states and changes reach the page', () => {
  const { connection, sockets, welcome } = harness();
  const seen = [];
  connection.addEventListener('state', (event) => seen.push(['state', event.detail.topic, event.detail.seq]));
  connection.addEventListener('change', (event) => seen.push(['change', event.detail.topic, event.detail.base, event.detail.seq]));
  connection.start();
  sockets[0].open();
  welcome(sockets[0]);
  sockets[0].receive({ type: 'state', topic: 'update', seq: 4, value: {} });
  sockets[0].receive({ type: 'change', topic: 'update', seq: 5, base: 4, patch: {} });
  sockets[0].receive({ type: 'change', topic: 'update', seq: 'x', base: 4, patch: {} });
  assert.deepEqual(seen, [['state', 'update', 4], ['change', 'update', 4, 5]]);
});

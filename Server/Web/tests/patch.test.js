// The page's half of "States and events" (Docs/REMOTE.md): merge patches as RFC 7396 defines them, and lists by id turned
// back into the bridge's lists. Run with `node --test Server/Web/tests`.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { applyPatch, unflatten, listForm, isKeyed } from '../js/patch.js';

test('RFC 7396, appendix A', () => {
  const cases = [
    [{ a: 'b' }, { a: 'c' }, { a: 'c' }],
    [{ a: 'b' }, { b: 'c' }, { a: 'b', b: 'c' }],
    [{ a: 'b' }, { a: null }, {}],
    [{ a: 'b', b: 'c' }, { a: null }, { b: 'c' }],
    [{ a: ['b'] }, { a: 'c' }, { a: 'c' }],
    [{ a: 'c' }, { a: ['b'] }, { a: ['b'] }],
    [{ a: { b: 'c' } }, { a: { b: 'd', c: null } }, { a: { b: 'd' } }],
    [{ a: [{ b: 'c' }] }, { a: [1] }, { a: [1] }],
    [['a', 'b'], ['c', 'd'], ['c', 'd']],
    [{ a: 'b' }, ['c'], ['c']],
    [{ a: 'foo' }, null, null],
    [{ a: 'foo' }, 'bar', 'bar'],
    [{ e: null }, { a: 1 }, { e: null, a: 1 }],
    [[1, 2], { a: 'b', c: null }, { a: 'b' }],
    [{}, { a: { bb: { ccc: null } } }, { a: { bb: {} } }],
  ];
  for (const [target, patch, result] of cases) assert.deepEqual(applyPatch(target, patch), result);
});

test('what a patch leaves alone keeps its identity', () => {
  const torrent = { id: 'a', name: 'Film', progress: 0.5 };
  const other = { id: 'b', name: 'Song', progress: 1 };
  const state = { torrents: { '@items': { a: torrent, b: other }, '@order': ['a', 'b'] }, statistics: { downloadRate: 1 } };
  const next = applyPatch(state, { torrents: { '@items': { a: { progress: 0.6 } } } });
  assert.notEqual(next, state);
  assert.equal(next.statistics, state.statistics);
  assert.equal(next.torrents['@items'].b, other);
  assert.notEqual(next.torrents['@items'].a, torrent);
  assert.equal(next.torrents['@items'].a.progress, 0.6);
  assert.equal(torrent.progress, 0.5, 'the state before stays as it was');
  assert.equal(applyPatch(state, {}), state);
  assert.equal(applyPatch(state, { statistics: { downloadRate: 1 } }), state);
});

test('"__proto__" from a stranger stays an ordinary member', () => {
  const state = JSON.parse('{"items": {"@items": {}, "@order": []}}');
  const patch = JSON.parse('{"items": {"@items": {"__proto__": {"id": "__proto__", "title": "x"}}, "@order": ["__proto__"]}}');
  const next = applyPatch(state, patch);
  assert.equal(Object.getPrototypeOf(next.items['@items']), Object.prototype);
  assert.ok(Object.hasOwn(next.items['@items'], '__proto__'));
  assert.deepEqual(listForm(next.items), [{ id: '__proto__', title: 'x' }]);
  assert.equal({}.title, undefined);
});

test('lists by id become the bridge’s lists again, in their order', () => {
  const travelling = {
    torrents: { '@items': { a: { id: 'a' }, b: { id: 'b' } }, '@order': ['b', 'a', 'gone'] },
    labels: { '@items': { Films: { name: 'Films', count: 2 } }, '@order': ['Films'] },
    trackers: [],
    statistics: { downloadRate: 5 },
  };
  const plain = unflatten('update', travelling);
  assert.deepEqual(plain.torrents.map((torrent) => torrent.id), ['b', 'a']);
  assert.deepEqual(plain.labels, [{ name: 'Films', count: 2 }]);
  assert.deepEqual(plain.trackers, []);
  assert.equal(plain.statistics, travelling.statistics);
});

test('each feed’s items, which travel by id inside an object', () => {
  const travelling = {
    feeds: { '@items': { f: { id: 'f', title: 'News' } }, '@order': ['f'] },
    items: { f: { '@items': { 1: { id: '1' }, 2: { id: '2' } }, '@order': ['2', '1'] } },
    isRefreshing: false,
  };
  const plain = unflatten('feeds', travelling);
  assert.deepEqual(plain.feeds, [{ id: 'f', title: 'News' }]);
  assert.deepEqual(plain.items.f.map((item) => item.id), ['2', '1']);
});

test('a topic of a newer server is turned back too', () => {
  const plain = unflatten('web', { downloads: { '@items': { x: { id: 'x' } }, '@order': ['x'] }, hasLoaded: true });
  assert.deepEqual(plain.downloads, [{ id: 'x' }]);
  assert.equal(plain.hasLoaded, true);
});

test('only objects with exactly the two members are lists', () => {
  assert.equal(isKeyed({ '@items': {}, '@order': [] }), true);
  assert.equal(isKeyed({ '@items': {}, '@order': [], more: 1 }), false);
  assert.equal(isKeyed({ '@items': [], '@order': [] }), false);
  const keyed = { '@items': { a: { id: 'a' } }, '@order': ['a'] };
  assert.equal(listForm(keyed), listForm(keyed), 'the same keyed object gives the same list');
});

test('a whole state, then changes, as a server sends them', () => {
  const flatten = (torrents) => ({ '@items': Object.fromEntries(torrents.map((t) => [t.id, t])), '@order': torrents.map((t) => t.id) });
  let state = { torrents: flatten([{ id: 'a', progress: 0 }]), statistics: { downloadRate: 0 } };
  state = applyPatch(state, { torrents: { '@items': { b: { id: 'b', progress: 0 } }, '@order': ['a', 'b'] }, statistics: { downloadRate: 10 } });
  state = applyPatch(state, { torrents: { '@items': { a: null }, '@order': ['b'] } });
  const plain = unflatten('update', state);
  assert.deepEqual(plain.torrents, [{ id: 'b', progress: 0 }]);
  assert.equal(plain.statistics.downloadRate, 10);
});

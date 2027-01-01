// The page's other pure parts: what the screens see in the store (own changes shown at once and taken back), the words'
// placeholders, the WebAuthn forms, and QR codes that follow the standard.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Store, changeItems, withoutItems } from '../js/store.js';
import { format, matchLanguage, t } from '../js/i18n.js';
import { toBase64url, fromBase64url, creationOptions, requestOptions, credentialJSON } from '../js/auth.js';
import { encode, versionFor, dataCodewords } from '../js/qr.js';
import { moveWords } from '../js/screens/common.js';

const travelling = (torrents) => ({ torrents: { '@items': Object.fromEntries(torrents.map((t) => [t.id, t])), '@order': torrents.map((t) => t.id) } });

test('a change only fits the state it was made from', () => {
  const store = new Store();
  store.setState('update', 3, travelling([{ id: 'a', activity: 'downloading' }]));
  assert.equal(store.change('update', 5, 4, {}), false, 'a gap needs the whole state again');
  assert.equal(store.change('update', 4, 3, { torrents: { '@items': { a: { activity: 'seeding' } } } }), true);
  assert.equal(store.value('update').torrents[0].activity, 'seeding');
  assert.equal(store.seq('update'), 4);
});

test('a kept state is old, and takes no changes until the server sends it whole', () => {
  const store = new Store();
  store.setState('update', 9, travelling([{ id: 'a' }]), { old: true });
  assert.equal(store.isOld('update'), true);
  assert.equal(store.change('update', 10, 9, {}), false);
  store.setState('update', 1, travelling([{ id: 'a' }]));
  assert.equal(store.isOld('update'), false);
  store.markOld();
  assert.equal(store.isOld('update'), true);
});

test('own changes show at once and go when refused', () => {
  const store = new Store();
  store.setState('update', 1, travelling([{ id: 'a', activity: 'downloading' }, { id: 'b', activity: 'seeding' }]));
  const pause = store.optimistic('update', (state) => changeItems(state, 'torrents', ['a'], () => ({ activity: 'paused' })));
  const remove = store.optimistic('update', (state) => withoutItems(state, 'torrents', ['b']));
  assert.deepEqual(store.value('update').torrents, [{ id: 'a', activity: 'paused' }]);
  pause.revert();
  assert.deepEqual(store.value('update').torrents, [{ id: 'a', activity: 'downloading' }]);
  remove.revert();
  assert.equal(store.value('update').torrents.length, 2);
});

test('words fill their placeholders in order and by number', () => {
  assert.equal(format('%@ of %@', ['1 MB', '2 MB']), '1 MB of 2 MB');
  assert.equal(format('Für %1$@, mit dem Recht „%2$@“.', ['Anna', 'Steuern']), 'Für Anna, mit dem Recht „Steuern“.');
  assert.equal(format('%2$@ %1$@', ['a', 'b']), 'b a');
  assert.equal(format('Transfers: %lld', [3], (n) => `#${n}`), 'Transfers: #3');
  assert.equal(format('100%% done', []), '100% done');
  assert.equal(t('A word the page has no table for'), 'A word the page has no table for');
});

test('the browser’s languages choose one of the eleven', () => {
  assert.equal(matchLanguage(['de-AT', 'en']), 'de');
  assert.equal(matchLanguage(['pt-PT']), 'pt-BR');
  assert.equal(matchLanguage(['zh-TW']), 'zh-Hans');
  assert.equal(matchLanguage(['nl', 'fr-CA']), 'fr');
  assert.equal(matchLanguage(['nl']), 'en');
});

test('files that move are moving until the server’s batch says they moved, or why not', () => {
  const batch = { id: 'b', total: 1, done: 0, failures: {}, isFinished: false, wasCancelled: false, canUndo: false, movesFiles: true };
  assert.deepEqual(moveWords(batch, '/srv/films'), { isDone: false, kind: 'info', text: 'Moving to “/srv/films”' });
  // Before the server names the batch, it's moving all the same.
  assert.equal(moveWords(undefined, '/srv/films').text, 'Moving to “/srv/films”');
  assert.equal(moveWords({ ...batch, total: 3, done: 1 }, '/srv/films').text, 'Moving to “/srv/films”: 1 of 3');
  assert.deepEqual(moveWords({ ...batch, done: 1, isFinished: true, canUndo: true }, '/srv/films'), { isDone: true, kind: 'success', text: 'Moved to “/srv/films”' });
  const failed = moveWords({ ...batch, done: 1, isFinished: true, failures: { a: 'There’s not enough space on the disk.' } }, '/srv/films');
  assert.deepEqual(failed, { isDone: true, kind: 'error', text: 'Couldn’t Move the Files There’s not enough space on the disk.' });
  assert.equal(moveWords({ ...batch, total: 3, done: 1, isFinished: true, wasCancelled: true }, '/srv/films').text, 'Stopped after 1 of 3');
  // What a server sends that isn't a batch's numbers is never shown as one.
  assert.equal(moveWords({ ...batch, total: 'many', done: -4 }, '/srv/films').text, 'Moving to “/srv/films”');
  assert.equal(moveWords({ ...batch, isFinished: 'yes' }, '/srv/films').isDone, false);
  assert.equal(moveWords({ ...batch, isFinished: true, failures: { a: 7 } }, '/srv/films').kind, 'success');
});

test('base64url both ways, and nothing else', () => {
  const bytes = new Uint8Array([0, 255, 62, 63, 250, 1]);
  const text = toBase64url(bytes);
  assert.match(text, /^[A-Za-z0-9_-]+$/);
  assert.deepEqual(new Uint8Array(fromBase64url(text)), bytes);
  assert.throws(() => fromBase64url('not base64url!'));
  assert.throws(() => fromBase64url(42));
});

test('WebAuthn options from the server’s JSON, where the browser can’t parse them itself', () => {
  const challenge = toBase64url(new Uint8Array(32).fill(7));
  const creation = creationOptions({ challenge, rp: { id: 'nas.example', name: 'Swirl' }, user: { id: toBase64url(new Uint8Array([1, 2])), name: 'anna', displayName: 'Anna' }, pubKeyCredParams: [{ type: 'public-key', alg: -7 }], excludeCredentials: [{ type: 'public-key', id: toBase64url(new Uint8Array([9])) }] });
  assert.ok(creation.challenge instanceof ArrayBuffer);
  assert.equal(creation.challenge.byteLength, 32);
  assert.deepEqual(new Uint8Array(creation.user.id), new Uint8Array([1, 2]));
  assert.deepEqual(new Uint8Array(creation.excludeCredentials[0].id), new Uint8Array([9]));
  const request = requestOptions({ challenge, rpId: 'nas.example', userVerification: 'required' });
  assert.deepEqual(request.allowCredentials, []);
  assert.equal(request.rpId, 'nas.example');
});

test('a credential in the JSON form the server takes', () => {
  const buffer = (...values) => new Uint8Array(values).buffer;
  const json = credentialJSON({
    id: 'AQI', rawId: buffer(1, 2), type: 'public-key', authenticatorAttachment: 'platform', getClientExtensionResults: () => ({}),
    response: { clientDataJSON: buffer(3), authenticatorData: buffer(4), signature: buffer(5), userHandle: buffer(6) },
  });
  assert.deepEqual(json, { id: 'AQI', rawId: 'AQI', type: 'public-key', authenticatorAttachment: 'platform', clientExtensionResults: {}, response: { clientDataJSON: 'Aw', authenticatorData: 'BA', signature: 'BQ', userHandle: 'Bg' } });
});

// Reads the 15 format bits next to the top-left finder, as a reader would.
function formatBits(modules) {
  let bits = 0;
  const at = (x, y) => (modules[y][x] ? 1 : 0);
  const order = [[8, 0], [8, 1], [8, 2], [8, 3], [8, 4], [8, 5], [8, 7], [8, 8], [7, 8], [5, 8], [4, 8], [3, 8], [2, 8], [1, 8], [0, 8]];
  order.forEach(([x, y], i) => { bits |= at(x, y) << i; });
  return bits;
}

test('QR codes for an authenticator follow the standard', () => {
  const uri = 'otpauth://totp/Swirl:anna?secret=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP&issuer=Swirl&algorithm=SHA1&digits=6&period=30';
  const version = versionFor(new TextEncoder().encode(uri).length);
  assert.ok(version >= 5 && version <= 8, `version ${version}`);
  assert.equal(dataCodewords(1), 16);
  assert.equal(dataCodewords(10), 216);
  const modules = encode(uri);
  const size = modules.length;
  assert.equal(size, version * 4 + 17);
  assert.ok(modules.every((row) => row.length === size));
  // The finders: dark edge, light ring, dark centre, in three corners.
  for (const [x, y] of [[0, 0], [size - 7, 0], [0, size - 7]]) {
    assert.equal(modules[y][x], true);
    assert.equal(modules[y + 1][x + 1], false);
    assert.equal(modules[y + 3][x + 3], true);
  }
  // Timing pattern and the dark module.
  for (let i = 8; i < size - 8; i++) assert.equal(modules[6][i], i % 2 === 0);
  assert.equal(modules[size - 8][8], true);
  // Format information: level M, a valid BCH code, and the same in both copies.
  const bits = formatBits(modules) ^ 0x5412;
  const data = bits >> 10;
  assert.equal(data >> 3, 0, 'error correction level M');
  let rest = data;
  for (let i = 0; i < 10; i++) rest = (rest << 1) ^ ((rest >>> 9) * 0x537);
  assert.equal(bits, (data << 10) | rest);
  let second = 0;
  for (let i = 0; i < 8; i++) second |= (modules[8][size - 1 - i] ? 1 : 0) << i;
  for (let i = 8; i < 15; i++) second |= (modules[size - 15 + i][8] ? 1 : 0) << i;
  assert.equal(second, formatBits(modules));
  assert.equal(encode('x'.repeat(700)), null, 'too long for version 20');
});

// The parts of the page's form for a server's cloud connection (screens/connection.js) that need no page: the services and
// their fields as the bridge has them, and the fingerprint of an SFTP server's key from what the server answered.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { PROVIDERS, sameFingerprint, fingerprintIn } from '../js/screens/connection.js';

test('the services and their fields are the bridge’s, in the apps’ order', () => {
  assert.deepEqual(PROVIDERS.map((kind) => kind.id), ['backblaze', 'r2', 's3', 'azure', 'gcs', 'sftp', 'ftp', 'smb', 'webdav']);
  assert.deepEqual(PROVIDERS.find((kind) => kind.id === 'sftp').fields, ['host', 'port', 'username', 'password', 'privateKey']);
  assert.deepEqual(PROVIDERS.find((kind) => kind.id === 'smb').fields, ['host', 'port', 'share', 'folder', 'security', 'username', 'password', 'domain']);
  for (const kind of PROVIDERS) assert.equal(new Set(kind.fields).size, kind.fields.length, kind.id);
});

test('a fingerprint comes only with the errors that ask about a server’s key', () => {
  const shown = 'SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg';
  for (const code of ['unknownServer', 'serverKeyChanged', 'wrongFingerprint']) assert.equal(fingerprintIn({ code, detail: shown }), shown);
  assert.equal(fingerprintIn({ code: 'notFound', detail: shown }), null);
  assert.equal(fingerprintIn({ code: 'unknownServer' }), null);
  assert.equal(fingerprintIn(null), null);
  // What a server answers is a stranger's: anything that can't be a fingerprint isn't shown as one.
  for (const detail of ['', 'short', 'SHA256:a b', 'SHA256:\nabc', 'x'.repeat(129), 'SHA256:\u202eabcdefgh', 42]) {
    assert.equal(fingerprintIn({ code: 'unknownServer', detail }), null, String(detail));
  }
});

test('a typed fingerprint is compared in OpenSSH’s form, with or without its prefix and padding', () => {
  const shown = 'SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg';
  assert.equal(sameFingerprint(shown, shown), true);
  assert.equal(sameFingerprint(shown, ' uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg= '), true);
  assert.equal(sameFingerprint(shown, 'SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpH'), false);
  // MD5's form, hexadecimal and half a fingerprint can only be compared by the server.
  assert.equal(sameFingerprint(shown, '16:27:ac:a5:76:28:2d:36:63:1b:56:4d:eb:df:a6:48'), null);
  assert.equal(sameFingerprint(shown, 'SHA256:uNiVzt'), null);
  assert.equal(sameFingerprint(shown, ''), null);
});

// The pure parts of the server's own pages (screens/server.js and the pages it opens): what they send to the server, how
// they read what comes back, which can be anything, and the files the browser makes itself.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { csvCell, isServerPath, timeField, fieldMinutes, weekOrder, copyOf } from '../js/screens/server-common.js';
import { daysWords, planTitle, planProblem, newPlan, timelineRows } from '../js/screens/plans.js';
import { exceptionWords, proxyArguments, proxyProblem, wayWords, showEmergency } from '../js/screens/route.js';
import { folderFrom, folderProblem, folderName } from '../js/screens/watched.js';
import { backupPath, mappings, reportLines, restartWords, moveInArguments } from '../js/screens/backups.js';
import { isAddress, hostOf, intervalWords } from '../js/screens/bans.js';
import { sinceDay, cleanEntries, historyRows, historyCSV, historyJSON } from '../js/screens/statistics.js';
import { moves, webAddress } from '../js/screens/web-downloads.js';

test('a time plan is said in words, and the editor refuses what the engine couldn’t use', () => {
  assert.equal(daysWords([1, 2, 3, 4, 5, 6, 7]), 'Every Day');
  assert.equal(daysWords([6, 2, 4, 3, 5]), 'Weekdays');
  assert.equal(daysWords([7, 1]), 'Weekend');
  assert.equal(daysWords([]), 'No days');
  const plan = newPlan('night');
  assert.deepEqual(plan, { id: 'night', name: '', isEnabled: true, days: [2, 3, 4, 5, 6], start: 1320, end: 360, action: { kind: 'pause' }, categories: [] });
  assert.equal(planTitle({ ...plan, name: '  Night  ' }), 'Night');
  assert.equal(planTitle(plan), 'Pause · Weekdays');
  assert.equal(planProblem(plan), null);
  assert.equal(planProblem({ ...plan, days: [] }), 'Choose at least one day.');
  assert.equal(planProblem({ ...plan, action: { kind: 'limits' } }), 'Choose a limit, or let the plan pause transfers.');
  assert.equal(planProblem({ ...plan, action: { kind: 'limits', upload: 1024 } }), null);
  assert.equal(planProblem({ ...plan, onlySome: true, categories: [] }), 'Choose at least one category.');
});

test('times of a plan go to and from the time field, and the week starts where the language starts it', () => {
  assert.equal(timeField(0), '00:00');
  assert.equal(timeField(1320), '22:00');
  // The end of a day is midnight, which the engine reads the same.
  assert.equal(timeField(1440), '00:00');
  assert.equal(fieldMinutes('06:30'), 390);
  assert.equal(fieldMinutes('24:00'), null);
  assert.equal(fieldMinutes('7:61'), null);
  assert.equal(fieldMinutes(''), null);
  assert.deepEqual(weekOrder('de'), [2, 3, 4, 5, 6, 7, 1]);
  assert.deepEqual([...weekOrder('en-US')].sort(), [1, 2, 3, 4, 5, 6, 7]);
});

test('the week of the plans shows only spans in which one applies, with names, and nothing that isn’t one', () => {
  const plans = [{ id: 'a', name: 'Night', action: { kind: 'pause' }, days: [1] }];
  const rows = timelineRows([
    { start: 100, end: 200, active: ['a'] },
    { start: 200, end: 300, active: [] },
    { start: 300, end: 250, active: ['a'] },
    { start: 'x', end: 400, active: ['a'] },
    { start: 400, end: 500, active: ['gone'] },
    null,
  ], plans);
  assert.deepEqual(rows, [{ start: 100, end: 200, names: ['Night'] }, { start: 400, end: 500, names: ['A plan that was removed'] }]);
  assert.deepEqual(timelineRows('not a list', plans), []);
  assert.equal(timelineRows(Array.from({ length: 100 }, (_, i) => ({ start: i, end: i + 1, active: ['a'] })), plans).length, 60);
});

test('the proxy’s form never sends a password it wasn’t given, and keeps the proxy’s id', () => {
  const existing = { id: 'p1', kind: 'socks5', host: 'old', port: 1080, username: 'anna', network: { type: 'interface', interface: { name: 'wg0' } } };
  const form = { kind: 'http', host: ' proxy.example ', port: '3128', username: ' anna ', password: '', network: 'keep' };
  assert.deepEqual(proxyArguments(form, existing), { proxy: { id: 'p1', kind: 'http', host: 'proxy.example', port: 3128, username: 'anna', network: existing.network } });
  assert.equal(proxyArguments({ ...form, password: 'secret' }, existing).password, 'secret');
  assert.deepEqual(proxyArguments({ ...form, network: 'vpn' }, existing).proxy.network, { type: 'vpn' });
  assert.equal(proxyProblem(form), null);
  assert.match(proxyProblem({ ...form, host: '' }), /Address/);
  assert.match(proxyProblem({ ...form, host: 'a b' }), /Address/);
  assert.match(proxyProblem({ ...form, port: '70000' }), /Port/);
  assert.match(proxyProblem({ ...form, username: 'a:b' }), /Name/);
  assert.equal(proxyProblem({ ...form, kind: 'socks5', username: 'a:b' }), null);
  assert.match(proxyProblem({ ...form, username: '', password: 'x' }), /Name/);
  assert.equal(exceptionWords({ type: 'domain', value: 'home.arpa' }), '*.home.arpa');
  assert.equal(exceptionWords({ type: 'network', value: '192.168.1.0/24' }), '192.168.1.0/24');
  assert.equal(exceptionWords({ type: 'localNetwork' }), 'Devices on my local network');
  assert.equal(exceptionWords({ type: 'later' }), '');
  assert.equal(wayWords({ type: 'interface', interface: { name: 'eth0' } }), 'Only through “eth0”');
});

test('the route’s emergency is said when it comes and when its words change, not each time the page is drawn again', () => {
  // What a screen reader would hear: the banner arriving in the alert's region, and new words while it's there.
  let said = 0;
  const region = { append(child) { child.parentNode = region; said += 1; } };
  const banner = {
    parentNode: null, words: '',
    get textContent() { return this.words; },
    set textContent(value) { this.words = value; if (this.parentNode) said += 1; },
    remove() { this.parentNode = null; },
  };
  showEmergency(region, banner, 'The VPN is gone, so everything waits for it.');
  showEmergency(region, banner, 'The VPN is gone, so everything waits for it.');
  assert.equal(said, 1);
  assert.equal(banner.parentNode, region);
  showEmergency(region, banner, 'The proxy is gone, so what goes through it is off.');
  assert.equal(said, 2);
  for (const nothing of [undefined, '', '  ', 42]) showEmergency(region, banner, nothing);
  assert.equal(banner.parentNode, null);
  assert.equal(said, 2);
  showEmergency(region, banner, 'The VPN is gone, so everything waits for it.');
  assert.equal(said, 3);
  assert.equal(banner.textContent, 'The VPN is gone, so everything waits for it.');
});

test('a watched folder keeps what the form doesn’t show, and says where it is', () => {
  const existing = { id: 'w', name: 'Old', path: '/srv/old', tree: 'content://tree', bookmark: 'AAAA', isEnabled: false, category: 'tv', moveTo: { name: 'x', path: '/srv/x' } };
  const folder = folderFrom({ path: '/srv/torrents/', name: '', category: '', includesSubfolders: true, addsPaused: false, afterwards: 'leave', moveTo: '/srv/done' }, existing);
  assert.deepEqual(folder, { id: 'w', name: 'torrents', path: '/srv/torrents/', tree: 'content://tree', bookmark: 'AAAA', isEnabled: false, includesSubfolders: true, addsPaused: false, afterwards: 'leave' });
  const moving = folderFrom({ path: '/srv/in', name: 'In', category: 'films', includesSubfolders: false, addsPaused: true, afterwards: 'move', moveTo: ' /srv/done ' }, existing);
  assert.equal(moving.category, 'films');
  assert.deepEqual(moving.moveTo, { name: 'done', path: '/srv/done' });
  assert.equal(folderFrom({ path: '/a', name: '', category: '', afterwards: 'shred', moveTo: '' }, existing).afterwards, 'leave');
  const folders = [{ id: 'w', path: '/srv/in' }, { id: 'v', path: '/srv/other' }];
  assert.equal(folderProblem({ path: 'srv/in', afterwards: 'leave', moveTo: '' }, folders, 'w'), 'A folder on the server starts with “/”.');
  assert.equal(folderProblem({ path: '/srv/other', afterwards: 'leave', moveTo: '' }, folders, 'w'), 'Swirl watches this folder already.');
  assert.equal(folderProblem({ path: '/srv/in', afterwards: 'move', moveTo: 'done' }, folders, 'w'), 'A folder on the server starts with “/”.');
  assert.equal(folderProblem({ path: '/srv/in', afterwards: 'move', moveTo: '' }, folders, 'w'), null);
  assert.equal(folderName('/'), '/');
});

test('paths on the server are whole, short enough and without NUL, as remote control checks them', () => {
  assert.equal(isServerPath('/srv/a'), true);
  assert.equal(isServerPath('srv/a'), false);
  assert.equal(isServerPath('/srv/a\0b'), false);
  assert.equal(isServerPath(`/${'é'.repeat(2100)}`), false);
  assert.equal(isServerPath(42), false);
});

test('a backup’s file, its folders and what a restore says', () => {
  assert.equal(backupPath('/srv/dl/', new Date(Date.UTC(2026, 2, 29, 14, 5, 0))), '/srv/dl/Swirl Backup 2026-03-29 14-05-00.swirlbackup');
  assert.deepEqual(mappings([{ from: 'D:\\Films', to: ' /srv/films ' }, { from: '/srv/a', to: '/srv/a' }, { from: '/x', to: '' }, { from: '/y', to: 'relative' }, { from: '', to: '/z' }]), [{ from: 'D:\\Films', to: '/srv/films' }]);
  const lines = reportLines({ added: 2, replaced: 'x', problems: ['One', 7, ...Array.from({ length: 25 }, (_, i) => `P${i}`)] });
  assert.equal(lines[0], 'Added: 2');
  assert.equal(lines[1], 'Replaced: 0');
  assert.equal(lines.length, 5 + 20 + 1);
  assert.deepEqual(reportLines(null), []);
  assert.match(restartWords({ restarts: true, needsRestart: false }), /starting again/);
  assert.match(restartWords({ restarts: false, needsRestart: true, restartLater: 'busy' }), /cut off.*come back when Swirl Server starts again/);
  assert.equal(restartWords({ needsRestart: true }), 'The settings and feeds come back when Swirl Server starts again.');
  assert.equal(restartWords({ needsRestart: false }), null);
});

test('a preview of moving in changes nothing on the server, and moving in makes only the categories chosen', async () => {
  const calls = [];
  const app = {
    can: () => true,
    act: async (method, args) => {
      calls.push([method, args]);
      return { ok: true, value: { Films: 'c1', Shows: 'c2' } };
    },
  };
  const choices = { token: 't', folders: [{ from: 'D:\\Films', to: '/srv/films' }], fallback: '', keepsStates: false, check: 'quick', makesCategories: true, categories: ['Films', 'Shows'] };
  const preview = await moveInArguments(app, choices, { movingIn: false });
  assert.deepEqual(calls, []);
  assert.deepEqual(preview, { token: 't', folders: choices.folders, keepsStates: false, check: 'quick', categoriesBecomeLabels: false });
  const moving = await moveInArguments(app, { ...choices, fallback: '/srv/rest' }, { movingIn: true });
  assert.deepEqual(calls, [['import.makeCategories', { names: ['Films', 'Shows'] }]]);
  assert.deepEqual(moving.categories, { Films: 'c1', Shows: 'c2' });
  assert.equal(moving.fallbackFolder, '/srv/rest');
  // Without the choice, none are made, and theirs become labels.
  const labels = await moveInArguments(app, { ...choices, makesCategories: false }, { movingIn: true });
  assert.equal(calls.length, 1);
  assert.equal(labels.categoriesBecomeLabels, true);
  assert.equal(labels.categories, undefined);
  // A server that refuses to make them stops the moving in before anything comes.
  const refusal = { code: 'forbidden' };
  const refusing = { can: () => true, act: async () => ({ ok: false, error: refusal }) };
  await assert.rejects(moveInArguments(refusing, choices, { movingIn: true }), (error) => error === refusal);
});

test('an address to ban is one, and a peer’s loses its port', () => {
  for (const address of ['203.0.113.7', '2001:db8::1', '::ffff:10.0.0.1']) assert.equal(isAddress(address), true, address);
  for (const address of ['256.1.1.1', 'example.org', '1.2.3', '', '203.0.113.7:6881 ', 'a:b:c:d:e:f:g:h:i:j:k:l:m:n:o:p:q:r:s:t:u:v:w:x']) assert.equal(isAddress(address), false, address);
  assert.equal(hostOf('203.0.113.7:6881'), '203.0.113.7');
  assert.equal(hostOf('[2001:db8::1]:51413'), '2001:db8::1');
  assert.equal(hostOf('2001:db8::1'), '2001:db8::1');
  assert.equal(hostOf(undefined), '');
  assert.equal(intervalWords(0), 'Only by hand');
  assert.equal(intervalWords(12), 'Every 12 hours');
});

test('the history is read with care, added up, and saved as the server would save it', () => {
  const entries = cleanEntries([
    { day: '2026-03-28', category: 'tv', tracker: 'a.example', downloaded: 100, uploaded: 50, finished: 1 },
    { day: '2026-03-29', category: '', tracker: '=HYPERLINK("x")', downloaded: 10, uploaded: -5, finished: 2 },
    { day: '2026-03-29', category: 'tv', tracker: 'a.example', downloaded: 1, uploaded: 1, finished: 0 },
    { day: 'yesterday', downloaded: 1 },
    { day: '2026-03-30', category: 7, tracker: null, downloaded: 'many', uploaded: Infinity },
    null,
  ]);
  assert.equal(entries.length, 4);
  assert.deepEqual(entries[3], { day: '2026-03-30', category: '', tracker: '', downloaded: 0, uploaded: 0, finished: 0 });
  assert.deepEqual(historyRows(entries, 'day').map((row) => row.key), ['2026-03-30', '2026-03-29', '2026-03-28']);
  assert.deepEqual(historyRows(entries, 'category')[0], { key: 'tv', downloaded: 101, uploaded: 51, finished: 1 });
  const csv = historyCSV(entries.slice(0, 2), { tv: 'Shows, "new"' });
  assert.equal(csv, 'Day,Category,Tracker,Downloaded,Uploaded,Finished\r\n2026-03-28,"Shows, ""new""",a.example,100,50,1\r\n2026-03-29,,"\'=HYPERLINK(""x"")",10,0,2\r\n');
  assert.equal(csvCell('+1'), "'+1");
  const json = JSON.parse(historyJSON(entries.slice(0, 1), { tv: 'Shows' }));
  assert.deepEqual(json, [{ category: 'tv', categoryName: 'Shows', day: '2026-03-28', downloaded: 100, finished: 1, tracker: 'a.example', uploaded: 50 }]);
  assert.equal(sinceDay(7, new Date(2026, 2, 29, 23, 0)), '2026-03-23');
  assert.equal(sinceDay(1, new Date(2026, 0, 1, 0, 30)), '2026-01-01');
});

test('a web download moves only where it isn’t, and only web addresses replace its link', () => {
  assert.deepEqual(moves(0, 3).map((move) => [move.label, move.to]), [['down', 1], ['bottom', 2]]);
  assert.deepEqual(moves(1, 3).map((move) => move.to), [0, 0, 2, 2]);
  assert.deepEqual(moves(0, 1), []);
  assert.equal(webAddress(' https://example.org/file.iso?token=1 '), 'https://example.org/file.iso?token=1');
  for (const text of ['ftp://example.org/a', 'https://exa mple.org', 'javascript:alert(1)', '', null]) assert.equal(webAddress(text), null, String(text));
});

test('a copy of a setting is the page’s own to change', () => {
  const original = { plans: [{ id: 'a', days: [1] }] };
  const copy = copyOf(original);
  copy.plans[0].days.push(2);
  assert.deepEqual(original.plans[0].days, [1]);
  assert.equal(copyOf(undefined), undefined);
});

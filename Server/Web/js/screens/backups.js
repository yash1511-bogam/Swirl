// A server's backups and moving in: what's under way, backing up into a file on the server (always with a password from
// afar), the automatic copies and their settings, restoring from a copy or a file with a preview and the folders on the
// server, moving in from another app's list, exporting the transfers, and the library's health with its repair. Everything
// stays on the server: files are paths there, and what comes back stays in the folders other devices may name. A restore that
// left settings and feeds for the engine's next start says whether the server starts it again now (Docs/REMOTE.md).

import { h, uid } from '../dom.js';
import { t, N, bytes, date, percent, number } from '../i18n.js';
import { button, toggle, choices, group, row, field, confirm, sheet, segmented, progress, notHere } from '../ui.js';
import { pageFrame, live, onlyManagers, problemLine, say, isServerPath } from './server-common.js';

const WORK = {
  backup: N('Backing Up'), automatic: N('Making an Automatic Backup'), opening: N('Opening the Backup'), restore: N('Restoring'),
  scan: N('Reading the Other App’s List'), importing: N('Moving In'), export: N('Exporting'), repair: N('Repairing the Library'),
};
const STAGES = {
  preparing: N('Getting ready'), writing: N('Backing Up'), reading: N('Reading'), checking: N('Checking files'), adding: N('Adding transfers'),
  exporting: N('Exporting'), repairing: N('Repairing'),
};
const CLIENTS = [
  { value: '', label: N('Find it automatically') },
  { value: 'qBittorrent', label: 'qBittorrent' },
  { value: 'transmission', label: 'Transmission' },
  { value: 'deluge', label: 'Deluge' },
  { value: 'uTorrent', label: 'µTorrent' },
];
const PARTS = ['transfers', 'settings', 'feeds', 'connections'];

/** A new backup's file in the usual download folder: "Swirl Backup 2026-03-29 14-05-00.swirlbackup", as the apps name them. */
export function backupPath(folder, now = new Date()) {
  const pad = (value) => String(value).padStart(2, '0');
  const stamp = `${now.getUTCFullYear()}-${pad(now.getUTCMonth() + 1)}-${pad(now.getUTCDate())} ${pad(now.getUTCHours())}-${pad(now.getUTCMinutes())}-${pad(now.getUTCSeconds())}`;
  const base = String(folder ?? '').replace(/\/+$/, '');
  return `${base}/Swirl Backup ${stamp}.swirlbackup`;
}

/** The folder mappings to send: only those that move a folder, each to a whole path on the server. */
export function mappings(pairs) {
  return pairs.map(({ from, to }) => ({ from, to: String(to ?? '').trim() })).filter((pair) => pair.from && pair.to && pair.to !== pair.from && pair.to.startsWith('/'));
}

/** What a restore or an import did with transfers, in lines. */
export function reportLines(report) {
  if (!report) return [];
  const count = (key) => number(Number.isInteger(report[key]) ? report[key] : 0);
  const lines = [
    `${t('Added')}: ${count('added')}`, `${t('Replaced')}: ${count('replaced')}`, `${t('There already')}: ${count('alreadyHere')}`,
    `${t('Files not found')}: ${count('withoutFiles')}`, `${t('Being checked in full')}: ${count('checking')}`,
  ];
  const problems = Array.isArray(report.problems) ? report.problems.filter((item) => typeof item === 'string') : [];
  return [...lines, ...problems.slice(0, 20), problems.length > 20 ? t('And %lld more', problems.length - 20) : null].filter(Boolean);
}

/** What happens to the settings and feeds that a restore brought (the server's EngineRestart), or null. */
export function restartWords(answer) {
  if (answer?.restarts === true) return t('Swirl Server is starting again to put the restored settings and feeds in place. Its transfers go on by themselves.');
  if (answer?.needsRestart !== true) return null;
  const why = {
    busy: t('It doesn’t start again now, since it’s making a backup, a torrent or another restore, which that would cut off.'),
    stopping: t('The server is stopping.'),
    notRunning: t('The server’s engine isn’t running now.'),
  }[answer.restartLater];
  return [why, t('The settings and feeds come back when Swirl Server starts again.')].filter(Boolean).join(' ');
}

/**
 * What Move In sends to `import.preview` and `import.run`, which take the same choices. Only moving in makes Swirl categories of the
 * other app's, and only when the person chose that, just before the transfers come: a preview changes nothing on the server. Those that
 * are there already of the same name are taken, by the server and by the preview alike.
 */
export async function moveInArguments(app, { token, folders, fallback, keepsStates, check, makesCategories, categories }, { movingIn }) {
  const args = { token, folders, keepsStates, check, categoriesBecomeLabels: !makesCategories };
  // Leaving it out is none; an empty path would be no path at all.
  if (fallback) args.fallbackFolder = fallback;
  if (movingIn && makesCategories && categories.length && app.can('import.makeCategories')) {
    const made = await app.act('import.makeCategories', { names: categories.slice(0, 100) });
    if (!made.ok) throw made.error;
    args.categories = made.value ?? {};
  }
  return args;
}

export function mount(app, container) {
  const body = pageFrame(app, container, t('Backups'));
  let health = null;
  if (app.can('backup.health')) {
    app.ask('backup.health').then((answer) => { health = answer?.isHealthy === false ? 'damaged' : 'whole'; view.refresh(); }, () => { health = null; });
  }

  function underWay(state) {
    const work = state.work;
    const items = [];
    if (state.restarting) items.push(h('p', { class: 'banner', attrs: { role: 'status' }, text: t('Swirl Server is starting again to put the restored settings and feeds in place. Its transfers go on by themselves.') }));
    else if (state.waitsForRestart) items.push(h('p', { class: 'banner', dataset: { kind: 'warning' }, text: t('The settings and feeds come back when Swirl Server starts again.') }));
    if (!work) return items;
    const bar = progress(t(WORK[work.kind] ?? 'Backing Up'));
    const fraction = work.total ? (work.done ?? 0) / work.total : 0;
    bar.update(fraction, 'download', { indeterminate: !work.total });
    items.push(group(t(WORK[work.kind] ?? 'Backing Up'),
      h('p', { class: 'line-sub', text: [work.stage ? t(STAGES[work.stage] ?? 'Reading') : null, work.total ? `${percent(fraction)} · ${work.done ?? 0} / ${work.total}` : null, work.item ?? null].filter(Boolean).join(' · ') }),
      bar,
      app.can('backup.cancel') ? h('div', { class: 'tools' }, button(t('Stop'), { icon: 'stop', onClick: () => app.act('backup.cancel') })) : null));
    return items;
  }

  function makeOne() {
    if (!app.can('backup.create')) return null;
    return group(t('Back Up'),
      h('p', { class: 'field-hint', text: t('The transfers with their progress, the categories and their rules, the queue’s plans, the feeds and every setting. With a password of its own, the backup is encrypted and also keeps the cloud connections, the feeds’ logins and the proxy’s password.') }),
      h('div', { class: 'tools' },
        button(t('Back Up Now…'), { icon: 'archive', kind: 'prominent', onClick: () => backUp(app) }),
        app.can('backup.export') ? button(t('Export Transfers…'), { icon: 'upload', onClick: () => exportTransfers(app) }) : null));
  }

  function automatic(state, settings) {
    const canSet = app.can('settings.set');
    const on = Boolean(settings.backsUpAutomatically);
    const interval = choices(Array.from({ length: 30 }, (_, i) => ({ value: String(i + 1), label: t('Days between backups: %lld', i + 1) })), String(settings.backupInterval ?? 7), (value) => {
      app.act('settings.set', { backupInterval: Number(value) }, { topic: 'settings', apply: (current) => ({ ...current, backupInterval: Number(value) }) });
    }, { label: t('Days between backups'), disabled: !canSet || !on });
    const kept = choices(Array.from({ length: 50 }, (_, i) => ({ value: String(i + 1), label: t('Backups kept: %lld', i + 1) })), String(settings.backupCopies ?? 5), (value) => {
      app.act('settings.set', { backupCopies: Number(value) }, { topic: 'settings', apply: (current) => ({ ...current, backupCopies: Number(value) }) });
    }, { label: t('Backups kept'), disabled: !canSet || !on });
    const folder = h('input', { type: 'text', value: settings.backupFolderPath ?? '', spellcheck: false, autocomplete: 'off', disabled: !canSet, placeholder: t('Swirl’s Own Folder') });
    const folderProblem = problemLine();
    // Swirl's own folder goes as a null, as the apps send it: a path from another device is never empty (RemoteKit's Rights.swift).
    const setFolder = (text) => app.act('settings.set', { backupFolderPath: text || null }, { topic: 'settings', apply: (current) => ({ ...current, backupFolderPath: text }) });
    folder.addEventListener('change', () => {
      const text = folder.value.trim();
      if (text && !isServerPath(text)) {
        say(folderProblem, t('A folder on the server starts with “/”.'));
        return;
      }
      say(folderProblem, '');
      setFolder(text);
    });
    const ownFolder = canSet && settings.backupFolderPath
      ? h('div', { class: 'tools' }, button(t('Use Swirl’s Own Folder'), { icon: 'folder', onClick: () => {
          folder.value = '';
          say(folderProblem, '');
          // The button goes once the server has it, so the focus waits in the field.
          folder.focus();
          setFolder('');
        } }))
      : null;
    const copies = (state.copies ?? []).slice(0, 50).map((copy) => {
      const nameId = uid('copy');
      const name = String(copy.path ?? '').split('/').pop();
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' }, h('p', { class: 'line-title', id: nameId, text: copy.date ? date(copy.date) : name }), h('p', { class: 'line-sub', text: [bytes(copy.size ?? 0), name].join(' · ') })),
        app.can('backup.open') && app.can('backup.restore')
          ? h('div', { class: 'line-actions' }, button(t('Restore…'), { icon: 'download', attrs: { 'aria-describedby': nameId }, onClick: () => restore(app, { copy: name }) }))
          : null);
    });
    return [
      group(t('Automatic Backups'),
        toggle(t('Back up automatically'), on, (value) => app.act('settings.set', { backsUpAutomatically: value }, { topic: 'settings', apply: (current) => ({ ...current, backsUpAutomatically: value }) }), { disabled: !canSet }),
        h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Automatic Backups') }), interval),
        h('div', { class: 'row' }, h('span', { class: 'row-label' }), kept),
        h('div', { class: 'field' }, field(t('Folder'), folder), folderProblem, ownFolder),
        row(t('Encrypted'), state.automaticCopiesEncrypted ? t('Yes') : t('No')),
        state.automaticProblem ? h('p', { class: 'line field-problem', text: state.automaticProblem }) : null,
        ...(copies.length ? copies : [h('p', { class: 'line quiet', text: t('No automatic copies yet.') })])),
      h('div', { class: 'tools' },
        app.can('backup.makeCopy') ? button(t('Make One Now'), { icon: 'plus', onClick: () => app.act('backup.makeCopy', {}, { success: t('Backed Up') }) }) : null,
        app.can('backup.setPassword') ? button(t('Password for Automatic Backups'), { icon: 'key', onClick: () => automaticPassword(app, state.automaticCopiesEncrypted) }) : null),
    ];
  }

  function restoring() {
    if (!app.can('backup.open') || !app.can('backup.restore')) return null;
    return group(t('Restore'),
      h('p', { class: 'field-hint', text: t('What a backup brings back stays in the folders other devices may use on the server.') }),
      h('div', { class: 'tools' },
        button(t('Restore from Backup…'), { icon: 'download', onClick: () => restoreFromFile(app) }),
        app.can('import.scan') && app.can('import.run') ? button(t('Move In from Another App…'), { icon: 'folder', onClick: () => moveIn(app) }) : null));
  }

  function library() {
    if (!health) return null;
    return group(t('Library'),
      row(t('Library'), health === 'damaged' ? t('Parts of it can’t be read.') : t('It can be read and saved.')),
      app.can('backup.repair') ? h('div', { class: 'tools' }, button(t('Repair Library…'), { icon: 'refresh', onClick: () => repair(app) })) : null);
  }

  function draw() {
    const state = app.store.value('backups');
    const settings = app.store.value('settings');
    if (!state || !settings) return h('p', { class: 'quiet', text: t('Loading…') });
    return [onlyManagers(app, 'backup.create'), ...underWay(state), makeOne(), ...automatic(state, settings), restoring(), library()];
  }

  const view = live(app, body, ['backups', 'settings'], draw);
  return { unmount: () => view.stop() };
}

/** Two password fields that have to match. From afar a backup always has a password, which the server never shows again. */
function passwordFields() {
  const first = h('input', { type: 'password', autocomplete: 'new-password', maxLength: 1024 });
  const again = h('input', { type: 'password', autocomplete: 'new-password', maxLength: 1024 });
  return {
    fields: [field(t('Password'), first), field(t('Again'), again)],
    check: () => (!first.value ? t('This can’t be empty.') : first.value !== again.value ? t('The two passwords aren’t the same.') : null),
    value: () => first.value,
    clear: () => { first.value = ''; again.value = ''; },
  };
}

function backUp(app) {
  const settings = app.store.value('settings') ?? {};
  const path = h('input', { type: 'text', value: backupPath(settings.downloadFolderPath || ''), spellcheck: false, autocomplete: 'off' });
  const password = passwordFields();
  const problem = problemLine();
  const make = button(t('Back Up'), { kind: 'prominent', onClick: async () => {
    let target = path.value.trim();
    if (!isServerPath(target)) return say(problem, t('A folder on the server starts with “/”.'));
    if (!/\.swirlbackup$/i.test(target)) target += '.swirlbackup';
    const mistake = password.check();
    if (mistake) return say(problem, mistake);
    make.disabled = true;
    const result = await app.act('backup.create', { path: target, password: password.value() }, { failure: t('Couldn’t Back Up') });
    password.clear();
    make.disabled = false;
    if (!result.ok) return;
    view.close();
    app.toast(`${t('Backed Up')}: ${result.value?.path ?? target} (${bytes(result.value?.bytes ?? 0)})`, { kind: 'success' });
  } });
  const view = sheet({
    title: t('Back Up Now'),
    content: h('div', { class: 'form' },
      field(t('File on the server'), path, t('In a folder other devices may use on the server.')),
      ...password.fields,
      h('p', { class: 'field-hint', text: t('A backup made from another device is always encrypted. Everything in it is encrypted, also the cloud connections, the feeds’ logins and the proxy’s password. Nobody can open it without the password, and nobody can help if it’s lost.') }),
      problem),
    actions: [button(t('Cancel'), { onClick: () => view.close() }), make],
  });
}

function exportTransfers(app) {
  const settings = app.store.value('settings') ?? {};
  const folder = h('input', { type: 'text', value: settings.downloadFolderPath ?? '', spellcheck: false, autocomplete: 'off' });
  const problem = problemLine();
  const view = sheet({
    title: t('Export Transfers'),
    content: h('div', { class: 'form' },
      field(t('Folder on the server'), folder, t('A new folder with every transfer’s torrent file, a text file with their magnet links, and a list for a spreadsheet.')), problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Export'), { kind: 'prominent', onClick: async () => {
        const target = folder.value.trim();
        if (!isServerPath(target)) return say(problem, t('A folder on the server starts with “/”.'));
        const result = await app.act('backup.export', { folder: target }, { failure: t('Couldn’t Export') });
        if (!result.ok) return;
        view.close();
        app.toast(`${t('Exported')}: ${result.value?.folder ?? target}`, { kind: 'success' });
      } }),
    ],
  });
}

function automaticPassword(app, isSet) {
  const password = passwordFields();
  const problem = problemLine();
  const view = sheet({
    title: t('Password for Automatic Backups'),
    content: h('div', { class: 'form' }, ...password.fields, h('p', { class: 'field-hint', text: t('Automatic backups are encrypted with it. Swirl keeps it in the server’s encrypted store.') }), problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      isSet ? button(t('Remove'), { kind: 'destructive', onClick: async () => {
        const result = await app.act('backup.setPassword', {}, { success: t('Removed') });
        if (result.ok) view.close();
      } }) : null,
      button(t('Set Password'), { kind: 'prominent', onClick: async () => {
        const mistake = password.check();
        if (mistake) return say(problem, mistake);
        const result = await app.act('backup.setPassword', { password: password.value() }, { failure: t('Couldn’t Keep the Password') });
        password.clear();
        if (result.ok) view.close();
      } }),
    ],
  });
}

function restoreFromFile(app) {
  const settings = app.store.value('settings') ?? {};
  const path = h('input', { type: 'text', value: settings.downloadFolderPath ? `${settings.downloadFolderPath.replace(/\/+$/, '')}/` : '', spellcheck: false, autocomplete: 'off', placeholder: '/srv/Swirl Backup.swirlbackup' });
  const problem = problemLine();
  const view = sheet({
    title: t('Restore from Backup'),
    content: h('div', { class: 'form' }, field(t('File on the server'), path), problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Open'), { kind: 'prominent', onClick: () => {
        const target = path.value.trim();
        if (!isServerPath(target)) return say(problem, t('A folder on the server starts with “/”.'));
        view.close();
        restore(app, { path: target });
      } }),
    ],
  });
}

/** Folders of a backup or another app with the server's folder for each, as fields. */
function folderFields(folders, suggestions) {
  const suggested = new Map((suggestions ?? []).map((pair) => [pair.from, pair.to]));
  const pairs = (folders ?? []).slice(0, 50).map((from) => {
    const input = h('input', { type: 'text', value: suggested.get(from) ?? '', spellcheck: false, autocomplete: 'off', placeholder: t('Optional') });
    return { from, input };
  });
  return {
    element: pairs.length ? h('fieldset', { class: 'kinds' }, h('legend', { text: t('Folders') }), ...pairs.map((pair) => field(pair.from, pair.input))) : null,
    values: () => mappings(pairs.map((pair) => ({ from: pair.from, to: pair.input.value }))),
    check: () => pairs.find((pair) => pair.input.value.trim() && !isServerPath(pair.input.value.trim()))?.from ?? null,
  };
}

/** Opens a backup (a file on the server, or an automatic copy by its name), asks for its password when it has one, and shows it. */
async function restore(app, source, password) {
  let preview;
  try {
    preview = await app.ask('backup.open', password ? { ...source, password } : source);
  } catch (error) {
    if (error?.code === 'needsPassword' || error?.code === 'wrongPassword') return askPassword(app, source, error.code === 'wrongPassword');
    app.toast(`${t('Couldn’t Open the Backup')} ${app.errorText(error)}`, { kind: 'error' });
    return;
  }
  if (!preview?.token) return;
  showPreview(app, preview);
}

function askPassword(app, source, wasWrong) {
  const input = h('input', { type: 'password', autocomplete: 'current-password', maxLength: 1024 });
  const problem = problemLine();
  say(problem, wasWrong ? t('The password isn’t right. Try again.') : '');
  const view = sheet({
    title: t('Password'),
    content: h('form', { class: 'form', on: { submit: (event) => { event.preventDefault(); go(); } } }, field(t('Password'), input, t('This backup is encrypted.')), problem, h('button', { type: 'submit', hidden: true })),
    actions: [button(t('Cancel'), { onClick: () => view.close() }), button(t('Open'), { kind: 'prominent', onClick: () => go() })],
  });
  function go() {
    const typed = input.value;
    input.value = '';
    if (!typed) return say(problem, t('This can’t be empty.'));
    view.close();
    restore(app, source, typed);
  }
}

function showPreview(app, preview) {
  let restored = false;
  const about = preview.about ?? {};
  const has = {
    transfers: (preview.transfers ?? []).length > 0,
    settings: Boolean(preview.hasSettings),
    feeds: (preview.feedCount ?? 0) + (preview.ruleCount ?? 0) > 0,
    connections: (preview.connections ?? []).length > 0,
  };
  const chosen = Object.fromEntries(PARTS.map((part) => [part, has[part]]));
  const words = { transfers: t('Transfers'), settings: t('Settings'), feeds: t('Feeds'), connections: t('Cloud Connections') };
  const parts = PARTS.filter((part) => has[part]).map((part) => toggle(words[part], chosen[part], (on) => { chosen[part] = on; }));
  const folders = folderFields(preview.folders, preview.suggestions);
  const fallback = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: t('Optional') });
  let replaces = false, check = 'quick';
  const result = h('div', { class: 'form', attrs: { 'aria-live': 'polite' } });
  const problem = problemLine();
  const go = button(t('Restore'), { kind: 'prominent', onClick: async () => {
    const wrong = folders.check();
    if (wrong) return say(problem, t('Missing or wrong value: %@', wrong));
    const rest = fallback.value.trim();
    if (rest && !isServerPath(rest)) return say(problem, t('A folder on the server starts with “/”.'));
    if (!PARTS.some((part) => chosen[part])) return say(problem, t('Choose What to Restore'));
    say(problem, '');
    const args = { token: preview.token, ...chosen, folders: folders.values(), replacesExisting: replaces, check };
    // Leaving it out is none; an empty path would be no path at all.
    if (rest) args.fallbackFolder = rest;
    go.disabled = true;
    const answer = await app.act('backup.restore', args, { failure: t('Couldn’t Restore') });
    go.disabled = false;
    if (!answer.ok) return;
    restored = true;
    const value = answer.value ?? {};
    const lines = [...reportLines(value.transfers), value.connections ? t('Cloud connections: %lld', value.connections) : null, restartWords(value)].filter(Boolean);
    const heading = h('h3', { text: t('Restored'), tabIndex: -1 });
    result.replaceChildren(heading, ...lines.map((line) => h('p', { class: 'line-sub', text: line })));
    view.fill(result, [button(t('Done'), { kind: 'prominent', onClick: () => view.close() })]);
    heading.focus();
  } });
  const view = sheet({
    title: t('Restore'),
    wide: true,
    content: h('div', { class: 'form' },
      group(t('What’s in It'),
        row(t('Made'), about.created ? date(about.created) : ''),
        about.system ? row(t('App'), [about.system, about.appVersion].filter(Boolean).join(' ')) : null,
        row(t('Encrypted'), about.isEncrypted ? t('Yes') : t('No')),
        row(t('Transfers'), String((preview.transfers ?? []).length)),
        row(t('Categories'), String(preview.categoryCount ?? 0)),
        row(t('Feeds'), String(preview.feedCount ?? 0))),
      ...parts,
      folders.element,
      folders.element ? h('p', { class: 'field-hint', text: t('Where the folders of the device that made the backup are on the server. Files that are found there keep their progress; the others start again once you resume them.') }) : null,
      field(t('For the rest'), fallback, t('A folder on the server for what has no place. Without one, it’s the usual download folder.')),
      toggle(t('Replace transfers that are here already'), false, (on) => { replaces = on; }),
      field(t('Check their files'), segmented(t('Check their files'), [{ value: 'quick', label: t('Quickly') }, { value: 'full', label: t('Every Piece') }], check, (value) => { check = value; })),
      notHere(t('Settings and feeds go in place when the server’s engine starts again, which it does by itself unless that would cut off other work.')),
      problem),
    actions: [button(t('Cancel'), { onClick: () => view.close() }), go],
    onClose: () => {
      // What wasn't restored is forgotten on the server too.
      if (!restored && app.can('backup.close')) app.act('backup.close', { token: preview.token });
    },
  });
}

function repair(app) {
  const folders = h('textarea', { rows: 3, spellcheck: false, placeholder: '/srv/torrents' });
  const problem = problemLine();
  const view = sheet({
    title: t('Repair the Library?'),
    content: h('div', { class: 'form' },
      h('p', { class: 'sheet-message', text: t('Only when transfers are missing or the library is damaged. Swirl keeps what can still be read, puts a damaged library aside, and brings back the rest from the automatic backups and from torrent files you choose.') }),
      field(t('Folders with torrent files'), folders, t('One folder on the server on each line. Their downloads are looked for in the downloads folder.')),
      problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Repair'), { kind: 'destructive', onClick: async () => {
        const list = folders.value.split('\n').map((line) => line.trim()).filter(Boolean).slice(0, 20);
        if (list.some((path) => !isServerPath(path))) return say(problem, t('A folder on the server starts with “/”.'));
        const result = await app.act('backup.repair', { torrentFolders: list, dataFolders: [] }, { failure: t('Couldn’t Repair the Library') });
        if (!result.ok) return;
        view.close();
        app.toast(t('Library Repaired'), { kind: 'success' });
      } }),
    ],
  });
}

/** Moving in from another app's list on the server: find it, read it, choose where its folders are, look first, and move in. */
function moveIn(app) {
  const folder = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: '/var/lib/qbittorrent/BT_backup' });
  let client = '';
  const clientChoice = choices(CLIENTS.map((item) => ({ value: item.value, label: t(item.label) })), client, (value) => { client = value; }, { label: t('App') });
  const problem = problemLine();
  let scan = null;
  const read = button(t('Open'), { kind: 'prominent', onClick: async () => {
    const path = folder.value.trim();
    if (!isServerPath(path)) return say(problem, t('A folder on the server starts with “/”.'));
    say(problem, '');
    read.disabled = true;
    try {
      let found = client;
      if (!found) found = (await app.ask('import.detect', { folder: path }))?.client ?? '';
      if (!found) {
        say(problem, t('Swirl doesn’t find another app’s transfers there. Choose the app.'));
        return;
      }
      scan = await app.ask('import.scan', { client: found, folder: path });
    } catch (error) {
      say(problem, app.errorText(error));
      return;
    } finally {
      read.disabled = false;
    }
    if (scan?.token) choose();
  } });
  const view = sheet({
    title: t('Move In from Another App'),
    wide: true,
    content: h('div', { class: 'form' },
      h('p', { class: 'sheet-message', text: t('Folders, labels, categories, ratios, the files you chose and the progress come along, after a preview. Swirl only reads the other app’s files. Quit it first, so that the two never write the same files.') }),
      field(t('Its folder'), folder, t('The folder on the server with the other app’s list, such as qBittorrent’s BT_backup.')),
      field(t('App'), clientChoice),
      problem),
    actions: [button(t('Cancel'), { onClick: () => view.close() }), read],
    onClose: () => {
      if (scan?.token && app.can('import.close')) app.act('import.close', { token: scan.token });
    },
  });

  function choose() {
    const folders = folderFields(scan.folders, scan.suggestions);
    const fallback = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: t('Optional') });
    let keepsStates = false, makesCategories = false, check = 'quick';
    const list = h('div', { attrs: { 'aria-live': 'polite' } });
    const options = async ({ movingIn }) => {
      const wrong = folders.check();
      if (wrong) throw new Error(t('Missing or wrong value: %@', wrong));
      const rest = fallback.value.trim();
      if (rest && !isServerPath(rest)) throw new Error(t('A folder on the server starts with “/”.'));
      const categories = (scan.categories ?? []).map((item) => item.name);
      return moveInArguments(app, { token: scan.token, folders: folders.values(), fallback: rest, keepsStates, check, makesCategories, categories }, { movingIn });
    };
    const look = button(t('Preview'), { onClick: async () => {
      try {
        const items = (await app.ask('import.preview', await options({ movingIn: false })))?.items ?? [];
        list.replaceChildren(group(t('Preview'), ...items.slice(0, 200).map((item) => h('div', { class: 'line' }, h('div', { class: 'line-main' },
          h('p', { class: 'line-title', text: item.name ?? '' }),
          h('p', { class: 'line-sub', text: [item.folder, item.isAlreadyHere ? t('In Swirl already') : null, item.filesFound ? t('Files found') : t('Files not found'), item.size ? bytes(item.size) : null].filter(Boolean).join(' · ') }))))));
      } catch (error) {
        say(problem, error instanceof Error && !error.code ? error.message : app.errorText(error));
      }
    } });
    const run = button(t('Move In'), { kind: 'prominent', onClick: async () => {
      let args;
      try {
        args = await options({ movingIn: true });
      } catch (error) {
        return say(problem, error instanceof Error && !error.code ? error.message : app.errorText(error));
      }
      run.disabled = true;
      const result = await app.act('import.run', args, { failure: t('Couldn’t Move In') });
      run.disabled = false;
      if (!result.ok) return;
      const token = scan.token;
      scan = null;
      if (app.can('import.close')) app.act('import.close', { token });
      const heading = h('h3', { text: t('Moved In'), tabIndex: -1 });
      list.replaceChildren(heading, ...[...reportLines(result.value), restartWords(result.value)].filter(Boolean).map((line) => h('p', { class: 'line-sub', text: line })));
      view.fill(list, [button(t('Done'), { kind: 'prominent', onClick: () => view.close() })]);
      heading.focus();
    } });
    view.fill(h('div', { class: 'form' },
      group(t('Its list of transfers'),
        row(t('Transfers'), String((scan.transfers ?? []).length)),
        scan.categories?.length ? row(t('Categories'), scan.categories.map((item) => item.name).join(', ')) : null,
        ...(scan.problems ?? []).slice(0, 20).map((text) => h('p', { class: 'line field-problem', text }))),
      folders.element,
      field(t('For the rest'), fallback, t('A folder on the server for what has no place. Without one, it’s the usual download folder.')),
      toggle(t('Keep them running as they were'), false, (on) => { keepsStates = on; }, { hint: t('Otherwise they come paused, so that two apps never write the same files.') }),
      scan.categories?.length && app.can('import.makeCategories') ? toggle(t('Make Swirl categories of theirs'), false, (on) => { makesCategories = on; }, { hint: t('Otherwise their categories become labels.') }) : null,
      field(t('Check their files'), segmented(t('Check their files'), [{ value: 'quick', label: t('Quickly') }, { value: 'full', label: t('Every Piece') }], check, (value) => { check = value; })),
      problem,
      list), [button(t('Cancel'), { onClick: () => view.close() }), look, run]);
    // The button that was pressed is gone with the first step, so the focus goes to the first field of this one.
    view.body.querySelector('input, select, textarea, button')?.focus();
  }
}

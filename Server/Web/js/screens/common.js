// What the transfer list and a transfer's details share: what a transfer is doing in words, and the actions on transfers,
// each shown at once and taken back if the server refuses.

import { h, setText } from '../dom.js';
import { t, N, percent, bytes, speed, duration, number } from '../i18n.js';
import { changeItems, withoutItems } from '../store.js';
import { ask, confirm, sheet, button, field, segmented, toggle, toast, announce } from '../ui.js';

export const PRIORITIES = [
  { value: 1, label: N('Low') },
  { value: 2, label: N('Normal') },
  { value: 4, label: N('High') },
  { value: 8, label: N('Highest') },
];

export const FILE_PRIORITIES = [
  { value: 0, label: N('Skip') },
  { value: 1, label: N('Low') },
  { value: 4, label: N('Normal') },
  { value: 6, label: N('High') },
  { value: 7, label: N('Highest') },
];

const RESTING = new Set(['paused', 'stopped', 'error']);

export function isResting(torrent) {
  return RESTING.has(torrent.activity);
}

/** The colour of a transfer's bar, as in the apps. */
export function progressKind(torrent) {
  switch (torrent.activity) {
    case 'checking':
      return 'checking';
    case 'seeding':
      return 'upload';
    case 'error':
      return 'error';
    case 'queuedForDownload':
    case 'queuedForSeeding':
      return 'warning';
    case 'paused':
    case 'stopped':
      return torrent.isComplete ? 'upload' : 'resting';
    default:
      return torrent.waitReason ? 'warning' : 'download';
  }
}

export function shownProgress(torrent) {
  return torrent.activity === 'checking' ? torrent.check?.progress ?? torrent.checkProgress ?? 0 : torrent.progress ?? 0;
}

/** What a transfer is doing, in a few words, and whether that's worth a warning. */
export function statusOf(torrent) {
  const parts = [];
  let kind = 'normal';
  switch (torrent.activity) {
    case 'checking':
      parts.push(t('Checking'), percent(shownProgress(torrent)));
      if (torrent.check?.remaining) parts.push(t('%@ remaining', duration(torrent.check.remaining)));
      if (torrent.check?.isPaused) parts.push(t('Paused'));
      break;
    case 'fetchingMetadata':
      parts.push(t('Fetching Metadata'));
      break;
    case 'downloading':
      parts.push(torrent.isStalled ? t('Stalled') : t('Downloading'));
      if (torrent.isSequential) parts.push(t('Download Sequentially'));
      break;
    case 'seeding':
      parts.push(torrent.isSuperSeeding ? t('Super seeding now') : t('Seeding'));
      break;
    case 'paused':
      parts.push(t('Paused'));
      break;
    case 'stopped':
      parts.push(t('Stopped'));
      break;
    case 'queuedForDownload':
      parts.push(t('Queued'));
      break;
    case 'queuedForSeeding':
      parts.push(t('Queued to Seed'));
      break;
    case 'error':
      parts.push(t('Error'));
      kind = 'error';
      break;
    default:
  }
  if (torrent.errorMessage) {
    parts.push(torrent.errorMessage);
    kind = 'error';
  }
  if (torrent.waitReason?.message) {
    parts.push(torrent.waitReason.message);
    if (kind === 'normal') kind = 'warning';
  }
  if (torrent.notice) {
    parts.push(torrent.notice);
    if (kind === 'normal') kind = 'warning';
  }
  if (torrent.sending?.problem) {
    parts.push(t('Uploading'), sendingProblem(torrent.sending.problem));
    if (kind === 'normal') kind = 'warning';
  }
  if (torrent.afterwards?.problems?.length) {
    parts.push(torrent.afterwards.problems[0]);
    if (kind === 'normal') kind = 'warning';
  }
  return { text: parts.filter(Boolean).join(' · '), kind };
}

function sendingProblem(problem) {
  switch (problem) {
    case 'signIn':
      return t('Sign in to the cloud connection again.');
    case 'full':
      return t('The cloud storage is full.');
    case 'rights':
      return t('The cloud connection may not write there.');
    case 'lost':
      return t('The files in the cloud are gone.');
    case 'permanent':
      return t('The upload can’t go on.');
    default:
      return t('Tried again later');
  }
}

/** The numbers of a card: how much is there, the speeds, the time left and the peers. */
export function numbersOf(torrent) {
  const done = torrent.isComplete ? bytes(torrent.wantedSize || torrent.totalSize) : t('%@ of %@', bytes(torrent.completedSize), bytes(torrent.wantedSize || torrent.totalSize));
  return {
    size: done,
    down: torrent.downloadRate > 0 ? `↓ ${speed(torrent.downloadRate)}` : '',
    up: torrent.uploadRate > 0 ? `↑ ${speed(torrent.uploadRate)}` : '',
    eta: torrent.eta && torrent.activity === 'downloading' ? t('%@ remaining', duration(torrent.eta)) : '',
    peers: torrent.connectedPeers || torrent.connectedSeeds ? t('%lld connected · %lld seeds', (torrent.connectedPeers ?? 0) + (torrent.connectedSeeds ?? 0), torrent.connectedSeeds ?? 0) : '',
    ratio: torrent.isComplete ? `${t('Ratio')} ${number(torrent.ratio ?? 0, 2)}` : '',
  };
}

function guessResumed(torrent) {
  if (!torrent.hasMetadata) return 'fetchingMetadata';
  return torrent.isComplete ? 'seeding' : 'downloading';
}

/** Whether each number typed in a sheet is empty or from 0 to its most: [input, label, most]. Otherwise says which isn't, and goes there. */
function checked(problem, fields) {
  for (const [input] of fields) input.removeAttribute('aria-invalid');
  const wrong = fields.find(([input, , most]) => {
    const text = input.value.trim();
    // A browser leaves the value empty for what it can't read as a number, and says so in badInput.
    return input.validity.badInput || (text !== '' && !(Number(text) >= 0 && Number(text) <= most));
  });
  setText(problem, wrong ? t('Missing or wrong value: %@', wrong[1]) : '');
  if (!wrong) return true;
  wrong[0].setAttribute('aria-invalid', 'true');
  wrong[0].focus();
  return false;
}

/**
 * What a move of files says while its batch goes on the server (`torrent.move` answers with the batch's id, and the `categories`
 * state has its progress and how it ended, Docs/MOBILE.md): that they're moving, then that they moved, or why not.
 */
export function moveWords(batch, folder) {
  const total = Number.isInteger(batch?.total) && batch.total > 0 ? batch.total : 1;
  const done = Number.isInteger(batch?.done) ? Math.min(Math.max(batch.done, 0), total) : 0;
  if (batch?.isFinished !== true) {
    return { isDone: false, kind: 'info', text: total > 1 ? t('Moving to “%@”: %lld of %lld', folder, done, total) : t('Moving to “%@”', folder) };
  }
  const failures = batch.failures && typeof batch.failures === 'object' ? Object.values(batch.failures).filter((text) => typeof text === 'string') : [];
  if (failures.length) return { isDone: true, kind: 'error', text: `${t('Couldn’t Move the Files')} ${failures[0]}` };
  if (batch.wasCancelled === true) return { isDone: true, kind: 'info', text: t('Stopped after %lld of %lld', done, total) };
  return { isDone: true, kind: 'success', text: t('Moved to “%@”', folder) };
}

// A batch that the server never names isn't waited for longer.
const UNSEEN_MOVE = 30_000;

/**
 * Says that the files move until the server says the move is done, in a message that stays and shows how far a batch of several
 * got, and then that they moved or why not, as the apps do. A server without batches only says that the move began.
 */
function followMove(app, id, folder) {
  const moving = moveWords(null, folder).text;
  if (typeof id !== 'string' || !id || !app.hasTopic('categories')) {
    toast(moving);
    announce(moving);
    return;
  }
  const wasKnown = app.store.has('categories');
  let shown = null, isSeen = false, isEnded = false, stop = null, unseen = null;
  const say = (text) => {
    if (shown) return shown.update(text);
    shown = toast(text, { lasts: true });
    announce(text);
  };
  const end = (words) => {
    if (isEnded) return;
    isEnded = true;
    clearTimeout(unseen);
    stop?.();
    shown?.close();
    if (!words) return;
    toast(words.text, { kind: words.kind });
    announce(words.text, { urgent: words.kind === 'error' });
  };
  const check = (state) => {
    if (isEnded) return;
    const batch = Array.isArray(state?.batches) ? state.batches.find((item) => item?.id === id) : undefined;
    if (!batch) {
      // Signed out, or gone from the server's last few batches before it was seen to end: nothing more can be known.
      if (isSeen || (state === undefined && wasKnown)) end(null);
      return;
    }
    isSeen = true;
    const words = moveWords(batch, folder);
    if (words.isDone) end(words);
    else say(words.text);
  };
  unseen = setTimeout(() => {
    if (!isSeen) end(null);
  }, UNSEEN_MOVE);
  stop = app.store.subscribe('categories', check);
  check(app.store.value('categories'));
  if (!isEnded && !shown) say(moving);
}

/** The actions on transfers, by the methods the server allows this browser. */
export function transferActions(app) {
  const torrentsOf = (ids) => {
    const all = app.store.value('update')?.torrents ?? [];
    const wanted = new Set(ids);
    return all.filter((torrent) => wanted.has(torrent.id));
  };
  const change = (method, ids, apply, extra = {}) =>
    app.act(method, { ids, ...extra }, { topic: 'update', apply: apply ? (state) => changeItems(state, 'torrents', ids, apply) : undefined });

  return {
    can: (method) => app.can(method),
    resume: (ids) => change('torrent.resume', ids, (torrent) => ({ activity: guessResumed(torrent) })),
    pause: (ids) => change('torrent.pause', ids, () => ({ activity: 'paused', downloadRate: 0, uploadRate: 0 })),
    stop: (ids) => change('torrent.stop', ids, () => ({ activity: 'stopped', downloadRate: 0, uploadRate: 0 })),
    forceStart: (ids) => change('torrent.forceStart', ids, (torrent) => ({ isForceStarted: true, activity: guessResumed(torrent) })),
    recheck: (ids) => change('torrent.recheck', ids, () => ({ activity: 'checking' })),
    reannounce: (ids) => change('torrent.reannounce', ids),
    sequential: (ids, on) => change('torrent.setSequential', ids, () => ({ isSequential: on }), { on }),
    // The switch: a transfer super seeds while it's the only seed, which `isSuperSeeding` says.
    superSeeding: (ids, on) => change('torrent.setSuperSeeding', ids, () => ({ superSeeds: on }), { on }),
    priority: (ids, priority) => change('torrent.setPriority', ids, () => ({ priority }), { priority }),
    toTop: (ids) => app.act('torrent.moveInQueue', { ids, to: 0 }),
    toBottom: (ids) => app.act('torrent.moveInQueue', { ids, to: (app.store.value('update')?.torrents?.length ?? 1) - 1 }),

    async labels(ids) {
      const known = new Set(torrentsOf(ids).flatMap((torrent) => torrent.labels ?? []));
      const text = await ask({ title: t('Labels'), label: t('Labels, separated by commas'), value: [...known].join(', '), allowEmpty: true });
      if (text === null) return;
      const labels = [...new Set(text.split(',').map((label) => label.trim()).filter(Boolean))].slice(0, 32);
      await change('torrent.setLabels', ids, () => ({ labels }), { labels });
    },

    async rename(torrent) {
      const name = await ask({ title: t('Rename'), label: t('Name'), value: torrent.name, yes: t('Rename') });
      if (name === null || name === torrent.name) return;
      await app.act('torrent.rename', { id: torrent.id, name }, { topic: 'update', apply: (state) => changeItems(state, 'torrents', [torrent.id], () => ({ name })) });
    },

    async move(torrent) {
      const folder = await ask({
        title: t('Move To…'),
        label: t('Folder on the server'),
        value: torrent.savePath ?? '',
        yes: t('Move'),
        check: (text) => (text.startsWith('/') ? null : t('A folder on the server starts with “/”.')),
      });
      if (folder === null) return;
      const result = await app.act('torrent.move', { id: torrent.id, folder });
      if (result.ok) followMove(app, result.value?.batch, folder);
    },

    async limits(torrent) {
      const toKB = (value) => (value ? String(Math.round(value / 1024)) : '');
      // About 10 GB/s, more than any line, and still a whole number of bytes everywhere.
      const most = 10_000_000;
      const download = h('input', { type: 'number', min: 0, max: most, step: 1, value: toKB(torrent.downloadLimit), inputMode: 'numeric', placeholder: t('No limit') });
      const upload = h('input', { type: 'number', min: 0, max: most, step: 1, value: toKB(torrent.uploadLimit), inputMode: 'numeric', placeholder: t('No limit') });
      const downloadLabel = `${t('Download Limit')} (${t('KB/s')})`;
      const uploadLabel = `${t('Upload Limit')} (${t('KB/s')})`;
      const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
      const view = sheet({
        title: t('Change speed limits'),
        content: h('div', { class: 'form' }, field(downloadLabel, download), field(uploadLabel, upload), problem),
        actions: [
          button(t('Cancel'), { onClick: () => view.close() }),
          button(t('Done'), {
            kind: 'prominent',
            onClick: () => {
              // Empty or 0 is no limit; what isn't a number from 0 to the most is a mistake to fix, not a limit taken away.
              if (!checked(problem, [[download, downloadLabel, most], [upload, uploadLabel, most]])) return;
              const value = (input) => (input.value.trim() === '' || Number(input.value) === 0 ? null : Math.round(Number(input.value) * 1024));
              const limits = { download: value(download), upload: value(upload) };
              view.close();
              app.act('torrent.setLimits', { id: torrent.id, ...limits }, { topic: 'update', apply: (state) => changeItems(state, 'torrents', [torrent.id], () => ({ downloadLimit: limits.download ?? undefined, uploadLimit: limits.upload ?? undefined })) });
            },
          }),
        ],
      });
    },

    async goals(torrent) {
      const ratio = h('input', { type: 'number', min: 0, max: 10_000, step: 0.1, value: torrent.ratioLimit ?? '', inputMode: 'decimal', placeholder: t('Like All Transfers') });
      const minutes = h('input', { type: 'number', min: 0, max: 5_256_000, step: 1, value: torrent.seedTimeLimitMinutes ?? '', inputMode: 'numeric', placeholder: t('Like All Transfers') });
      const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
      const view = sheet({
        title: t('Seeding Goals'),
        content: h('div', { class: 'form' }, field(t('Stop at a ratio'), ratio), field(t('Stop after a time'), minutes, t('Minutes')), problem),
        actions: [
          button(t('Cancel'), { onClick: () => view.close() }),
          button(t('Done'), {
            kind: 'prominent',
            onClick: () => {
              // The engine keeps what it's given, so a negative goal never reaches it.
              if (!checked(problem, [[ratio, t('Stop at a ratio'), 10_000], [minutes, t('Stop after a time'), 5_256_000]])) return;
              const goal = { ratio: ratio.value.trim() === '' ? null : Number(ratio.value), minutes: minutes.value.trim() === '' ? null : Math.round(Number(minutes.value)) };
              view.close();
              app.act('torrent.setSeedingGoals', { id: torrent.id, ...goal }, { topic: 'update', apply: (state) => changeItems(state, 'torrents', [torrent.id], () => ({ ratioLimit: goal.ratio ?? undefined, seedTimeLimitMinutes: goal.minutes ?? undefined })) });
            },
          }),
        ],
      });
    },

    choosePriority(ids, current = 2) {
      let chosen = current;
      const view = sheet({
        title: t('Priority'),
        content: segmented(t('Priority'), PRIORITIES.map((item) => ({ value: String(item.value), label: t(item.label) })), String(current), (value) => {
          chosen = Number(value);
        }),
        actions: [
          button(t('Cancel'), { onClick: () => view.close() }),
          button(t('Done'), { kind: 'prominent', onClick: () => { view.close(); change('torrent.setPriority', ids, () => ({ priority: chosen }), { priority: chosen }); } }),
        ],
      });
      // The arrows move from the priority there is; Space on another one would choose it by mistake.
      view.body.querySelector('input:checked')?.focus();
    },

    /** Removing asks first, and offers deleting the files only to devices that manage. */
    async remove(ids) {
      const list = torrentsOf(ids);
      if (!list.length) return false;
      const inCloud = list.some((torrent) => torrent.destination);
      const mayDelete = app.atLeast('manage');
      let deleteData = false;
      const title = list.length === 1 ? t('Remove “%@”?', list[0].name) : t('Remove These Transfers?');
      const removed = await new Promise((resolve) => {
        let answer = false;
        const box = mayDelete ? toggle(inCloud ? t('Also delete the files in the cloud') : t('Also delete the downloaded files'), false, (on) => { deleteData = on; }) : null;
        const view = sheet({
          title,
          content: [list.length > 1 ? h('p', { class: 'sheet-message', text: t('Transfers: %lld', list.length) }) : null, h('p', { class: 'sheet-message', text: t('The transfers leave the list. Their files stay where they are unless you delete them too.') }), box],
          actions: [
            button(t('Cancel'), { onClick: () => view.close() }),
            button(t('Remove'), { kind: 'destructive', onClick: () => { answer = true; view.close(); } }),
          ],
          onClose: () => resolve(answer),
        });
      });
      if (!removed) return false;
      if (deleteData) {
        const sure = await confirm({ title: t('Delete the Files?'), message: t('This can’t be undone.'), yes: t('Delete'), destructive: true });
        if (!sure) return false;
      }
      const argument = deleteData ? (inCloud ? { deleteFiles: true } : { deleteData: true }) : {};
      const result = await app.act('torrent.remove', { ids, ...argument }, { topic: 'update', apply: (state) => withoutItems(state, 'torrents', ids) });
      return result.ok;
    },

    async copyMagnet(torrent) {
      try {
        await navigator.clipboard.writeText(torrent.magnetURI);
        app.toast(t('Magnet link copied'));
      } catch {
        app.toast(t('Something went wrong'), { kind: 'error' });
      }
    },
  };
}

/** The menu of one transfer, or of several when `ids` has more. */
export function transferMenu(app, actions, torrents, { open } = {}) {
  const ids = torrents.map((torrent) => torrent.id);
  const one = torrents.length === 1 ? torrents[0] : null;
  const allResting = torrents.every(isResting);
  const items = [];
  if (one && open) items.push({ label: t('Show Transfer'), icon: 'info', onSelect: () => open(one) }, null);
  if (allResting) {
    if (actions.can('torrent.resume')) items.push({ label: t('Resume'), icon: 'play', onSelect: () => actions.resume(ids) });
  } else if (actions.can('torrent.pause')) {
    items.push({ label: t('Pause'), icon: 'pause', onSelect: () => actions.pause(ids) });
  }
  if (actions.can('torrent.forceStart')) items.push({ label: t('Force Start'), icon: 'play', onSelect: () => actions.forceStart(ids) });
  if (actions.can('torrent.stop') && !allResting) items.push({ label: t('Stop'), icon: 'stop', onSelect: () => actions.stop(ids) });
  items.push(null);
  if (actions.can('torrent.setPriority')) items.push({ label: t('Priority'), icon: 'star', onSelect: () => actions.choosePriority(ids, one?.priority ?? 2) });
  if (actions.can('torrent.setSequential')) {
    const on = torrents.every((torrent) => torrent.isSequential);
    items.push({ label: t('Download Sequentially'), checked: on, onSelect: () => actions.sequential(ids, !on) });
  }
  if (actions.can('torrent.setSuperSeeding')) {
    const on = torrents.every((torrent) => torrent.superSeeds);
    items.push({ label: t('Super Seeding'), checked: on, onSelect: () => actions.superSeeding(ids, !on) });
  }
  if (actions.can('torrent.setLabels')) items.push({ label: t('Labels'), icon: 'tag', onSelect: () => actions.labels(ids) });
  if (actions.can('torrent.moveInQueue')) {
    items.push({ label: t('Move to Top'), icon: 'arrowUp', onSelect: () => actions.toTop(ids) });
    items.push({ label: t('Move to Bottom'), icon: 'arrowDown', onSelect: () => actions.toBottom(ids) });
  }
  items.push(null);
  if (one && actions.can('torrent.rename')) items.push({ label: t('Rename…'), icon: 'pencil', onSelect: () => actions.rename(one) });
  if (one && actions.can('torrent.move') && !one.destination) items.push({ label: t('Move To…'), icon: 'folder', onSelect: () => actions.move(one) });
  if (one && actions.can('torrent.setLimits')) items.push({ label: t('Change speed limits'), icon: 'sliders', onSelect: () => actions.limits(one) });
  if (one && actions.can('torrent.setSeedingGoals')) items.push({ label: t('Change seeding goals'), icon: 'upload', onSelect: () => actions.goals(one) });
  if (actions.can('torrent.recheck')) items.push({ label: t('Verify Local Data'), icon: 'check', onSelect: () => actions.recheck(ids) });
  if (actions.can('torrent.reannounce')) items.push({ label: t('Reannounce'), icon: 'refresh', onSelect: () => actions.reannounce(ids) });
  if (one?.magnetURI && navigator.clipboard) items.push({ label: t('Copy Magnet Link'), icon: 'magnet', onSelect: () => actions.copyMagnet(one) });
  if (actions.can('torrent.remove')) items.push(null, { label: t('Remove…'), icon: 'trash', destructive: true, onSelect: () => actions.remove(ids) });
  return items;
}

// Video & Audio: what's downloading from websites and what's done, with playing in the browser, and the server's web
// downloads where it shares them. Adding looks the link up on the server first (media.info), then offers kind, format and
// quality, as the apps do.

import { h, icon, setText, uid } from '../dom.js';
import { t, N, bytes, speed, duration, percent } from '../i18n.js';
import { changeItems, withoutItems } from '../store.js';
import { button, menuButton, progress, empty, sheet, field, segmented, choices, confirm, group, notHere, keepFocus } from '../ui.js';
import { play, isOwnPlayAddress } from '../player.js';
import { placeOptions } from './add.js';
import { webDownloadTools } from './web-downloads.js';

const VIDEO_FORMATS = [
  { value: 'mp4', label: 'MP4' },
  { value: 'mkv', label: 'MKV' },
  { value: 'webm', label: 'WebM' },
  { value: 'mov', label: 'MOV' },
  { value: 'original', label: N('Original') },
];
const AUDIO_FORMATS = [
  { value: 'mp3', label: 'MP3', bitrate: true },
  { value: 'm4a', label: 'M4A', bitrate: true },
  { value: 'opus', label: 'Opus', bitrate: true },
  { value: 'flac', label: 'FLAC', bitrate: false },
  { value: 'wav', label: 'WAV', bitrate: false },
  { value: 'original', label: N('Original'), bitrate: false },
];
const BITRATES = [320, 256, 192, 160, 128, 96, 64];

function stateText(item) {
  switch (item.state) {
    case 'waiting':
      // `lookup` names what the service keeps for the download; it isn't words for people.
      return t('Waiting');
    case 'downloading':
      return t('Downloading');
    case 'converting':
      return t('Converting…');
    case 'paused':
      return t('Paused');
    case 'finished':
      return t('Download complete');
    case 'failed':
      return item.errorMessage || t('Something went wrong');
    default:
      return '';
  }
}

function webStateText(download) {
  const words = {
    queued: t('Queued'), connecting: t('Connecting…'), downloading: t('Downloading'), paused: t('Paused'), checking: t('Checking'), done: t('Download complete'), failed: t('Something went wrong'),
  };
  return [words[download.state] ?? '', download.reason ?? download.error ?? ''].filter(Boolean).join(' · ');
}

/**
 * Plays a download in the browser. A finished file comes at the server's own /play/ address too (`forConverting`), as a part
 * that's still downloading or a file in the cloud does, so the server converts what the browser can't play. The server serves
 * it until the player closes, and then lets go of it (cloud.stopPlaying).
 */
function playItem(app, item) {
  play(app, {
    method: 'media.playURL',
    args: { id: item.id, forConverting: true },
    name: item.file?.split('/').pop() || item.title,
    stop: (url) => {
      if (isOwnPlayAddress(url) && app.can('cloud.stopPlaying')) app.connection.call('cloud.stopPlaying', { url }, { changes: true }).catch(() => {});
    },
  });
}

export function mount(app, container) {
  const lookUp = app.can('media.info') && app.can('media.add')
    ? button(t('Download Video or Audio…'), { icon: 'plus', kind: 'prominent', onClick: () => openMediaAdd(app, '') })
    : null;
  const clearFinished = app.can('media.removeFinished') ? button(t('Clear Finished'), { onClick: () => app.act('media.removeFinished', {}, { topic: 'media', apply: (state) => ({ ...state, items: (state.items ?? []).filter((item) => item.state !== 'finished') }) }) }) : null;
  const head = h('div', { class: 'screen-head' }, h('h1', { text: t('Video & Audio') }), clearFinished, lookUp);
  const list = h('ul', { class: 'list', attrs: { 'aria-label': t('Video & Audio') } });
  const webSection = h('section', { attrs: { 'aria-label': t('Web downloads') } });
  container.replaceChildren(head, list, webSection);
  const rows = new Map();

  function makeRow(item) {
    const title = h('p', { class: 'card-title', id: uid('media') });
    const status = h('p', { class: 'card-status' });
    const bar = progress(t('Progress'));
    const numbers = h('p', { class: 'card-numbers' });
    const actions = h('div', { class: 'card-actions' });
    const element = h('li', { class: 'card' }, h('div', { class: 'card-pick' }), title, status, actions, bar, numbers);
    let shown = null;
    return {
      element,
      update(next) {
        if (next === shown) return;
        shown = next;
        setText(title, next.title || next.url);
        setText(status, [stateText(next), next.author].filter(Boolean).join(' · '));
        status.dataset.kind = next.state === 'failed' ? 'error' : 'normal';
        bar.update(next.fraction ?? (next.state === 'finished' ? 1 : 0), next.state === 'failed' ? 'error' : next.state === 'finished' ? 'upload' : next.state === 'paused' ? 'resting' : next.state === 'converting' ? 'checking' : 'download', { indeterminate: next.state === 'waiting' || (next.state === 'downloading' && next.fraction === undefined) });
        setText(numbers, [
          next.totalBytes ? t('%@ of %@', bytes(next.receivedBytes ?? 0), bytes(next.totalBytes)) : next.receivedBytes ? bytes(next.receivedBytes) : '',
          next.bytesPerSecond ? `↓ ${speed(next.bytesPerSecond)}` : '',
          next.eta ? t('%@ remaining', duration(next.eta)) : '',
          next.duration ? duration(next.duration) : '',
          next.cloud ? t('In the cloud') : '',
        ].filter(Boolean).join(' · '));
        const active = ['waiting', 'downloading', 'converting'].includes(next.state);
        // The buttons are only made again when other ones are offered, so the focus stays while the progress moves.
        const offered = `${next.state}|${next.canPlay}|${Boolean(next.file)}`;
        if (offered === actions.dataset.offered) return;
        actions.dataset.offered = offered;
        const buttons = [];
        if (active && app.can('media.pause')) buttons.push(button(t('Pause'), { icon: 'pause', quiet: true, onClick: () => app.act('media.pause', { id: next.id }, { topic: 'media', apply: (state) => changeItems(state, 'items', [next.id], () => ({ state: 'paused', bytesPerSecond: 0 })) }) }));
        if (next.state === 'paused' && app.can('media.resume')) buttons.push(button(t('Resume'), { icon: 'play', quiet: true, onClick: () => app.act('media.resume', { id: next.id }, { topic: 'media', apply: (state) => changeItems(state, 'items', [next.id], () => ({ state: 'waiting' })) }) }));
        if (next.state === 'failed' && app.can('media.retry')) buttons.push(button(t('Try Again'), { icon: 'refresh', quiet: true, onClick: () => app.act('media.retry', { id: next.id }, { topic: 'media', apply: (state) => changeItems(state, 'items', [next.id], () => ({ state: 'waiting', errorMessage: undefined })) }) }));
        if ((next.canPlay || next.state === 'finished') && app.can('media.playURL')) buttons.push(button(t('Play'), { icon: 'play', quiet: true, onClick: () => playItem(app, next) }));
        if (app.can('media.remove')) {
          buttons.push(menuButton(t('More'), () => [
            { label: t('Remove from the List'), icon: 'close', onSelect: () => app.act('media.remove', { id: next.id }, { topic: 'media', apply: (state) => withoutItems(state, 'items', [next.id]) }) },
            app.atLeast('manage') && next.file ? { label: t('Remove and Delete File…'), icon: 'trash', destructive: true, onSelect: async () => {
              if (await confirm({ title: t('Delete “%@”?', next.title || next.url), message: t('This can’t be undone.'), yes: t('Delete'), destructive: true })) {
                app.act('media.remove', { id: next.id, deleteFile: true }, { topic: 'media', apply: (state) => withoutItems(state, 'items', [next.id]) });
              }
            } } : null,
          ].filter(Boolean)));
        }
        // Every row's buttons have the same words, so each says which download it's for; a button that gave way to another,
        // such as Pause to Resume, leaves the focus on the row's first button.
        for (const each of buttons) each.setAttribute('aria-describedby', title.id);
        const hadFocus = actions.contains(document.activeElement);
        actions.replaceChildren(...buttons);
        if (hadFocus) buttons[0]?.focus({ preventScroll: true });
      },
    };
  }

  function refresh() {
    const items = app.store.value('media')?.items ?? [];
    const seen = new Set();
    let previous = null;
    for (const item of items) {
      seen.add(item.id);
      let entry = rows.get(item.id);
      if (!entry) {
        entry = makeRow(item);
        rows.set(item.id, entry);
      }
      entry.update(item);
      const expected = previous ? previous.nextSibling : list.firstChild;
      if (entry.element !== expected) list.insertBefore(entry.element, expected);
      previous = entry.element;
    }
    for (const [id, entry] of rows) {
      if (!seen.has(id)) {
        entry.element.remove();
        rows.delete(id);
      }
    }
    if (!items.length && !list.nextElementSibling?.classList.contains('empty')) {
      list.after(empty('film', t('No Downloads'), lookUp ? t('Paste a link to a video or a song to download it on the server.') : t('Video and audio that are added on the server appear here.')));
    } else if (items.length && list.nextElementSibling?.classList.contains('empty')) {
      list.nextElementSibling.remove();
    }
  }

  function refreshWeb() {
    keepFocus(webSection, drawWeb);
  }

  function drawWeb() {
    const state = app.store.value('web');
    if (!app.hasTopic('web')) {
      webSection.replaceChildren(notHere(t('Ordinary web downloads are shown on the server’s own screens; this server doesn’t share them with the web page.')));
      return;
    }
    const downloads = state?.downloads ?? [];
    webSection.replaceChildren(
      h('h2', { text: t('Web downloads') }),
      state?.waiting?.message ? h('p', { class: 'banner', dataset: { kind: 'warning' }, text: state.waiting.message }) : null,
      downloads.length
        ? group(null, ...downloads.map((download, index) => {
            const bar = progress(t('Progress'));
            bar.update(download.progress ?? (download.state === 'done' ? 1 : 0), download.state === 'failed' ? 'error' : download.state === 'done' ? 'upload' : download.state === 'paused' ? 'resting' : 'download', { indeterminate: download.progress === undefined && download.state === 'downloading' });
            const tools = [];
            // Every download's buttons have the same words, so each says which download it's for.
            const nameId = uid('web');
            const about = { 'aria-describedby': nameId };
            if (['queued', 'connecting', 'downloading'].includes(download.state) && app.can('web.pause')) tools.push(button(t('Pause'), { icon: 'pause', quiet: true, attrs: about, onClick: () => app.act('web.pause', { id: download.id }) }));
            if (download.state === 'paused' && app.can('web.resume')) tools.push(button(t('Resume'), { icon: 'play', quiet: true, attrs: about, onClick: () => app.act('web.resume', { id: download.id }) }));
            if (download.state === 'failed' && app.can('web.retry')) tools.push(button(t('Try Again'), { icon: 'refresh', quiet: true, attrs: about, onClick: () => app.act('web.retry', { id: download.id }) }));
            // Its place in the queue, a limit of its own, mirrors and Replace Link.
            tools.push(...webDownloadTools(app, download, index, downloads.length, about));
            if (app.can('web.remove')) tools.push(button(t('Remove from the List'), { icon: 'close', quiet: true, attrs: about, onClick: () => app.act('web.remove', { id: download.id }) }));
            return h('div', { class: 'line' }, icon('download'), h('div', { class: 'line-main' },
              h('p', { class: 'line-title', id: nameId, text: download.name || download.url }),
              h('p', { class: 'line-sub', text: [webStateText(download), download.size ? t('%@ of %@', bytes(download.received ?? 0), bytes(download.size)) : bytes(download.received ?? 0), download.speed ? `↓ ${speed(download.speed)}` : ''].filter(Boolean).join(' · ') }),
              bar), h('div', { class: 'line-actions' }, ...tools));
          }))
        : h('p', { class: 'quiet', text: t('No Downloads') }),
    );
  }

  const stop = [app.store.subscribe('media', refresh), app.store.subscribe('web', refreshWeb)];
  refresh();
  refreshWeb();
  return { unmount: () => stop.forEach((unsubscribe) => unsubscribe()) };
}

/** Looks a link up on the server and offers what to download from it. */
export function openMediaAdd(app, url) {
  if (!app.can('media.info') || !app.can('media.add')) {
    app.toast(t('This browser may only look, not add.'), { kind: 'error' });
    return;
  }
  const address = h('input', { type: 'url', value: url ?? '', spellcheck: false, autocomplete: 'off', placeholder: 'https://…' });
  const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
  const found = h('div', { class: 'form' });
  const options = placeOptions(app, { torrents: false });
  let info = null;
  let lookingUp = false;
  const choice = { kind: 'video', videoFormat: 'mp4', audioFormat: 'mp3', maxHeight: null, audioBitrate: 192 };
  const lookButton = button(t('Look for Video or Audio'), { icon: 'search', onClick: () => lookUp() });
  const download = button(t('Download'), { kind: 'prominent', disabled: true, onClick: () => add() });

  // What's downloaded is what was looked up, also when the address was changed since.
  let lookedUp = '';
  address.addEventListener('input', () => {
    if (address.value.trim() !== lookedUp) download.disabled = true;
  });

  async function lookUp() {
    const link = address.value.trim();
    if (!/^https?:\/\//i.test(link)) {
      setText(problem, t('That isn’t a web address.'));
      return;
    }
    setText(problem, '');
    lookingUp = true;
    lookButton.disabled = true;
    download.disabled = true;
    lookedUp = link;
    found.replaceChildren(h('p', { class: 'quiet', attrs: { role: 'status' }, text: t('Looking up the link…') }));
    try {
      info = await app.ask('media.info', { url: link });
    } catch (error) {
      info = null;
      found.replaceChildren();
      setText(problem, app.errorText(error));
    } finally {
      lookingUp = false;
      lookButton.disabled = false;
    }
    if (info) drawFound();
  }

  function drawFound() {
    const heights = [...new Set((info.qualities ?? []).map((quality) => quality.height).filter(Boolean))].sort((a, b) => b - a);
    const qualityChoice = choices([{ value: '', label: t('Best') }, ...heights.map((height) => ({ value: String(height), label: `${height}p` }))], choice.maxHeight ? String(choice.maxHeight) : '', (value) => {
      choice.maxHeight = value ? Number(value) : null;
    }, { label: t('Quality') });
    const videoFormat = choices(VIDEO_FORMATS.map((item) => ({ value: item.value, label: t(item.label) })), choice.videoFormat, (value) => { choice.videoFormat = value; }, { label: t('Format') });
    const bitrate = choices(BITRATES.map((value) => ({ value: String(value), label: t('%lld kbps', value) })), String(choice.audioBitrate), (value) => { choice.audioBitrate = Number(value); }, { label: t('Quality') });
    const bitrateField = field(t('Quality'), bitrate);
    const audioFormat = choices(AUDIO_FORMATS.map((item) => ({ value: item.value, label: t(item.label) })), choice.audioFormat, (value) => {
      choice.audioFormat = value;
      bitrateField.hidden = !AUDIO_FORMATS.find((item) => item.value === value)?.bitrate;
    }, { label: t('Format') });
    const videoFields = h('div', { class: 'inline-fields' }, field(t('Quality'), qualityChoice), field(t('Format'), videoFormat));
    const audioFields = h('div', { class: 'inline-fields', hidden: true }, field(t('Format'), audioFormat), bitrateField);
    const kind = info.hasVideo === false
      ? null
      : segmented(t('Kind'), [{ value: 'video', label: t('Video') }, { value: 'audio', label: t('Audio') }], choice.kind, (value) => {
          choice.kind = value;
          videoFields.hidden = value !== 'video';
          audioFields.hidden = value !== 'audio';
        });
    if (info.hasVideo === false) {
      choice.kind = 'audio';
      videoFields.hidden = true;
      audioFields.hidden = false;
    }
    found.replaceChildren(
      group(null,
        h('div', { class: 'line' }, icon(info.hasVideo === false ? 'speaker' : 'film'), h('div', { class: 'line-main' },
          h('p', { class: 'line-title', text: info.title || address.value }),
          h('p', { class: 'line-sub', text: [info.author, info.duration ? duration(info.duration) : null, info.entries?.length ? t('Items: %lld', info.entries.length) : null, info.isLive ? t('Live') : null].filter(Boolean).join(' · ') })))),
      kind ? field(t('Kind'), kind) : null,
      videoFields,
      audioFields,
      options.element,
    );
    download.disabled = false;
  }

  async function add() {
    if (!info) return;
    const mistake = options.check();
    if (mistake) {
      setText(problem, mistake);
      return;
    }
    const mediaOptions = { kind: choice.kind, videoFormat: choice.videoFormat, audioFormat: choice.audioFormat, convertsForQuickTime: false };
    if (choice.kind === 'video' && choice.maxHeight) mediaOptions.maxHeight = choice.maxHeight;
    if (choice.kind === 'audio' && AUDIO_FORMATS.find((item) => item.value === choice.audioFormat)?.bitrate) mediaOptions.audioBitrate = choice.audioBitrate;
    const save = options.save();
    download.disabled = true;
    const result = await app.act('media.add', { url: lookedUp, info, options: mediaOptions, ...(save ? { save } : {}) }, { success: t('Added to Swirl'), failure: t('Couldn’t Add the Download') });
    download.disabled = false;
    if (result.ok) view.close();
  }

  const view = sheet({
    title: t('Download Video or Audio'),
    wide: true,
    content: [h('form', { class: 'form', on: { submit: (event) => { event.preventDefault(); lookUp(); } } }, field(t('Website'), address), lookButton), problem, found],
    actions: [button(t('Cancel'), { onClick: () => view.close() }), download],
    onClose: () => {
      if (lookingUp && app.can('media.cancelLookups')) app.act('media.cancelLookups');
    },
  });
  if (url) lookUp();
}

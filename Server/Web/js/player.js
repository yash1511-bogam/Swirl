// Playing from the server: the address comes through the connection (torrent.streamURL, media.playURL, cloud.playURL) and
// is the server's own /play/… on the page's origin. The browser's player plays what it can; for the rest the server converts
// as it goes (Docs/SERVER.md, "Watching from the server").

import { h } from './dom.js';
import { t, N } from './i18n.js';
import { sheet, button, choices } from './ui.js';

const VIDEO = /\.(mp4|m4v|mov|mkv|webm|avi|wmv|flv|ts|m2ts|mpg|mpeg|3gp|ogv)$/i;
const AUDIO = /\.(mp3|m4a|aac|flac|wav|ogg|oga|opus|alac|aiff?|wma)$/i;

const TYPES = {
  mp4: 'video/mp4', m4v: 'video/mp4', mov: 'video/quicktime', mkv: 'video/x-matroska', webm: 'video/webm', ogv: 'video/ogg', ts: 'video/mp2t',
  mp3: 'audio/mpeg', m4a: 'audio/mp4', aac: 'audio/aac', flac: 'audio/flac', wav: 'audio/wav', ogg: 'audio/ogg', oga: 'audio/ogg', opus: 'audio/ogg',
};

const PROFILES = [
  { value: '1080p', label: '1080p' },
  { value: '720p', label: '720p' },
  { value: '480p', label: '480p' },
  { value: 'audio', label: N('Audio') },
];

export function isPlayable(name) {
  return VIDEO.test(name ?? '') || AUDIO.test(name ?? '');
}

function extension(name) {
  const match = /\.([a-z0-9]+)$/i.exec(name ?? '');
  return match ? match[1].toLowerCase() : '';
}

/** Whether an address is the server's own place for playing, on the page's own origin. Anything else isn't loaded. */
export function isOwnPlayAddress(address) {
  try {
    const url = new URL(address, location.href);
    return url.origin === location.origin && url.pathname.startsWith('/play/');
  } catch {
    return false;
  }
}

// A server that hands out streams instead of addresses (REMOTE.md, "Playing from the server") is read through the
// connection: the service worker answers the player's requests for /stream/<id>/<name>, and asks this page for each range.
const streams = new Map();
let bridged = false;

function bridgeStreams(app) {
  streams.app = app;
  if (bridged || !navigator.serviceWorker) return;
  bridged = true;
  navigator.serviceWorker.addEventListener('message', async (event) => {
    const request = event.data;
    const port = event.ports?.[0];
    if (request?.type !== 'stream-read' || !port) return;
    if (!streams.has(request.id) || !streams.app) {
      port.postMessage({ error: 'notFound' });
      return;
    }
    try {
      let piece;
      // A device reads two pieces at once; a third, such as after the player sought while a piece was still coming, waits for
      // one of them a moment.
      for (let tries = 0; ; tries++) {
        try {
          piece = await streams.app.ask('stream.read', { id: request.id, offset: request.offset, length: request.length });
          break;
        } catch (error) {
          if (error?.code !== 'busy' || tries >= 40) throw error;
          await new Promise((resolve) => setTimeout(resolve, 250));
        }
      }
      port.postMessage({ data: piece?.data ?? '', offset: piece?.offset ?? request.offset, size: piece?.size, type: piece?.type ?? streams.get(request.id) });
    } catch (error) {
      port.postMessage({ error: error?.code ?? 'failed' });
    }
  });
}

/** Asks the server where to play, then plays it in a sheet. `stop` is called with the address when the sheet closes. */
export async function play(app, { method, args, name, stop }) {
  let answer;
  try {
    answer = await app.ask(method, args);
  } catch (error) {
    app.toast(app.errorText(error), { kind: 'error' });
    return;
  }
  let address = typeof answer?.url === 'string' ? answer.url : null;
  const stream = answer?.stream;
  const streamId = typeof stream?.id === 'string' && /^[0-9a-f]{32}$/.test(stream.id) ? stream.id : null;
  // A stream the server opened ends there once it isn't played, as in the apps; the cloud's own stop may have ended it already.
  const closeStream = () => {
    if (!streamId) return;
    streams.delete(streamId);
    if (app.can('stream.close')) app.connection.call('stream.close', { id: streamId }, { changes: true }).catch(() => {});
  };
  if (streamId && app.can('stream.read') && navigator.serviceWorker?.controller) {
    bridgeStreams(app);
    streams.set(streamId, stream.type ?? answer.type ?? '');
    address = `/stream/${streamId}/${encodeURIComponent(stream.name ?? name ?? 'file')}`;
  }
  if (!address || !(isOwnPlayAddress(address) || address.startsWith('/stream/'))) {
    closeStream();
    if (typeof answer?.url === 'string') stop?.(answer.url);
    app.toast(t('This server doesn’t offer its files for playing in the browser yet.'), { kind: 'error' });
    return;
  }
  const base = new URL(address, location.href);
  const type = (typeof answer.type === 'string' && answer.type) || TYPES[extension(name)] || '';
  const isAudio = AUDIO.test(name ?? '') || type.startsWith('audio/');
  const player = h(isAudio ? 'audio' : 'video', { attrs: { controls: true, playsinline: true, preload: 'metadata', 'aria-label': name ?? t('Player') } });
  const probe = document.createElement(isAudio ? 'audio' : 'video');
  const playable = !type || probe.canPlayType(type) !== '';
  const note = h('p', { class: 'field-hint', attrs: { role: 'status' } });
  // Converting is the server's player address's own, in the qualities its answer names (none where it doesn't convert); a
  // stream read through the connection plays as it is.
  const named = Array.isArray(answer.conversions) ? PROFILES.filter((item) => answer.conversions.includes(item.value)) : PROFILES;
  const qualities = address.startsWith('/stream/') ? [] : named.filter((item) => !isAudio || item.value === 'audio');
  const canConvert = qualities.length > 0;
  let profile = (qualities.find((item) => item.value === '720p') ?? qualities[0])?.value ?? '';
  // A converted stream starts at 0 wherever it began in the film, so its own time is counted from there.
  let offset = 0;
  let converting = false;
  const profileChoice = choices(
    qualities.map((item) => ({ value: item.value, label: item.value === 'audio' ? t(item.label) : item.label })),
    profile,
    (value) => {
      profile = value;
    },
    { label: t('Quality') },
  );

  const useAddress = (converted) => {
    const url = new URL(base);
    converting = converted;
    if (converted) {
      url.searchParams.set('convert', profile);
      const start = Math.floor(offset + (player.currentTime || 0));
      if (start > 0) url.searchParams.set('start', String(start));
      offset = start;
    } else {
      offset = 0;
    }
    player.src = url.pathname + url.search;
    player.play().catch(() => {
      // Starting may need a touch first; the controls are there for it.
    });
  };

  const convertButton = button(t('Convert and Play'), { icon: 'refresh', onClick: () => { note.textContent = t('Converting…'); useAddress(true); } });
  player.addEventListener('error', () => {
    // A conversion that failed, such as while the server converts as much as it may, can be asked for again, also in another quality.
    if (converting) note.textContent = t('The server couldn’t convert this file.');
    else note.textContent = canConvert ? t('This browser can’t play this format. Swirl Server can convert it while it plays.') : t('Can’t Play This Format');
    convertButton.hidden = !canConvert;
  });
  player.addEventListener('playing', () => {
    note.textContent = '';
  });
  // A browser that plays the file may still want a smaller quality for its line, so the quality is offered with its button.
  convertButton.hidden = !canConvert;
  profileChoice.hidden = !canConvert;
  if (!playable) note.textContent = canConvert ? t('This browser can’t play this format. Swirl Server can convert it while it plays.') : t('Can’t Play This Format');

  const view = sheet({
    title: name ?? t('Play'),
    wide: !isAudio,
    content: h('div', { class: 'player' }, player, note, h('div', { class: 'inline-fields' }, profileChoice, convertButton)),
    actions: [button(t('Close'), { onClick: () => view.close() })],
    onClose: () => {
      player.pause();
      player.removeAttribute('src');
      player.load();
      closeStream();
      stop?.(typeof answer.url === 'string' ? answer.url : address);
    },
  });
  if (playable || !canConvert) useAddress(false);
}

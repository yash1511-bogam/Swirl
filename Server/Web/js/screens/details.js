// A transfer's details, with the apps' sections: General, Files (tree, priority, rename, play), Peers, Trackers, Web Seeds,
// Pieces and Activity. The details are asked for every two seconds while they're open and the page is seen; the transfer's
// own line comes with every update.

import { h, icon, setText, svg, uid } from '../dom.js';
import { t, N, bytes, speed, percent, date, relative, duration, number, compareText } from '../i18n.js';
import { button, menuButton, progress, group, row, empty, ask, confirm, notHere, choices, toggle, keepFocus } from '../ui.js';
import { transferActions, transferMenu, statusOf, progressKind, shownProgress, isResting, FILE_PRIORITIES, PRIORITIES } from './common.js';
import { play, isPlayable } from '../player.js';
import { hostOf } from './bans.js';

const TABS = [
  { id: 'general', label: N('General'), icon: 'info' },
  { id: 'files', label: N('Files'), icon: 'file' },
  { id: 'peers', label: N('Peers'), icon: 'peers' },
  { id: 'trackers', label: N('Trackers'), icon: 'globe' },
  { id: 'webseeds', label: N('Web Seeds'), icon: 'link' },
  { id: 'pieces', label: N('Pieces'), icon: 'pieces' },
  { id: 'activity', label: N('Activity'), icon: 'activity' },
];
const EVERY = 2_000;

function base64Bits(text) {
  try {
    const binary = atob(text ?? '');
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  } catch {
    return new Uint8Array(0);
  }
}

function cssColor(name, fallback) {
  const value = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
  return value || fallback;
}

export function mount(app, container, { id, tab, besides }) {
  const all = transferActions(app);
  // Removed from here, the transfer is gone, so the list comes back.
  const actions = { ...all, remove: async (ids) => { const removed = await all.remove(ids); if (removed) app.navigate('transfers'); return removed; } };
  // Folders the person closed stay closed while the details are drawn again.
  const collapsed = new Set();
  let shownTab = TABS.some((item) => item.id === tab) ? tab : 'general';
  let details = null;
  let failure = null;
  let asking = false;
  let timer = null;
  let stopped = false;
  // File priorities the person just chose, shown until the details from the server have them.
  const chosenPriorities = new Map();
  const torrent = () => app.store.value('update')?.torrents?.find((item) => item.id === id) ?? details?.snapshot ?? null;

  // Beside the list, the transfer is a part of the page under the list's heading, so its own heading is one level lower.
  const title = h(besides ? 'h2' : 'h1', { tabIndex: -1 });
  const status = h('p', { class: 'card-status' });
  const bar = progress(t('Progress'));
  const backButton = button(besides ? t('Close') : t('Back'), { icon: besides ? 'close' : 'chevronLeft', quiet: true, onClick: () => app.navigate('transfers') });
  const toggleButton = button(t('Pause'), { icon: 'pause', onClick: () => {
    const now = torrent();
    if (!now) return;
    (isResting(now) ? actions.resume : actions.pause)([id]);
  } });
  const more = menuButton(t('More'), () => (torrent() ? transferMenu(app, actions, [torrent()]) : []));
  const head = h('div', { class: 'screen-head' }, backButton, title, toggleButton, more);
  const tablist = h('div', { class: 'tabs', attrs: { role: 'tablist', 'aria-label': t('Inspector Section') } });
  const panel = h('div', { attrs: { role: 'tabpanel', tabindex: '0' }, id: uid('panel') });
  const tabButtons = new Map();
  for (const item of TABS) {
    const tabButton = h('button', { type: 'button', class: 'tab', id: uid('tab'), attrs: { role: 'tab', 'aria-controls': panel.id, 'aria-selected': String(item.id === shownTab), tabindex: item.id === shownTab ? '0' : '-1' } }, t(item.label));
    tabButton.addEventListener('click', () => choose(item.id, true));
    tabButtons.set(item.id, tabButton);
    tablist.append(tabButton);
  }
  tablist.addEventListener('keydown', (event) => {
    const index = TABS.findIndex((item) => item.id === shownTab);
    const next = event.key === 'ArrowRight' ? index + 1 : event.key === 'ArrowLeft' ? index - 1 : event.key === 'Home' ? 0 : event.key === 'End' ? TABS.length - 1 : null;
    if (next === null) return;
    event.preventDefault();
    const item = TABS[(next + TABS.length) % TABS.length];
    choose(item.id, true);
    tabButtons.get(item.id).focus();
  });
  container.replaceChildren(head, status, bar, tablist, panel);

  function choose(next, fromPerson) {
    if (next === shownTab && panel.childElementCount) return;
    shownTab = next;
    for (const [key, tabButton] of tabButtons) {
      tabButton.setAttribute('aria-selected', String(key === next));
      tabButton.tabIndex = key === next ? 0 : -1;
    }
    panel.setAttribute('aria-labelledby', tabButtons.get(next).id);
    if (fromPerson) history.replaceState(null, '', `#/transfers/${encodeURIComponent(id)}/${next}`);
    draw(true);
  }

  function header() {
    const now = torrent();
    if (!now) {
      setText(title, details ? details.snapshot?.name : t('Loading…'));
      return;
    }
    setText(title, now.name || t('Fetching Metadata'));
    const state = statusOf(now);
    setText(status, state.text);
    status.dataset.kind = state.kind;
    bar.update(shownProgress(now), progressKind(now), { indeterminate: now.activity === 'fetchingMetadata' });
    const resting = isResting(now);
    toggleButton.hidden = !app.can(resting ? 'torrent.resume' : 'torrent.pause');
    setText(toggleButton.querySelector('.button-label'), resting ? t('Resume') : t('Pause'));
    const path = toggleButton.querySelector('path');
    path.setAttribute('d', resting ? 'M8 5.5v13l11-6.5z' : 'M9 6v12M15 6v12');
    path.setAttribute('fill', resting ? 'currentColor' : 'none');
    path.setAttribute('stroke', resting ? 'none' : 'currentColor');
  }

  // Sections are drawn again when new details come, except where the person is in the middle of something.
  let lastDrawn = null;
  let filesShown = null;
  function draw(force = false) {
    header();
    if (!force && panel.contains(document.activeElement) && document.activeElement !== panel && ['files', 'trackers', 'peers', 'webseeds'].includes(shownTab)) {
      return;
    }
    if (!details && !force && lastDrawn === shownTab) return;
    lastDrawn = shownTab;
    if (!details) {
      panel.replaceChildren(failure ? empty('warning', t('Something Went Wrong'), failure) : empty('info', t('Loading…'), null));
      return;
    }
    // A tree of many files is only made again when what it shows changed: progress to a tenth of a percent, priorities, checks.
    if (shownTab === 'files') {
      const shown = (details.files ?? []).map((file) => `${file.index}:${chosenPriorities.get(file.index) ?? file.priority}:${Math.floor((file.progress ?? 0) * 1000)}:${file.check ?? ''}`).join('|');
      if (!force && shown === filesShown) return;
      filesShown = shown;
    } else {
      filesShown = null;
    }
    const builders = { general, files, peers, trackers, webseeds, pieces, activity };
    keepFocus(panel, () => panel.replaceChildren(...[builders[shownTab]()].flat().filter(Boolean)));
  }

  function general() {
    const snapshot = torrent() ?? details.snapshot;
    const categories = app.store.value('settings')?.categories?.categories ?? [];
    const category = categories.find((item) => item.id === snapshot.category);
    const priority = PRIORITIES.find((item) => item.value === snapshot.priority);
    const swarm = snapshot.swarmSeeds !== undefined || snapshot.swarmLeechers !== undefined
      ? t('Seeds: %lld', snapshot.swarmSeeds ?? 0) + ' · ' + t('Leechers: %lld', snapshot.swarmLeechers ?? 0)
      : snapshot.swarmEstimate ? t('DHT estimate · Seeds: %lld · Peers: %lld', snapshot.swarmEstimate.seeds ?? 0, snapshot.swarmEstimate.peers ?? 0) : '';
    const rows = [
      row(t('Size'), bytes(snapshot.totalSize)),
      snapshot.wantedSize !== snapshot.totalSize ? row(t('Chosen'), bytes(snapshot.wantedSize)) : null,
      row(t('Progress'), percent(snapshot.progress, 1)),
      row(t('Downloaded'), bytes(snapshot.downloadedTotal)),
      row(t('Uploaded'), bytes(snapshot.uploadedTotal)),
      row(t('Ratio'), number(snapshot.ratio ?? 0, 2)),
      row(t('Download speed'), speed(snapshot.downloadRate)),
      row(t('Upload speed'), speed(snapshot.uploadRate)),
      snapshot.eta ? row(t('Time Remaining'), duration(snapshot.eta)) : null,
      row(t('Connected peers'), t('%lld connected · %lld seeds', (snapshot.connectedPeers ?? 0) + (snapshot.connectedSeeds ?? 0), snapshot.connectedSeeds ?? 0)),
      swarm ? row(t('Swarm'), swarm) : null,
      row(t('Availability'), number(snapshot.availability ?? 0, 2)),
    ];
    const where = [
      snapshot.destination ? row(t('In the Cloud'), cloudPlace(snapshot.destination)) : row(t('Saved In'), snapshot.savePath),
      row(t('Added'), date(snapshot.addedDate)),
      snapshot.completedDate ? row(t('Date Finished'), date(snapshot.completedDate)) : null,
      row(t('Priority'), priority ? t(priority.label) : ''),
      row(t('Labels'), (snapshot.labels ?? []).join(', ') || t('None')),
      categories.length ? row(t('Category'), category?.name ?? t('No Category')) : null,
      // In the unit the limits are set in, 1,024 bytes a second to a KB/s, so what was typed is what shows.
      snapshot.downloadLimit || snapshot.uploadLimit ? row(t('Limit'), `↓ ${snapshot.downloadLimit ? `${number(Math.round(snapshot.downloadLimit / 1024))} ${t('KB/s')}` : '∞'} · ↑ ${snapshot.uploadLimit ? `${number(Math.round(snapshot.uploadLimit / 1024))} ${t('KB/s')}` : '∞'}`) : null,
      snapshot.ratioLimit || snapshot.seedTimeLimitMinutes ? row(t('Seeding Goals'), [snapshot.ratioLimit ? `${t('Ratio')} ${number(snapshot.ratioLimit, 2)}` : null, snapshot.seedTimeLimitMinutes ? duration(snapshot.seedTimeLimitMinutes * 60) : null].filter(Boolean).join(' · ')) : null,
    ];
    const hash = (label, value) => {
      const element = row(label, value);
      element.querySelector('.row-value').classList.add('mono');
      return element;
    };
    const about = [
      row(t('Private or Public'), snapshot.isPrivate ? t('Private torrent') : t('Public torrent')),
      snapshot.version ? row(t('Version'), snapshot.version === 'hybrid' ? t('Hybrid (v1 + v2)') : snapshot.version === 'v2' ? t('BitTorrent v2') : t('BitTorrent v1')) : null,
      snapshot.infoHashV1 ? hash(t('Info Hash v1'), snapshot.infoHashV1) : null,
      snapshot.infoHashV2 ? hash(t('Info Hash v2'), snapshot.infoHashV2) : null,
      details.pieceLength ? row(t('Piece Size'), bytes(details.pieceLength)) : null,
      details.createdBy ? row(t('Created By'), details.createdBy) : null,
      details.creationDate ? row(t('Created'), date(details.creationDate)) : null,
      details.comment ? row(t('Comment'), details.comment) : null,
      details.wastedBytes ? row(t('Wasted'), `${bytes(details.wastedBytes)} · ${t('Failed: %lld', details.hashFailures ?? 0)}`) : null,
    ];
    return [group(t('Transfer'), ...rows.filter(Boolean)), group(t('Where'), ...where.filter(Boolean)), group(t('About'), ...about.filter(Boolean))];
  }

  // "account/path" as the person knows it: the connection's name, then the folder.
  function cloudPlace(destination) {
    const slash = destination.indexOf('/');
    const account = slash < 0 ? destination : destination.slice(0, slash);
    const known = app.store.value('cloud')?.accounts?.find((item) => item.id === account);
    return known ? [known.name || known.provider, slash < 0 ? '' : destination.slice(slash + 1)].filter(Boolean).join(' › ') : destination;
  }

  function files() {
    const list = details.files ?? [];
    if (!list.length) return empty('file', t('No Files'), torrent()?.hasMetadata === false ? t('Waiting for Metadata') : null);
    const canChange = app.can('torrent.setFilePriorities');
    const canRename = app.can('torrent.renameFile');
    const canPlay = app.can('torrent.streamURL');
    const tree = { folders: new Map(), files: [] };
    for (const file of list) {
      let node = tree;
      const parts = file.path ?? [];
      for (const part of parts.slice(0, -1)) {
        if (!node.folders.has(part)) node.folders.set(part, { folders: new Map(), files: [] });
        node = node.folders.get(part);
      }
      node.files.push(file);
    }
    const priorityOf = (file) => chosenPriorities.get(file.index) ?? file.priority;
    const filesIn = (node) => [...node.files, ...[...node.folders.values()].flatMap(filesIn)];
    const options = FILE_PRIORITIES.map((item) => ({ value: String(item.value), label: t(item.label) }));
    const setPriorities = async (indexes, value) => {
      const priorities = {};
      for (const index of indexes) {
        priorities[String(index)] = value;
        chosenPriorities.set(index, value);
      }
      draw(true);
      const result = await app.act('torrent.setFilePriorities', { id, priorities });
      if (!result.ok) for (const index of indexes) chosenPriorities.delete(index);
      draw(true);
    };
    const build = (node, depth, at) => {
      const items = [];
      const folders = [...node.folders.entries()].sort((a, b) => compareText(a[0], b[0]));
      for (const [name, folder] of folders) {
        const place = `${at}/${name}`;
        const isOpen = !collapsed.has(place);
        const inside = filesIn(folder);
        const values = new Set(inside.map(priorityOf));
        const length = inside.reduce((sum, file) => sum + (file.length ?? 0), 0);
        const done = inside.reduce((sum, file) => sum + (file.length ?? 0) * (file.progress ?? 0), 0);
        const select = canChange
          ? choices([...(values.size > 1 ? [{ value: '', label: t('Mixed') }] : []), ...options], values.size === 1 ? String([...values][0]) : '', (value) => {
              if (value !== '') setPriorities(inside.map((file) => file.index), Number(value));
            }, { label: t('Priority of “%@”', name) })
          : null;
        const childList = h('ul', { class: 'tree', hidden: !isOpen }, ...build(folder, depth + 1, place));
        const expander = h('button', { type: 'button', class: 'button button-icon', attrs: { 'aria-expanded': String(isOpen), 'aria-label': name } }, icon(isOpen ? 'chevronDown' : 'chevronRight'));
        expander.addEventListener('click', () => {
          const open = expander.getAttribute('aria-expanded') === 'true';
          expander.setAttribute('aria-expanded', String(!open));
          childList.hidden = open;
          if (open) collapsed.add(place);
          else collapsed.delete(place);
          expander.querySelector('path').setAttribute('d', open ? 'M9 6l6 6-6 6' : 'M6 9l6 6 6-6');
        });
        items.push(h('li', {},
          h('div', { class: 'tree-row' }, expander, icon('folder'), h('span', { class: 'tree-name', text: name }), h('span', { class: 'quiet', text: `${bytes(length)} · ${percent(length ? done / length : 0)}` }), select),
          childList));
      }
      for (const file of [...node.files].sort((a, b) => compareText(a.path?.at(-1), b.path?.at(-1)))) {
        const name = file.path?.at(-1) ?? '';
        const fileBar = progress(t('Progress of “%@”', name));
        fileBar.update(file.progress ?? 0, priorityOf(file) === 0 ? 'resting' : file.progress >= 1 ? 'upload' : 'download');
        const select = canChange ? choices(options, String(priorityOf(file)), (value) => setPriorities([file.index], Number(value)), { label: t('Priority of “%@”', name) }) : null;
        const check = file.check === 'checked' ? t('Checked') : file.check === 'sizeMatches' ? t('Size matches') : file.check === 'notChecked' ? t('Not checked') : null;
        const tools = [];
        // Every file's buttons have the same words, so each says which file it's for.
        const nameId = `file-${file.index}`;
        if (canPlay && isPlayable(name) && (file.progress ?? 0) > 0) {
          tools.push(button(t('Play'), { icon: 'play', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: () => play(app, { method: 'torrent.streamURL', args: { id, index: file.index }, name }) }));
        }
        if (canRename) {
          tools.push(button(t('Rename File'), { icon: 'pencil', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: async () => {
            const next = await ask({ title: t('Rename File'), label: t('Name'), value: name, yes: t('Rename') });
            if (next && next !== name) app.act('torrent.renameFile', { id, index: file.index, name: next }, { success: t('Renamed to “%@”', next) });
          } }));
        }
        items.push(h('li', {},
          h('div', { class: 'tree-row' }, icon('file'), h('span', { class: 'tree-name' }, h('span', { id: nameId, text: name }), h('br'), h('span', { class: 'quiet', text: [bytes(file.length), percent(file.progress ?? 0), check].filter(Boolean).join(' · ') })), fileBar, select, ...tools)));
      }
      return items;
    };
    const chosen = list.filter((file) => priorityOf(file) !== 0);
    return [
      h('p', { class: 'quiet', text: t('%lld of %lld files', chosen.length, list.length) }),
      h('ul', { class: 'tree', attrs: { 'aria-label': t('Files') } }, ...build(tree, 0, '')),
      canChange ? null : notHere(t('Priorities of files need the right to control.')),
    ];
  }

  function table(headers, rows) {
    return h('div', { class: 'table-wrap' }, h('table', {},
      h('thead', {}, h('tr', {}, ...headers.map((header) => h('th', { class: header.number ? 'number' : null, attrs: { scope: 'col' }, text: header.label })))),
      h('tbody', {}, ...rows.map((cells) => h('tr', {}, ...cells.map((cell, i) => h('td', { class: headers[i]?.number ? 'number' : null }, cell)))))));
  }

  function peers() {
    const list = [...(details.peers ?? [])].sort((a, b) => (b.downloadRate ?? 0) + (b.uploadRate ?? 0) - (a.downloadRate ?? 0) - (a.uploadRate ?? 0));
    const tools = app.can('torrent.addPeer')
      ? h('div', { class: 'tools' }, button(t('Add Peer…'), { icon: 'plus', onClick: async () => {
          const text = await ask({ title: t('Add Peer'), label: t('Address'), placeholder: '192.168.1.20:51413', yes: t('Add'), check: (value) => {
            // The engine takes ports from 1 to 65535 only.
            const port = /^(?:\[[0-9a-fA-F:.]+\]|[^\s:]+):(\d{1,5})$/.exec(value)?.[1];
            return port && Number(port) >= 1 && Number(port) <= 65_535 ? null : t('Missing or wrong value: %@', t('Address'));
          } });
          if (!text) return;
          const colon = text.lastIndexOf(':');
          const host = text.slice(0, colon).replace(/^\[|\]$/g, '');
          const port = Number(text.slice(colon + 1));
          app.act('torrent.addPeer', { id, host, port });
        } }))
      : null;
    if (!list.length) return [tools, empty('peers', t('No Peers'), null)];
    // A peer's address is kept away from every transfer of the server, for a day or until it's lifted (Bans and Blocklists).
    const canBan = app.can('ban.add');
    const ban = (peer, forADay) => app.act('ban.add', { host: hostOf(peer.address), forADay, id }, { success: t('Banned') });
    // Each Ban says which peer it's for, by ids of its own: the details are on the screen twice for a moment when the layout changes.
    const addressIds = uid('peer');
    return [
      tools,
      table(
        [{ label: t('Address') }, { label: t('Client') }, { label: t('Progress'), number: true }, { label: '↓', number: true }, { label: '↑', number: true }, { label: t('Connection') }, ...(canBan ? [{ label: t('Ban') }] : [])],
        list.map((peer, index) => [
          h('span', { class: 'mono', id: `${addressIds}-${index}`, text: peer.address ?? '' }),
          peer.client || '—',
          percent(peer.progress ?? 0),
          peer.downloadRate ? speed(peer.downloadRate) : '',
          peer.uploadRate ? speed(peer.uploadRate) : '',
          [peer.isUTP ? 'uTP' : 'TCP', peer.isEncrypted ? t('Encrypted') : null, peer.isIncoming ? t('Incoming') : null, peer.isSeed ? t('Seed') : peer.isPartialSeed ? t('Partial seed') : null, peer.flags].filter(Boolean).join(' · '),
          ...(canBan && peer.address ? [(() => {
            const more = menuButton(t('Ban'), [
              { label: t('Ban for a Day'), icon: 'shield', onSelect: () => ban(peer, true) },
              { label: t('Ban for Good'), icon: 'shield', destructive: true, onSelect: () => ban(peer, false) },
            ], { icon: 'shield' });
            more.setAttribute('aria-describedby', `${addressIds}-${index}`);
            return more;
          })()] : canBan ? [''] : []),
        ]),
      ),
    ];
  }

  function trackerState(tracker) {
    switch (tracker.state) {
      case 'working':
        return t('Works');
      case 'updating':
        return t('Announcing…');
      case 'failed':
        return t('Didn’t work');
      case 'disabled':
        return t('Disabled');
      default:
        return tracker.countedAt ? t('Counted since %@', relative(tracker.countedAt)) : t('Not contacted yet');
    }
  }

  function trackers() {
    const list = details.trackers ?? [];
    const snapshot = torrent();
    const tools = h('div', { class: 'tools' },
      app.can('torrent.addTracker') ? button(t('Add Tracker'), { icon: 'plus', onClick: async () => {
        const url = await ask({ title: t('Add Tracker'), label: t('Address'), placeholder: 'udp://tracker.example.org:1337/announce', type: 'url', yes: t('Add'), check: (value) => (/^(udp|https?|wss?):\/\//i.test(value) ? null : t('That isn’t a web address.')) });
        if (url) app.act('torrent.addTracker', { id, url });
      } }) : null,
      app.can('torrent.reannounce') ? button(t('Reannounce'), { icon: 'refresh', onClick: () => actions.reannounce([id]) }) : null);
    if (snapshot?.isPrivate) tools.append(h('p', { class: 'field-hint', text: t('A private torrent only uses its own trackers.') }));
    if (!list.length) return [tools, empty('globe', t('No Trackers'), null)];
    return [
      tools,
      table(
        [{ label: t('Tracker') }, { label: t('Tier'), number: true }, { label: t('Status') }, { label: t('Seeds'), number: true }, { label: t('Peers'), number: true }, { label: t('Next look') }, { label: '' }],
        list.map((tracker, index) => [
          h('span', { class: 'mono', id: `tracker-${index}`, text: tracker.url }),
          String((tracker.tier ?? 0) + 1),
          h('span', {}, trackerState(tracker), tracker.message ? h('br') : null, tracker.message ? h('span', { class: 'quiet', text: tracker.message }) : null, tracker.warning ? h('br') : null, tracker.warning ? h('span', { class: 'quiet', text: tracker.warning }) : null),
          tracker.seeders ?? '—',
          tracker.leechers ?? '—',
          tracker.nextAnnounce ? relative(tracker.nextAnnounce) : '',
          app.can('torrent.removeTracker') ? button(t('Remove Tracker'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': `tracker-${index}` }, onClick: async () => {
            if (await confirm({ title: t('Remove Tracker'), message: tracker.url, yes: t('Remove'), destructive: true })) app.act('torrent.removeTracker', { id, url: tracker.url });
          } }) : '',
        ]),
      ),
    ];
  }

  function webseeds() {
    const list = details.webSeeds ?? [];
    const canAdd = app.can('torrent.addWebSeed');
    const tools = h('div', { class: 'tools' },
      canAdd ? button(t('Add Web Seed'), { icon: 'plus', onClick: async () => {
        const url = await ask({ title: t('Add Web Seed'), label: t('Address'), type: 'url', placeholder: 'https://example.org/files/', yes: t('Add'), check: (value) => (/^https?:\/\//i.test(value) ? null : t('That isn’t a web address.')) });
        if (url) app.act('torrent.addWebSeed', { id, url });
      } }) : null,
      app.can('torrent.setWebSeedsEnabled') ? toggle(t('Use Web Seeds'), !details.webSeedsAreOff, (on) => app.act('torrent.setWebSeedsEnabled', { id, on })) : null);
    const note = canAdd ? null : notHere(t('Web seeds are added and removed on the server itself.'));
    if (!list.length) return [tools, note, empty('link', t('No Web Seeds'), null)];
    return [
      tools,
      note,
      table(
        [{ label: t('Address') }, { label: t('Status') }, { label: '↓', number: true }, { label: t('Downloaded'), number: true }, { label: '' }],
        list.map((seed, index) => {
          // Every row's controls have the same words, so each says which address it's for.
          const urlId = `webseed-${index}`;
          const use = app.can('torrent.setWebSeedEnabled') ? toggle(t('Use It'), seed.isEnabled !== false, (on) => app.act('torrent.setWebSeedEnabled', { id, url: seed.url, on })) : null;
          use?.querySelector('input')?.setAttribute('aria-describedby', urlId);
          return [
            h('span', { class: 'mono', id: urlId, text: seed.url }),
            h('span', {}, seed.stateText ?? seed.state ?? '', seed.message ? h('br') : null, seed.message ? h('span', { class: 'quiet', text: seed.message }) : null),
            seed.downloadRate ? speed(seed.downloadRate) : '',
            bytes(seed.downloaded ?? 0),
            h('span', { class: 'line-actions' },
              use,
              app.can('torrent.removeWebSeed') ? button(t('Remove Web Seed'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': urlId }, onClick: () => app.act('torrent.removeWebSeed', { id, url: seed.url }) }) : null),
          ];
        }),
      ),
    ];
  }

  function pieces() {
    const map = details.pieces;
    if (!map || !map.pieceCount) return empty('pieces', t('No Pieces Yet'), null);
    const have = base64Bits(map.have);
    const count = map.pieceCount;
    const columns = 64;
    const cells = Math.min(count, columns * 48);
    const per = count / cells;
    const rows = Math.ceil(cells / columns);
    const size = 10;
    const canvas = h('canvas', { class: 'pieces', attrs: { role: 'img', 'aria-label': t('%lld of %lld pieces verified', map.verified ?? 0, count) } });
    const scale = window.devicePixelRatio || 1;
    canvas.width = columns * size * scale;
    canvas.height = rows * size * scale;
    const context = canvas.getContext('2d');
    if (context) {
      context.scale(scale, scale);
      const accent = cssColor('--accent', '#007aff');
      const warning = cssColor('--warning', '#ff8d28');
      const off = cssColor('--switch-off', '#d5d6da');
      const downloading = map.downloading ?? {};
      for (let cell = 0; cell < cells; cell++) {
        const first = Math.floor(cell * per);
        const last = Math.max(first + 1, Math.floor((cell + 1) * per));
        let owned = 0;
        let getting = false;
        for (let piece = first; piece < last; piece++) {
          if ((have[piece >> 3] >> (7 - (piece & 7))) & 1) owned += 1;
          else if (downloading[String(piece)] !== undefined) getting = true;
        }
        const share = owned / (last - first);
        context.fillStyle = off;
        const x = (cell % columns) * size;
        const y = Math.floor(cell / columns) * size;
        context.fillRect(x + 1, y + 1, size - 2, size - 2);
        if (share > 0) {
          context.globalAlpha = 0.35 + 0.65 * share;
          context.fillStyle = accent;
          context.fillRect(x + 1, y + 1, size - 2, size - 2);
          context.globalAlpha = 1;
        } else if (getting) {
          context.fillStyle = warning;
          context.fillRect(x + 1, y + 1, size - 2, size - 2);
        }
      }
    }
    const availability = map.availability ?? [];
    const rare = availability.length ? availability.filter((value) => value <= 1).length : 0;
    return [
      canvas,
      h('p', { class: 'legend' }, h('span', { class: 'have', text: t('Verified') }), h('span', { class: 'getting', text: t('Downloading') }), h('span', { text: t('Missing') })),
      group(null,
        row(t('Pieces'), t('%lld of %lld pieces verified', map.verified ?? 0, count)),
        row(t('Piece Size'), bytes(map.pieceLength)),
        availability.length ? row(t('Availability'), t('Pieces with at most one source: %lld', rare)) : null),
    ];
  }

  function activity() {
    const history = details.speedHistory ?? [];
    const events = [...(details.events ?? [])].reverse();
    let chart = null;
    if (history.length > 1) {
      const width = 600;
      const height = 160;
      const most = Math.max(1, ...history.map((sample) => Math.max(sample.download ?? 0, sample.upload ?? 0)));
      const first = history[0].date;
      const span = Math.max(1, history.at(-1).date - first);
      const line = (key) => history.map((sample, i) => `${i ? 'L' : 'M'}${(((sample.date - first) / span) * width).toFixed(1)} ${(height - ((sample[key] ?? 0) / most) * (height - 8)).toFixed(1)}`).join('');
      const latest = history.at(-1);
      chart = svg('svg', { viewBox: `0 0 ${width} ${height}`, class: 'chart', role: 'img', 'aria-label': t('Downloading at %@, uploading at %@', speed(latest.download ?? 0), speed(latest.upload ?? 0)), preserveAspectRatio: 'none' },
        svg('path', { d: line('download'), fill: 'none', stroke: cssColor('--accent', '#007aff'), 'stroke-width': 2, 'vector-effect': 'non-scaling-stroke' }),
        svg('path', { d: line('upload'), fill: 'none', stroke: cssColor('--upload', '#34c759'), 'stroke-width': 2, 'vector-effect': 'non-scaling-stroke' }));
    }
    return [
      chart,
      chart ? h('p', { class: 'legend' }, h('span', { class: 'have', text: t('Download speed') }), h('span', { class: 'upload', text: t('Upload speed') }), h('span', { class: 'quiet', text: t('Up to %@', speed(Math.max(...history.map((sample) => Math.max(sample.download ?? 0, sample.upload ?? 0))))) })) : null,
      events.length
        ? group(t('Events'), ...events.slice(0, 200).map((event) => h('div', { class: 'line' }, icon(event.kind === 'error' ? 'warning' : event.kind === 'warning' ? 'warning' : 'info'), h('div', { class: 'line-main' }, h('p', { class: 'line-title', text: event.message }), h('p', { class: 'line-sub', text: date(event.date) })))))
        : empty('activity', t('No History'), null),
    ];
  }

  async function fetchDetails() {
    if (stopped || asking || document.visibilityState === 'hidden') return;
    asking = true;
    try {
      const answer = await app.ask('torrent.details', { id });
      if (stopped) return;
      details = answer;
      failure = null;
      for (const file of details.files ?? []) if (chosenPriorities.get(file.index) === file.priority) chosenPriorities.delete(file.index);
    } catch (error) {
      if (stopped) return;
      failure = error?.code === 'notFound' ? t('This transfer is no longer in the list.') : app.errorText(error);
      if (error?.code === 'notFound') {
        // A transfer that's gone isn't asked about again.
        details = null;
        clearInterval(timer);
      }
    } finally {
      asking = false;
    }
    draw(!details);
  }

  const unsubscribe = app.store.subscribe('update', () => {
    header();
    if (shownTab === 'general' && details) draw(false);
  });
  choose(shownTab, false);
  if (app.connection.welcome && !app.can('torrent.details')) {
    failure = t('This browser may not see the details of transfers.');
    draw(true);
  } else if (!app.connection.welcome) {
    // Until the server greets, the transfer's own line from before is all there is; the screen is made again then.
    draw(true);
  } else {
    fetchDetails();
    timer = setInterval(fetchDetails, EVERY);
  }
  const onVisible = () => {
    if (document.visibilityState === 'visible') fetchDetails();
  };
  document.addEventListener('visibilitychange', onVisible);

  return {
    update(route) {
      const next = route.parts[1];
      if (next && next !== shownTab && TABS.some((item) => item.id === next)) choose(next, false);
    },
    unmount() {
      stopped = true;
      clearInterval(timer);
      unsubscribe();
      document.removeEventListener('visibilitychange', onVisible);
    },
  };
}

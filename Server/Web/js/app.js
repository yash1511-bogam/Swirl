// Swirl's web page: signs in, connects to the server, shows the last known state at once, and puts the screens
// in place. Everything it says and does goes through the language of Docs/MOBILE.md, carried as Docs/REMOTE.md describes.

import { h, icon, setText, setAttr } from './dom.js';
import { t, N, useLanguage, matchLanguage, translate, relative, speed } from './i18n.js';
import { Connection, RemoteError } from './connection.js';
import { Store } from './store.js';
import { loadStates, saveStates, forgetEverything, choice, choose } from './keep.js';
import { currentSession, signOut, describeBrowser, takeInvitationFromAddress } from './auth.js';
import { signInScreen, invitationScreen, RIGHTS } from './signin.js';
import { toast, announce, sheet, button, menuButton, closeEverything } from './ui.js';
import * as transfers from './screens/transfers.js';
import * as details from './screens/details.js';
import * as media from './screens/media.js';
import * as cloud from './screens/cloud.js';
import * as feeds from './screens/feeds.js';
import * as settings from './screens/settings.js';
import * as serverPages from './screens/server.js';
import { openAdd } from './screens/add.js';

const VERSION = '1';
// States, and the events that happen once, which the server only sends to whoever watches them. Topics of newer servers
// (`web`, `categories`, and the server's own pages' `route`, `backups` and `watchedFolders`) are asked for too; the server leaves
// out what it doesn't have.
const TOPICS = ['update', 'media', 'uploads', 'feeds', 'feedRules', 'cloud', 'settings', 'web', 'categories', 'route', 'backups', 'watchedFolders', 'completed', 'failed', 'mediaCompleted', 'mediaFailed', 'webCompleted', 'webFailed', 'uploadsFinished', 'problem'];
const RANK = { look: 0, add: 1, control: 2, manage: 3 };
// The ways of adding; the Add button is there when the server allows any of them.
const ADDING = ['torrent.addMagnet', 'torrent.add', 'media.add', 'web.add'];
const SAVE_EVERY = 10_000;
// How long the kept state of a session waits for the server's word on it before it shows anyway.
const SLOW_SESSION = 2_000;

const SCREENS = [
  { id: 'transfers', label: N('Transfers'), icon: 'transfers', module: transfers },
  { id: 'media', label: N('Video & Audio'), icon: 'film', module: media },
  { id: 'cloud', label: N('Cloud'), icon: 'cloud', module: cloud },
  { id: 'feeds', label: N('Feeds'), icon: 'feed', module: feeds },
  { id: 'settings', label: N('Settings'), icon: 'sliders', module: settings },
];

const root = document.getElementById('root');
const wide = matchMedia('(min-width: 80rem)');

/** Words for the codes that RemoteKit and the page agree on, in the page's language; the engine's own come with their words. */
export function errorText(error) {
  const code = error instanceof RemoteError || error?.code ? error.code : '';
  switch (code) {
    case 'forbidden':
      return t('This browser may not do that.');
    case 'forbiddenFolder':
      return t('That folder isn’t one that other devices may use.');
    case 'unknownMethod':
      return t('This server can’t do that.');
    case 'invalid':
      return error.detail ? t('Missing or wrong value: %@', String(error.detail)) : t('Something in it isn’t right.');
    case 'busy':
      return t('The server is busy. Try again in a moment.');
    case 'tooLarge':
      return t('That’s too large to send or receive.');
    case 'lost':
      return t('The connection was lost before the server answered.');
    case 'unsent':
      return t('It wasn’t sent, because the server couldn’t be reached.');
    case 'removed':
    case 'unknown':
      return t('This browser was removed from the server.');
    case 'expired':
      return t('The session ended. Sign in again.');
    case 'restarting':
      return t('Swirl Server is starting again. Try again in a moment.');
    default:
      return error?.message && error.message !== code ? error.message : t('Something went wrong');
  }
}

class App {
  constructor(session) {
    this.session = session;
    this.owner = `${session.server?.id ?? ''}/${session.device.id}`;
    this.store = new Store();
    this.views = { main: null, detail: null };
    this.cleanups = [];
    this.lastSaved = 0;
    this.lastChange = 0;
    this.pendingAdd = null;
    this.signature = null;
    this.resyncing = new Set();
    this.lastRoute = null;
    this.connection = new Connection({
      url: `wss://${location.host}/api/socket`,
      device: { ...describeBrowser(), app: `web ${VERSION}` },
      checkSession: async () => {
        try {
          return (await currentSession()).signedIn ? 'signedIn' : 'signedOut';
        } catch {
          return 'unreachable';
        }
      },
    });
  }

  // Rights and methods.

  get rights() {
    return this.connection.welcome?.device?.rights ?? this.session.device.rights ?? 'look';
  }

  atLeast(right) {
    return (RANK[this.rights] ?? 0) >= RANK[right];
  }

  /** Whether the server lets this browser call a method. Until it greeted, nothing is offered that it might refuse. */
  can(method) {
    if (this.connection.welcome) return this.connection.can(method);
    return false;
  }

  hasTopic(topic) {
    return this.connection.welcome?.topics.has(topic) ?? this.store.has(topic);
  }

  /** A call that only reads. Throws a RemoteError when it's refused. */
  ask(method, args = {}) {
    return this.connection.call(method, args);
  }

  toast(message, options) {
    toast(message, options);
  }

  errorText(error) {
    return errorText(error);
  }

  /**
   * A call that changes something, shown at once with `apply` on `topic`'s state and taken back if the server refuses.
   * Gives {ok, value} or {ok: false, error}, after a message for the person when it failed.
   */
  async act(method, args = {}, { topic, apply, success, failure } = {}) {
    const change = topic && apply ? this.store.optimistic(topic, apply) : null;
    try {
      const value = await this.connection.call(method, args, { changes: true });
      change?.confirm();
      if (success) {
        toast(success, { kind: 'success' });
        announce(success);
      }
      return { ok: true, value };
    } catch (error) {
      change?.revert();
      // Leaving, such as signing out, ends what was on its way; that's no mistake worth a message.
      if (error?.code === 'leaving') return { ok: false, error };
      const words = failure ? `${failure} ${errorText(error)}` : errorText(error);
      toast(words, { kind: 'error' });
      return { ok: false, error };
    }
  }

  navigate(path) {
    const target = `#/${path}`;
    if (location.hash === target) this.render();
    else location.hash = target;
  }

  route() {
    // Other fragments, such as the skip link's #main, aren't places of the page.
    if (location.hash && !location.hash.startsWith('#/')) return this.lastRoute ?? { screen: SCREENS[0].id, parts: [] };
    const parts = location.hash.replace(/^#\/?/, '').split('/').filter(Boolean).map((part) => {
      try {
        return decodeURIComponent(part);
      } catch {
        return part;
      }
    });
    const screen = SCREENS.find((item) => item.id === parts[0]) ?? SCREENS[0];
    this.lastRoute = { screen: screen.id, parts: parts.slice(1) };
    return this.lastRoute;
  }

  // The shell.

  async start({ fresh }) {
    const kept = await loadStates(this.owner);
    for (const state of kept) this.store.setState(state.topic, state.seq, state.raw, { old: true, received: state.received });
    this.build();
    this.bindConnection();
    this.connection.watch(TOPICS);
    this.connection.start();
    this.render();
    if (fresh) this.focusMain();
    const saver = setInterval(() => this.save(), SAVE_EVERY);
    const onHide = () => {
      if (document.visibilityState === 'hidden') this.save(true);
      else this.connection.wake();
    };
    const onOnline = () => this.connection.wake();
    const onHash = () => {
      if (!location.hash || location.hash.startsWith('#/')) this.render({ focus: true });
    };
    const onWide = () => this.render();
    const onKey = (event) => this.key(event);
    document.addEventListener('visibilitychange', onHide);
    addEventListener('pagehide', onHide);
    addEventListener('online', onOnline);
    addEventListener('hashchange', onHash);
    wide.addEventListener('change', onWide);
    document.addEventListener('keydown', onKey);
    this.cleanups.push(() => {
      clearInterval(saver);
      document.removeEventListener('visibilitychange', onHide);
      removeEventListener('pagehide', onHide);
      removeEventListener('online', onOnline);
      removeEventListener('hashchange', onHash);
      wide.removeEventListener('change', onWide);
      document.removeEventListener('keydown', onKey);
    });
    this.store.addEventListener('changed', () => {
      this.lastChange = Date.now();
      this.updateBadges();
      this.updateOld();
    });
    // A restore that starts the server's engine again is said wherever the page is.
    this.cleanups.push(serverPages.watchRestart(this));
    this.acceptDrops();
  }

  build() {
    const navItem = (screen, place) => {
      const badge = h('span', { class: 'nav-badge', hidden: true });
      const item = h('a', { class: 'nav-item', href: `#/${screen.id}`, dataset: { screen: screen.id } }, icon(screen.icon), h('span', { text: t(screen.label) }), badge);
      item.badge = badge;
      if (place === 'side') item.title = `${t(screen.label)} (${SCREENS.indexOf(screen) + 1})`;
      return item;
    };
    this.status = h('span', { class: 'status', attrs: { role: 'status' } });
    this.serverName = h('span', { class: 'brand-name' });
    const account = menuButton(t('Account'), () => this.accountMenu(), { icon: 'person' });
    this.addButton = button(t('Add'), { icon: 'plus', quiet: true, kind: 'plain', onClick: () => openAdd(this, {}) });
    // Until the server greets, nothing is offered that it might refuse.
    this.addButton.hidden = true;
    const top = h(
      'header',
      { class: 'topbar' },
      h('a', { class: 'brand', href: '#/transfers' }, h('img', { src: '/icons/icon.svg', alt: t('Swirl') }), this.serverName),
      this.status,
      h('span', { class: 'topbar-spacer' }),
      this.addButton,
      account,
    );
    this.sideItems = SCREENS.map((screen) => navItem(screen, 'side'));
    this.tabItems = SCREENS.map((screen) => navItem(screen, 'tabs'));
    const side = h('nav', { class: 'sidebar', attrs: { 'aria-label': t('Swirl') } }, ...this.sideItems);
    const tabs = h('nav', { class: 'tabbar', attrs: { 'aria-label': t('Swirl') } }, ...this.tabItems);
    this.banner = h('div', { class: 'banner', attrs: { role: 'status' } });
    this.main = h('main', { class: 'main', id: 'main', tabIndex: -1 });
    this.detail = h('aside', { class: 'detail', attrs: { 'aria-label': t('Details') } });
    this.shell = h('div', { class: 'shell' }, top, side, this.main, this.detail, tabs);
    root.replaceChildren(this.shell);
    this.updateStatus();
  }

  bindConnection() {
    const connection = this.connection;
    connection.addEventListener('phase', () => {
      if (connection.phase !== 'open') this.store.markOld();
      this.updateStatus();
      this.updateOld();
    });
    connection.addEventListener('welcome', (event) => {
      const welcome = event.detail;
      // The server's own words for this browser, also where the page began with the kept session alone.
      if (welcome.device?.id === this.session.device.id) this.session = { ...this.session, device: { ...this.session.device, ...welcome.device } };
      setText(this.serverName, welcome.server?.name || this.session.server?.name || 'Swirl');
      this.addButton.hidden = !ADDING.some((method) => connection.can(method));
      // Each new connection greets again; the screens are only made again when what this browser may do changed.
      const signature = `${welcome.device?.rights}|${[...welcome.methods].sort().join(',')}|${[...welcome.topics].sort().join(',')}`;
      if (signature !== this.signature) {
        this.signature = signature;
        this.rerender();
      }
      this.resyncing.clear();
      if (this.pendingAdd) {
        const pending = this.pendingAdd;
        this.pendingAdd = null;
        openAdd(this, pending);
      }
    });
    connection.addEventListener('state', (event) => {
      const { topic, seq, value } = event.detail;
      this.resyncing.delete(topic);
      this.store.setState(topic, seq, value);
    });
    connection.addEventListener('change', (event) => {
      const { topic, seq, base, patch } = event.detail;
      if (this.store.change(topic, seq, base, patch) || this.resyncing.has(topic)) return;
      // One request for the whole state is enough, however many changes that don't fit are on their way.
      this.resyncing.add(topic);
      connection.resync(topic);
    });
    connection.addEventListener('event', (event) => this.happened(event.detail.topic, event.detail.value ?? {}));
    connection.addEventListener('device', (event) => {
      const right = RIGHTS[event.detail.device?.rights];
      if (right) toast(t('This browser may now: %@', t(right.name)));
      this.addButton.hidden = !ADDING.some((method) => connection.can(method));
      this.rerender();
    });
    connection.addEventListener('ended', (event) => this.ended(event.detail.reason));
  }

  updateStatus() {
    const phase = this.connection.phase;
    this.status.dataset.phase = phase;
    const words = {
      idle: t('Not connected'),
      connecting: t('Connecting…'),
      open: t('Connected'),
      waiting: t('Waiting to connect again'),
      ended: t('Not connected'),
    };
    setText(this.status, words[phase] ?? '');
    if (!this.serverName.textContent) setText(this.serverName, this.session.server?.name || 'Swirl');
  }

  updateOld() {
    const old = this.connection.phase !== 'open' && this.store.has('update') && this.store.isOld('update');
    this.main.classList.toggle('is-old', old);
    if (!old) {
      if (this.banner.isConnected) this.banner.remove();
      return;
    }
    const when = this.store.received('update');
    const words = when ? t('Showing what was known %@, while Swirl connects.', relative(when / 1000)) : t('Showing what was known before, while Swirl connects.');
    setText(this.banner, words);
    // The banner belongs to the content, so it's the first thing read there.
    if (!this.banner.isConnected) this.main.prepend(this.banner);
  }

  updateBadges() {
    const state = this.store.value('feeds');
    let unread = 0;
    if (state?.items) for (const list of Object.values(state.items)) if (Array.isArray(list)) unread += list.filter((item) => !item.isRead).length;
    for (const item of [...this.sideItems, ...this.tabItems]) {
      if (item.dataset.screen !== 'feeds') continue;
      item.badge.hidden = unread === 0;
      setText(item.badge, unread > 999 ? '999+' : String(unread));
      setAttr(item, 'aria-label', unread ? `${t('Feeds')}, ${t('Unread: %lld', unread)}` : null);
    }
    const update = this.store.value('update');
    if (update?.statistics) {
      const { downloadRate = 0, uploadRate = 0 } = update.statistics;
      document.title = downloadRate + uploadRate > 0 ? `↓ ${speed(downloadRate)} ↑ ${speed(uploadRate)} · Swirl` : 'Swirl';
    }
  }

  // Screens: the list and a transfer beside it where there's room, or one at a time.

  render({ focus = false } = {}) {
    const route = this.route();
    for (const item of [...this.sideItems, ...this.tabItems]) setAttr(item, 'aria-current', item.dataset.screen === route.screen ? 'page' : null);
    const transferId = route.screen === 'transfers' ? route.parts[0] : null;
    const besides = Boolean(transferId) && wide.matches;
    // The section of a transfer's details is part of the address, but changing it keeps the same details on the screen.
    // The server's own pages are below its settings (screens/server.js).
    const page = route.screen === 'settings' && route.parts[0] ? `settings/${route.parts[0]}` : null;
    const mainKey = transferId && !besides ? `details/${transferId}` : page ?? route.screen;
    const detailKey = besides ? `details/${transferId}` : null;
    this.shell.classList.toggle('has-detail', besides);
    this.place('main', this.main, mainKey, route, focus);
    this.place('detail', this.detail, detailKey, route, false);
    this.updateOld();
  }

  place(slot, container, key, route, focus) {
    const view = this.views[slot];
    if (view && view.key === key) {
      view.handle?.update?.(route);
      return;
    }
    view?.handle?.unmount?.();
    container.replaceChildren();
    if (slot === 'main' && this.banner.isConnected) this.banner.remove();
    if (!key) {
      this.views[slot] = null;
      return;
    }
    let handle;
    if (key.startsWith('details/')) {
      handle = details.mount(this, container, { id: route.parts[0], tab: route.parts[1], besides: slot === 'detail' });
    } else if (key.startsWith('settings/')) {
      handle = serverPages.mount(this, container, route);
    } else {
      const screen = SCREENS.find((item) => item.id === key) ?? SCREENS[0];
      handle = screen.module.mount(this, container, route);
    }
    this.views[slot] = { key, handle };
    // Going somewhere else moves the focus to its heading, so screen readers start there; drawing again doesn't.
    if (focus) this.focusMain();
  }

  /** Everything again, such as after the rights changed. */
  rerender() {
    for (const slot of ['main', 'detail']) {
      this.views[slot]?.handle?.unmount?.();
      this.views[slot] = null;
    }
    this.render();
  }

  focusMain() {
    const heading = this.main.querySelector('h1');
    if (heading) {
      heading.tabIndex = -1;
      heading.focus({ preventScroll: true });
    } else {
      this.main.focus({ preventScroll: true });
    }
  }

  // The keyboard: 1 to 5 for the screens, / to search, N to add, ? for all of them.

  key(event) {
    if (event.defaultPrevented || event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return;
    if (document.querySelector('dialog[open], .menu')) return;
    const target = event.target;
    if (target instanceof Element && target.closest('input, textarea, select, [contenteditable="true"]')) {
      if (event.key === 'Escape' && target instanceof HTMLElement) target.blur();
      return;
    }
    const number = Number(event.key);
    if (Number.isInteger(number) && number >= 1 && number <= SCREENS.length) {
      event.preventDefault();
      this.navigate(SCREENS[number - 1].id);
      return;
    }
    switch (event.key) {
      case '/': {
        const search = this.main.querySelector('[data-search]');
        if (search) {
          event.preventDefault();
          search.focus();
        }
        break;
      }
      case 'n':
      case 'N':
      case '+':
        if (!this.addButton.hidden) {
          event.preventDefault();
          openAdd(this, {});
        }
        break;
      case '?':
        event.preventDefault();
        this.shortcuts();
        break;
      case 'Escape':
        if (this.route().parts[0]) {
          event.preventDefault();
          this.navigate(this.route().screen);
        }
        break;
      default:
    }
  }

  shortcuts() {
    const line = (keys, words) => [h('span', {}, ...keys.flatMap((key, i) => [i ? ' ' : null, h('kbd', { text: key })])), h('span', { text: words })];
    sheet({
      title: t('Keyboard Shortcuts'),
      content: h(
        'div',
        { class: 'shortcuts' },
        ...line(['1', '2', '3', '4', '5'], t('Transfers, Video & Audio, Cloud, Feeds and Settings')),
        ...line(['N'], t('Add')),
        ...line(['/'], t('Search')),
        ...line(['↑', '↓'], t('Move through the list')),
        ...line(['Enter'], t('Open the transfer')),
        ...line(['Space'], t('Pause or resume, or choose while selecting')),
        ...line(['S'], t('Select Several')),
        ...line(['Ctrl', 'A'], t('Select All')),
        ...line(['Delete'], t('Remove')),
        ...line(['Esc'], t('Close, or end the selection')),
        ...line(['?'], t('Keyboard Shortcuts')),
      ),
    });
  }

  accountMenu() {
    const right = RIGHTS[this.rights] ?? RIGHTS.look;
    return [
      { label: t('Signed in as %@', this.session.device.name ?? this.session.person ?? ''), icon: 'person', disabled: true },
      { label: t('May: %@', t(right.name)), icon: 'lock', disabled: true },
      null,
      { label: t('Settings'), icon: 'sliders', onSelect: () => this.navigate('settings') },
      { label: t('Keyboard Shortcuts'), icon: 'keyboard', onSelect: () => this.shortcuts() },
      null,
      { label: t('Sign Out'), icon: 'signOut', destructive: true, onSelect: () => this.signOut(false) },
    ];
  }

  // What happened once on the server.

  happened(topic, value) {
    switch (topic) {
      case 'completed':
      case 'mediaCompleted':
      case 'webCompleted': {
        const name = value.name ?? value.title ?? '';
        const words = t('“%@” Is Ready', name);
        toast(words, { kind: 'success' });
        announce(words);
        break;
      }
      case 'failed':
      case 'mediaFailed':
      case 'webFailed': {
        const words = `${t('“%@” Stopped', value.name ?? value.title ?? '')} ${value.message ?? ''}`.trim();
        toast(words, { kind: 'error' });
        announce(words, { urgent: true });
        break;
      }
      case 'uploadsFinished': {
        // Nothing is left to send to the cloud: the same words as the apps' notification (UploadNotice.swift).
        const count = Number.isInteger(value.count) && value.count > 0 ? value.count : 1;
        const title = count === 1 ? t('Upload Complete') : t('Uploads Complete');
        const detail = count === 1 ? value.name ?? '' : t('Files: %lld', count);
        const words = detail ? `${title}: ${detail}` : title;
        toast(words, { kind: 'success' });
        announce(words);
        break;
      }
      case 'problem':
        toast([value.title, value.message].filter(Boolean).join(': '), { kind: 'error' });
        break;
      default:
    }
  }

  save(now = false) {
    if (this.connection.ended) return;
    if (!now && this.lastChange <= this.lastSaved) return;
    this.lastSaved = Date.now();
    saveStates(this.owner, this.store.snapshot());
  }

  async signOut(everywhere) {
    // The page leaves first, so the server ending its socket isn't taken for a session that expired.
    this.finish();
    let reached = true;
    try {
      await signOut(everywhere);
    } catch {
      reached = false;
    }
    await forgetEverything();
    if (!reached) toast(t('The server couldn’t be reached. This browser forgot everything, and the session ends when it expires.'), { kind: 'error' });
    showSignIn({ message: t('Signed out.') });
  }

  ended(reason) {
    if (reason === 'leaving' || this.finished) return;
    this.finish();
    if (reason === 'version') {
      root.replaceChildren(
        h('main', { class: 'welcome', id: 'main' }, h('div', { class: 'welcome-card' },
          h('h1', { text: t('A Newer Page Is Needed') }),
          h('p', { class: 'lead', text: t('This page and the server don’t speak the same version. Reload the page to get the server’s own.') }),
          button(t('Reload'), { kind: 'prominent', onClick: () => reloadNewest() }))),
      );
      return;
    }
    forgetEverything().then(() => showSignIn({ message: errorText({ code: reason }) }));
  }

  finish() {
    if (this.finished) return;
    this.finished = true;
    closeEverything();
    for (const cleanup of this.cleanups.splice(0)) cleanup();
    for (const slot of ['main', 'detail']) this.views[slot]?.handle?.unmount?.();
    this.views = { main: null, detail: null };
    this.connection.stop('leaving');
    this.store.clear();
    // The tab's title showed the server's speeds.
    document.title = 'Swirl';
    current = null;
  }

  // Torrent files dropped anywhere on the page go to the add sheet.
  acceptDrops() {
    let depth = 0;
    let overlay = null;
    const hasFiles = (event) => [...(event.dataTransfer?.types ?? [])].includes('Files');
    const hide = () => {
      depth = 0;
      overlay?.remove();
      overlay = null;
    };
    const enter = (event) => {
      if (!hasFiles(event) || !this.can('torrent.inspect')) return;
      event.preventDefault();
      depth += 1;
      overlay ??= document.body.appendChild(h('div', { class: 'drop', attrs: { 'aria-hidden': 'true' }, text: t('Drop to Add Transfers') }));
    };
    const over = (event) => {
      if (hasFiles(event) && this.can('torrent.inspect')) event.preventDefault();
    };
    const leave = () => {
      depth -= 1;
      if (depth <= 0) hide();
    };
    const drop = (event) => {
      if (!hasFiles(event)) return;
      event.preventDefault();
      hide();
      const files = [...event.dataTransfer.files];
      if (files.length) openAdd(this, { files });
    };
    document.addEventListener('dragenter', enter);
    document.addEventListener('dragover', over);
    document.addEventListener('dragleave', leave);
    document.addEventListener('drop', drop);
    this.cleanups.push(() => {
      hide();
      document.removeEventListener('dragenter', enter);
      document.removeEventListener('dragover', over);
      document.removeEventListener('dragleave', leave);
      document.removeEventListener('drop', drop);
    });
  }
}

let current = null;
let stopConditional = null;
// A link or files handed to the page (share sheet, magnet: links, opened torrent files), kept until it's connected.
let handedOver = null;

function showSignIn({ message, passkeys } = {}) {
  stopConditional?.();
  stopConditional = signInScreen(root, {
    passkeys,
    serverName: choice('serverName'),
    done: (session) => begin(session, true),
    invited: (invitation) => showInvitation(invitation),
  });
  if (message) toast(message);
}

function showInvitation(invitation) {
  stopConditional?.();
  stopConditional = null;
  invitationScreen(root, {
    invitation,
    done: (session) => begin(session, true),
    cancel: () => showSignIn({}),
  });
}

async function begin(session, fresh) {
  stopConditional?.();
  stopConditional = null;
  choose('session', { owner: `${session.server?.id ?? ''}/${session.device.id}`, expires: session.expires ?? 0 });
  if (session.server?.name) choose('serverName', session.server.name);
  current = new App(session);
  current.pendingAdd = handedOver;
  handedOver = null;
  await current.start({ fresh });
}

// A magnet link from the handler, or what a share sheet gave: many apps leave the link out of `share-url`, or send it empty,
// and put it in the text, so every part that isn't empty goes to the add sheet, which takes the links out of it.
function handedText(parameters) {
  const parts = ['magnet', 'share-url', 'share-text', 'url'].map((name) => parameters.get(name)).filter(Boolean);
  return parts.length ? parts.join('\n').slice(0, 64 * 1024) : null;
}

function takeHandedOver() {
  const text = handedText(new URLSearchParams(location.search));
  if (location.search) history.replaceState(null, '', location.pathname + location.hash);
  if (text) handedOver = { text };
  if ('launchQueue' in window) {
    window.launchQueue.setConsumer(async (launch) => {
      // An open window gets what it's handed here: a magnet link or a shared link in the address, or files.
      if (launch.targetURL) {
        const given = handedText(new URL(launch.targetURL).searchParams);
        if (given) {
          const pending = { text: given };
          if (current?.connection.welcome) openAdd(current, pending);
          else if (current) current.pendingAdd = pending;
          else handedOver = pending;
        }
      }
      const files = [];
      for (const handle of launch.files ?? []) {
        try {
          files.push(await handle.getFile());
        } catch {
          // A file that can't be read isn't added.
        }
      }
      if (!files.length) return;
      if (current?.connection.welcome) openAdd(current, { files });
      else if (current) current.pendingAdd = { files };
      else handedOver = { files };
    });
  }
}

/** Loads the newest page the worker has, or asks the server again where there's no worker. */
function reloadNewest() {
  const worker = navigator.serviceWorker?.controller;
  if (!worker) {
    location.reload();
    return;
  }
  worker.postMessage({ type: 'activate' });
  // The worker answers with "activated"; without an answer the page reloads anyway.
  setTimeout(() => location.reload(), 5_000);
}

function registerWorker() {
  if (!('serviceWorker' in navigator)) return;
  // The policy refuses every script address but the page's own worker.
  const policy = window.trustedTypes?.createPolicy('swirl', {
    createScriptURL: (url) => {
      if (url === '/sw.js') return url;
      throw new TypeError('Not the page’s own worker');
    },
  });
  navigator.serviceWorker.register(policy ? policy.createScriptURL('/sw.js') : '/sw.js', { scope: '/' }).catch(() => {
    // Without the worker, the page works as before, only not without the server.
  });
  navigator.serviceWorker.addEventListener('message', (event) => {
    if (event.data?.type === 'ready') {
      toast(t('A new version of this page is ready.'), {
        duration: 60_000,
        action: { label: t('Reload'), onSelect: () => reloadNewest() },
      });
    } else if (event.data?.type === 'activated') {
      location.reload();
    }
  });
}

async function boot() {
  // The invitation's secret leaves the address before anything else, also before the words load, which may take a while.
  const invitation = takeInvitationFromAddress();
  takeHandedOver();
  const look = choice('appearance', 'system');
  if (look === 'light' || look === 'dark') document.documentElement.dataset.look = look;
  await useLanguage(choice('language') ?? matchLanguage(navigator.languages));
  translate(document);
  registerWorker();
  if (invitation) {
    showInvitation({ secret: invitation });
    return;
  }
  // The last known state comes at once while the session is asked about, but only for a session that hasn't expired: a slow
  // answer doesn't hold it up, and the connection finds out whether the session still holds.
  const hint = choice('session');
  const kept = hint && hint.expires * 1000 > Date.now() ? hint : null;
  const asking = currentSession().catch(() => null);
  const session = kept ? await Promise.race([asking, new Promise((resolve) => setTimeout(resolve, SLOW_SESSION))]) : await asking;
  if (session?.signedIn) {
    await begin(session.session, false);
    return;
  }
  if (!session && kept) {
    // The server can't be reached, or not yet: the kept state of the last session, marked as old, until it can.
    const [server, device] = String(kept.owner).split('/');
    await begin({ device: { id: device, rights: 'look' }, server: { id: server, name: choice('serverName') }, expires: kept.expires }, false);
    return;
  }
  await forgetEverything();
  showSignIn({ passkeys: session?.passkeys });
}

boot();

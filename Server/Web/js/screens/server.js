// The server's own pages, under Settings: time plans and conditions, the route, watched folders, backups and moving in,
// bans and blocklists, statistics and the diagnostics report. Each is at #/settings/<page>, offered when the server has what it
// shows, and its controls follow the browser's rights as everywhere else. A restore that starts the server's engine again is
// shown wherever the page is.

import { h, icon } from '../dom.js';
import { t, N } from '../i18n.js';
import { group, toast, announce } from '../ui.js';
import * as plans from './plans.js';
import * as routePage from './route.js';
import * as watched from './watched.js';
import * as backups from './backups.js';
import * as bans from './bans.js';
import * as statistics from './statistics.js';

/** Each page, with what the server has to offer for it to be shown. */
export const PAGES = [
  { id: 'plans', label: N('Time Plans and Conditions'), icon: 'clock', offered: (app) => app.can('queue.timeline'), mount: plans.mount },
  { id: 'route', label: N('Route'), icon: 'globe', offered: (app) => app.hasTopic('route'), mount: routePage.mount },
  { id: 'watched', label: N('Watched Folders'), icon: 'folder', offered: (app) => app.hasTopic('watchedFolders'), mount: watched.mount },
  { id: 'backups', label: N('Backups'), icon: 'archive', offered: (app) => app.hasTopic('backups') && app.can('backup.state'), mount: backups.mount },
  { id: 'bans', label: N('Bans and Blocklists'), icon: 'shield', offered: (app) => app.can('ban.list'), mount: bans.mount },
  { id: 'statistics', label: N('Statistics'), icon: 'chart', offered: (app) => app.can('history.get'), mount: statistics.mount },
  { id: 'diagnostics', label: N('Diagnostics Report'), icon: 'info', offered: (app) => app.can('diagnostics.report'), mount: statistics.mountDiagnostics },
];

/** The page of `#/settings/<id>`, or null for the settings themselves. */
export function pageFor(id) {
  return PAGES.find((page) => page.id === id) ?? null;
}

export function mount(app, container, route) {
  const page = pageFor(route.parts[0]);
  // Until the server greeted, what it offers isn't known; the page is drawn again then.
  if (page && !app.connection.welcome) {
    container.replaceChildren(h('p', { class: 'quiet', text: t('Loading…') }));
    return null;
  }
  if (!page || !page.offered(app)) {
    // An address of a page this server doesn't have goes back to the settings.
    queueMicrotask(() => app.navigate('settings'));
    return null;
  }
  return page.mount(app, container);
}

/** The group on the settings screen that leads to each page, for every browser: what they show may be looked at. */
export function serverGroup(app) {
  const links = PAGES.filter((page) => page.offered(app)).map((page) =>
    h('a', { class: 'line line-link', href: `#/settings/${page.id}` }, icon(page.icon), h('span', { class: 'line-main line-title', text: t(page.label) }), icon('chevronRight')));
  return links.length ? group(t('This Server'), ...links) : null;
}

/**
 * Says when the server's engine starts again after a restore, and when it's back: its `backups` state says `restarting`
 * meanwhile (Docs/REMOTE.md). Gives back what stops it.
 */
export function watchRestart(app) {
  // Only what changes while the page is open is said: a state kept from an earlier visit isn't news.
  let was = null;
  return app.store.subscribe('backups', (value, { old }) => {
    if (old) return;
    const now = Boolean(value?.restarting);
    if (was === null || now === was) {
      was = now;
      return;
    }
    was = now;
    const words = now ? t('Swirl Server is starting again to put the restored settings and feeds in place. Its transfers go on by themselves.') : t('Swirl Server started again.');
    toast(words, { kind: now ? 'info' : 'success' });
    announce(words);
  });
}

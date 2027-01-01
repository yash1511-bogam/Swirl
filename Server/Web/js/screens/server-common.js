// What the server's own pages share: their head with the way back to the settings, a part of the page that's drawn again
// with the states it shows, changes of one whole setting at once, and files that the browser makes itself. Pure parts are
// exported for the page's tests.

import { h, setText } from '../dom.js';
import { t, localeCode } from '../i18n.js';
import { button, keepFocus, notHere } from '../ui.js';

/** The head of a page with its title and Back, and the part below it. Its heading gets the focus when the page opens. */
export function pageFrame(app, container, title) {
  const back = button(t('Back'), { icon: 'chevronLeft', quiet: true, onClick: () => app.navigate('settings') });
  const body = h('div', { class: 'server-page' });
  container.replaceChildren(h('div', { class: 'screen-head' }, back, h('h1', { text: title })), body);
  return body;
}

/**
 * Draws `draw()` into `body` now and whenever one of `topics` changes, keeping the focus where it was. While a field or a list
 * there has the focus, it waits until the person leaves it, so nothing changes under their fingers; a switch shows its new state
 * at once. `signatures` may say, for a topic, what of it the part shows, so that a state that changes often, such as `update`
 * every second, only draws it again when that changed. Gives back what stops it.
 */
export function live(app, body, topics, draw, signatures = {}) {
  let isStopped = false;
  let isWaiting = false;
  const redraw = () => {
    isWaiting = false;
    keepFocus(body, () => body.replaceChildren(...[draw()].flat(Infinity).filter(Boolean)));
  };
  const isTyping = () => body.contains(document.activeElement) && document.activeElement.matches('textarea, select, input:not([type=checkbox]):not([type=radio])');
  const changed = () => {
    if (isStopped) return;
    if (isTyping()) isWaiting = true;
    else redraw();
  };
  // What waited is drawn once the focus went, wherever it went.
  const left = () => setTimeout(() => {
    if (!isStopped && isWaiting && !isTyping()) redraw();
  });
  body.addEventListener('focusout', left);
  const shown = new Map(topics.filter((topic) => signatures[topic]).map((topic) => [topic, signatures[topic](app.store.value(topic))]));
  const stops = topics.map((topic) => app.store.subscribe(topic, (value) => {
    const sign = signatures[topic];
    if (sign) {
      const now = sign(value);
      if (now === shown.get(topic)) return;
      shown.set(topic, now);
    }
    changed();
  }));
  redraw();
  // `refresh` is for what came back from a call: it waits for the person's typing too.
  return {
    redraw,
    refresh: changed,
    stop: () => {
      isStopped = true;
      body.removeEventListener('focusout', left);
      stops.forEach((stop) => stop());
    },
  };
}

/** A copy of a setting as the store shows it, to change and send back whole. */
export function copyOf(value) {
  return value === undefined ? undefined : structuredClone(value);
}

/**
 * Changes one setting of the server as a whole, such as `queue` or `watchedFolders`, shown at once and taken back if the
 * server refuses. `change` gets a copy of the setting to change.
 */
export function changeSetting(app, key, change, options = {}) {
  const current = app.store.value('settings')?.[key];
  if (current === undefined) return Promise.resolve({ ok: false });
  const next = copyOf(current);
  const result = change(next);
  const value = result === undefined ? next : result;
  return app.act('settings.set', { [key]: value }, { topic: 'settings', apply: (state) => ({ ...state, [key]: value }), ...options });
}

/** A note for browsers that may only look at what devices that manage change. */
export function onlyManagers(app, method) {
  return app.can(method) ? null : notHere(t('Settings are changed by devices that manage.'));
}

/** A file that the browser makes itself and saves, such as the history for a spreadsheet. */
export function saveFile(name, type, text) {
  const url = URL.createObjectURL(new Blob([text], { type }));
  const link = h('a', { href: url, download: name, hidden: true });
  document.body.append(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 60_000);
}

/** One cell of a CSV file, as Swirl writes them: a name that looks like a formula starts with an apostrophe instead. */
export function csvCell(text) {
  let value = String(text ?? '');
  if (/^[=+\-@\t\r]/.test(value)) value = `'${value}`;
  return /[",\n\r]/.test(value) ? `"${value.replaceAll('"', '""')}"` : value;
}

/** Whether a path can be one on the server: whole, without NUL, at most 4,096 bytes, as remote control checks them. */
export function isServerPath(text) {
  return typeof text === 'string' && text.startsWith('/') && !text.includes('\0') && new TextEncoder().encode(text).length <= 4096;
}

/** A field's words of a mistake, which screen readers hear at once. */
export function problemLine() {
  return h('p', { class: 'field-problem', attrs: { role: 'alert' } });
}

export function say(element, text) {
  setText(element, text ?? '');
}

/** Minutes after midnight as a time of the person's language, such as 22:00 or 10:00 PM. */
export function clockTime(minutes) {
  const value = ((Number(minutes) || 0) % 1440 + 1440) % 1440;
  return new Intl.DateTimeFormat(localeCode(), { hour: 'numeric', minute: '2-digit', timeZone: 'UTC' }).format(new Date(Date.UTC(2023, 0, 1, 0, value)));
}

/** "HH:MM" for a time field, and back. 1440, the end of a day, is midnight. */
export function timeField(minutes) {
  const value = ((Number(minutes) || 0) % 1440 + 1440) % 1440;
  return `${String(Math.floor(value / 60)).padStart(2, '0')}:${String(value % 60).padStart(2, '0')}`;
}

export function fieldMinutes(text) {
  const match = /^(\d{1,2}):(\d{2})/.exec(String(text ?? ''));
  if (!match) return null;
  const hours = Number(match[1]), minutes = Number(match[2]);
  return hours < 24 && minutes < 60 ? hours * 60 + minutes : null;
}

/** The days of the week in the order of the person's language, as the engine counts them: 1 for Sunday to 7 for Saturday. */
export function weekOrder(locale = localeCode()) {
  let first = 1;
  try {
    const info = new Intl.Locale(locale);
    const week = typeof info.getWeekInfo === 'function' ? info.getWeekInfo() : info.weekInfo;
    // Intl counts 1 for Monday to 7 for Sunday.
    if (week && Number.isInteger(week.firstDay)) first = week.firstDay;
  } catch {
    first = 1;
  }
  const start = (first % 7) + 1;
  return Array.from({ length: 7 }, (_, index) => ((start - 1 + index) % 7) + 1);
}

/** A day's short name, such as "Mon", for the engine's number of it. */
export function dayName(day, style = 'short') {
  // 1 January 2023 was a Sunday.
  return new Intl.DateTimeFormat(localeCode(), { weekday: style, timeZone: 'UTC' }).format(new Date(Date.UTC(2023, 0, day)));
}

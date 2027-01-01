// What the page offers for one of the server's web downloads besides pausing and going on: its place in the queue
// (web.move), a speed limit of its own (web.setSpeedLimit), another address of the same file (web.addMirror), and Replace Link
// for a link that expired (web.replaceLink), which the server only takes once the new link shows the same file.

import { h } from '../dom.js';
import { t, speed } from '../i18n.js';
import { button, menuButton, sheet, field, ask } from '../ui.js';
import { problemLine, say } from './server-common.js';

// About 10 GB/s, as for a transfer's own limits.
const MOST_KB = 10_000_000;

/** The places to move a download to from `index` in a queue of `count`, as {label, to}, without those it's at already. */
export function moves(index, count) {
  const last = count - 1;
  return [
    index > 0 ? { label: 'top', to: 0 } : null,
    index > 0 ? { label: 'up', to: index - 1 } : null,
    index < last ? { label: 'down', to: index + 1 } : null,
    index < last ? { label: 'bottom', to: last } : null,
  ].filter(Boolean);
}

/** A typed web address, or null: only http and https, and nothing with spaces in it. */
export function webAddress(text) {
  const value = String(text ?? '').trim();
  if (!/^https?:\/\/\S+$/i.test(value)) return null;
  try {
    return new URL(value).protocol.startsWith('http') ? value : null;
  } catch {
    return null;
  }
}

/** The buttons for one download: Replace Link where it failed, and the menu with the rest. `about` names it for screen readers. */
export function webDownloadTools(app, download, index, count, about) {
  const tools = [];
  const replaceable = download.state !== 'done' && download.state !== 'checking' && app.can('web.replaceLink');
  if (download.state === 'failed' && replaceable) tools.push(button(t('Replace Link…'), { icon: 'link', quiet: true, attrs: about, onClick: () => replaceLink(app, download) }));
  const words = { top: t('Move to Top'), up: t('Move Up'), down: t('Move Down'), bottom: t('Move to Bottom') };
  const icons = { top: 'arrowUp', up: 'arrowUp', down: 'arrowDown', bottom: 'arrowDown' };
  const items = () => [
    ...(app.can('web.move') ? moves(index, count).map((move) => ({ label: words[move.label], icon: icons[move.label], onSelect: () => app.act('web.move', { id: download.id, to: move.to }) })) : []),
    null,
    app.can('web.setSpeedLimit') ? { label: t('Limit Download Speed'), icon: 'sliders', onSelect: () => speedLimit(app, download) } : null,
    app.can('web.addMirror') && download.state !== 'done' ? { label: t('Add Mirror'), icon: 'plus', onSelect: () => addMirror(app, download) } : null,
    replaceable ? { label: t('Replace Link…'), icon: 'link', onSelect: () => replaceLink(app, download) } : null,
  ];
  if (items().some((item) => item)) {
    const more = menuButton(t('More'), items);
    for (const [name, value] of Object.entries(about)) more.setAttribute(name, value);
    tools.push(more);
  }
  return tools;
}

function speedLimit(app, download) {
  const input = h('input', { type: 'number', min: 0, max: MOST_KB, step: 1, value: download.speedLimit ? String(Math.round(download.speedLimit / 1024)) : '', inputMode: 'numeric', placeholder: t('No limit') });
  const problem = problemLine();
  const label = `${t('Download Limit')} (${t('KB/s')})`;
  const view = sheet({
    title: t('Limit Download Speed'),
    content: h('div', { class: 'form' }, h('p', { class: 'sheet-message', text: download.name || download.url }), field(label, input, t('Only for this download. The limits for all transfers apply as well.')), problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Done'), { kind: 'prominent', onClick: () => {
        const text = input.value.trim();
        const value = Number(text);
        // Empty or 0 is no limit of its own.
        if (input.validity.badInput || (text !== '' && !(value >= 0 && value <= MOST_KB))) return say(problem, t('Missing or wrong value: %@', label));
        view.close();
        const args = { id: download.id };
        if (text !== '' && value > 0) args.limit = Math.round(value * 1024);
        app.act('web.setSpeedLimit', args, { success: args.limit ? `${t('Download Limit')}: ${speed(args.limit)}` : t('Done') });
      } }),
    ],
  });
}

async function addMirror(app, download) {
  const url = await ask({ title: t('Add Mirror'), label: t('Another address of the same file'), type: 'url', placeholder: 'https://…', yes: t('Add'), check: (text) => (webAddress(text) ? null : t('That isn’t a web address.')) });
  if (!url) return;
  app.act('web.addMirror', { id: download.id, url: webAddress(url) }, { success: t('Added') });
}

/** Replace Link: the new address is only taken once it shows the same file, and then the download goes on where it stopped. */
function replaceLink(app, download) {
  const input = h('input', { type: 'url', spellcheck: false, autocomplete: 'off', placeholder: t('The new address of the same file') });
  const problem = problemLine();
  const status = h('p', { class: 'quiet', attrs: { role: 'status' } });
  const replace = button(t('Replace'), { kind: 'prominent', onClick: async () => {
    const url = webAddress(input.value);
    if (!url) return say(problem, t('That isn’t a web address.'));
    say(problem, '');
    replace.disabled = true;
    say(status, t('Checking that the new link has the same file…'));
    // A link the person typed may be in the server's own network, which only a browser that manages may have it visit.
    const result = await app.act('web.replaceLink', { id: download.id, url, ...(app.atLeast('manage') ? { typed: true } : {}) }, { success: t('Done') });
    replace.disabled = false;
    say(status, '');
    if (result.ok) view.close();
    else say(problem, app.errorText(result.error));
  } });
  const view = sheet({
    title: t('Replace Link'),
    content: h('div', { class: 'form' },
      h('div', { class: 'field' }, h('p', { class: 'field-label', text: t('Current Link') }), h('p', { class: 'mono secret', text: download.url ?? '' })),
      field(t('New Link'), input),
      h('p', { class: 'field-hint', text: t('Swirl only takes the new link if it has the same file: the same size, and the same version or checksum, or the same bytes as what’s already here. Then the download goes on where it stopped. A sign-in only goes along to the same site.') }),
      status,
      problem),
    actions: [button(t('Cancel'), { onClick: () => view.close() }), replace],
  });
}

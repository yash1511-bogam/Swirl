// A server's bans and blocklists: the addresses it keeps away (ban.list, asked again whenever `bansRevision` in the
// statistics changes), banning one and lifting them, and the lists with their settings. Banning and loading the lists again
// need `control`; lifting bans and changing the lists need `manage`, as Docs/REMOTE.md says.

import { h, uid } from '../dom.js';
import { t, date } from '../i18n.js';
import { button, toggle, choices, group, row, field, confirm, sheet, empty } from '../ui.js';
import { pageFrame, live, changeSetting, problemLine, say, isServerPath } from './server-common.js';

const INTERVALS = [0, 6, 12, 24, 72, 168];

export function intervalWords(hours) {
  switch (hours) {
    case 0:
      return t('Only by hand');
    case 24:
      return t('Every day');
    case 72:
      return t('Every 3 days');
    case 168:
      return t('Every week');
    default:
      return t('Every %lld hours', hours);
  }
}

/** Whether text can be an address to ban: IPv4 or IPv6, without a port. The server checks it again. */
export function isAddress(text) {
  const value = String(text ?? '').trim();
  if (/^(\d{1,3}\.){3}\d{1,3}$/.test(value)) return value.split('.').every((part) => Number(part) <= 255);
  // IPv6 has at least two colons, which also tells it from IPv4 with a port.
  return (value.match(/:/g) ?? []).length >= 2 && /^[0-9a-fA-F:.]+$/.test(value) && value.length <= 45;
}

/** A peer's address without its port, as a ban takes it: "[2001:db8::1]:6881" is "2001:db8::1". */
export function hostOf(address) {
  const text = String(address ?? '');
  const bracketed = /^\[([^\]]+)\](?::\d+)?$/.exec(text);
  if (bracketed) return bracketed[1];
  // An IPv6 address without brackets has no port.
  if ((text.match(/:/g) ?? []).length > 1) return text;
  return text.replace(/:\d+$/, '');
}

export function mount(app, container) {
  const body = pageFrame(app, container, t('Bans and Blocklists'));
  let bans = null;
  let failure = null;
  let revision = null;

  function ask() {
    app.ask('ban.list').then((answer) => {
      bans = Array.isArray(answer?.bans) ? answer.bans.slice(0, 2000) : [];
      failure = null;
      view.refresh();
    }, (error) => {
      failure = app.errorText(error);
      view.refresh();
    });
  }

  function banLines() {
    if (failure) return [h('p', { class: 'line field-problem', text: failure })];
    if (!bans) return [h('p', { class: 'line quiet', text: t('Loading…') })];
    if (!bans.length) return [empty('shield', t('No Bans'), t('Addresses you ban, and those banned for what they did, appear here.'))];
    return bans.slice(0, 500).map((ban) => {
      const nameId = uid('ban');
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title mono', id: nameId, text: ban.address ?? '' }),
          h('p', { class: 'line-sub', text: [ban.reasonText, ban.started ? t('Since %@', date(ban.started)) : null, ban.ends ? t('Until %@', date(ban.ends)) : t('For good'), ban.context, ban.isShared ? t('An address that many people share') : null].filter(Boolean).join(' · ') })),
        app.can('ban.lift') ? h('div', { class: 'line-actions' }, button(t('Lift'), { attrs: { 'aria-describedby': nameId }, onClick: async () => {
          const result = await app.act('ban.lift', { host: ban.address });
          if (result.ok) ask();
        } })) : null);
    });
  }

  function banTools() {
    return h('div', { class: 'tools' },
      app.can('ban.add') ? button(t('Ban an Address…'), { icon: 'plus', onClick: () => banAddress(app, ask) }) : null,
      app.can('ban.liftAll') && bans?.length ? button(t('Lift All'), { icon: 'trash', onClick: async () => {
        if (!(await confirm({ title: t('Lift All'), message: t('Every address that’s banned now may connect again.'), yes: t('Lift All'), destructive: true }))) return;
        const result = await app.act('ban.liftAll');
        if (result.ok) ask();
      } }) : null);
  }

  function lists(settings, status) {
    const canChange = app.can('settings.set');
    const states = new Map((status?.lists ?? []).map((list) => [list.id, list]));
    const lines = (settings.lists ?? []).map((list) => {
      const nameId = uid('list');
      const now = states.get(list.id) ?? {};
      const facts = [
        now.isUpdating ? t('Loading…') : null, Number.isFinite(now.entries) ? t('Entries: %lld', now.entries) : null, now.updated ? t('Loaded %@', date(now.updated)) : null,
        list.url ? list.url : t('From a file'),
      ].filter(Boolean).join(' · ');
      const use = app.can('blocklist.setEnabled') ? toggle(t('Use It'), list.isEnabled !== false, (on) => app.act('blocklist.setEnabled', { id: list.id, on })) : null;
      use?.querySelector('input')?.setAttribute('aria-describedby', nameId);
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: nameId, text: list.name || list.url || '' }),
          h('p', { class: 'line-sub', text: facts }),
          now.problem ? h('p', { class: 'line-sub field-problem', text: now.problem }) : null,
          use),
        app.can('blocklist.remove') ? h('div', { class: 'line-actions' }, button(t('Remove'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: async () => {
          if (await confirm({ title: t('Remove'), message: list.name || list.url || '', yes: t('Remove'), destructive: true })) app.act('blocklist.remove', { id: list.id });
        } })) : null);
    });
    const interval = choices(INTERVALS.map((hours) => ({ value: String(hours), label: intervalWords(hours) })), String(settings.updateHours ?? 24), (value) => {
      changeSetting(app, 'blocklists', (rules) => { rules.updateHours = Number(value); });
    }, { label: t('Load again'), disabled: !canChange });
    interval.classList.add('row-control');
    return [
      group(t('Blocklists'),
        status ? row(t('Ranges kept away: %lld', (status.ipv4Ranges ?? 0) + (status.ipv6Ranges ?? 0)), status.isPreparing ? t('Getting the lists ready…') : '') : null,
        status?.waitsForWiFi ? h('p', { class: 'line-sub', text: t('Waits for Wi-Fi or a wired network') }) : null,
        ...(lines.length ? lines : [h('p', { class: 'line quiet', text: t('No blocklists yet.') })]),
        h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Load again') }), interval),
        toggle(t('Also for trackers and web seeds'), Boolean(settings.appliesToServers), (on) => changeSetting(app, 'blocklists', (rules) => { rules.appliesToServers = on; }), { disabled: !canChange }),
        toggle(t('Ban clients that only take'), Boolean(settings.bansTakers), (on) => changeSetting(app, 'blocklists', (rules) => { rules.bansTakers = on; }), { disabled: !canChange }),
        h('p', { class: 'field-hint', text: t('A blocklist keeps away addresses that someone collected, such as those of companies that watch swarms. It doesn’t make you anonymous: whoever watches can use addresses no list knows, and still sees yours. Lists load the way you chose for the web, and never apply to your home network.') })),
      h('div', { class: 'tools' },
        app.can('blocklist.add') ? button(t('Add from the Web…'), { icon: 'globe', onClick: () => addList(app, false) }) : null,
        app.can('blocklist.import') ? button(t('Import File…'), { icon: 'file', onClick: () => addList(app, true) }) : null,
        app.can('blocklist.update') && settings.lists?.length ? button(t('Load Now'), { icon: 'refresh', onClick: () => app.act('blocklist.update', {}) }) : null),
    ];
  }

  function draw() {
    const settings = app.store.value('settings');
    const status = app.store.value('update')?.statistics?.blocklist;
    // The bans changed on the server, by hand or for what a peer did.
    if (status && status.bansRevision !== revision) {
      revision = status.bansRevision;
      ask();
    }
    return [
      group(t('Bans'), ...banLines(), h('p', { class: 'field-hint', text: t('Bans hold for every transfer, also after Swirl starts again. Peers that send wrong data are banned automatically, for a day at first and longer each time it happens again, but an address that many people share is only banned for an hour. With the rule on, peers are also banned for what they do, not for the name they give: for taking a lot and giving nothing back, and for lying about what they have.') })),
      banTools(),
      settings?.blocklists ? lists(settings.blocklists, status) : null,
    ];
  }

  // Of the statistics, which change every second, only the lists' state and the bans' revision are shown here.
  const view = live(app, body, ['settings', 'update'], draw, { update: (value) => JSON.stringify(value?.statistics?.blocklist ?? null) });
  if (revision === null) ask();
  return { unmount: () => view.stop() };
}

function banAddress(app, done) {
  const input = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: '203.0.113.7', maxLength: 64 });
  let forADay = true;
  const problem = problemLine();
  const view = sheet({
    title: t('Ban an Address'),
    content: h('div', { class: 'form' }, field(t('Address'), input), toggle(t('Ban for a Day'), true, (on) => { forADay = on; }, { hint: t('Otherwise it’s banned for good, until it’s lifted.') }), problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Ban'), { kind: 'destructive', onClick: async () => {
        const host = input.value.trim();
        if (!isAddress(host)) return say(problem, t('Missing or wrong value: %@', t('Address')));
        const result = await app.act('ban.add', { host, forADay });
        if (!result.ok) return;
        view.close();
        done();
      } }),
    ],
  });
}

/** A list from an address on the web, or from a file on the server, which the engine keeps a copy of. */
function addList(app, fromFile) {
  const source = h('input', { type: fromFile ? 'text' : 'url', spellcheck: false, autocomplete: 'off', placeholder: fromFile ? '/srv/lists/level1.p2p.gz' : 'https://…' });
  const name = h('input', { type: 'text', maxLength: 200, autocomplete: 'off', placeholder: t('Optional') });
  const problem = problemLine();
  const view = sheet({
    title: t('Add a Blocklist'),
    content: h('div', { class: 'form' },
      field(fromFile ? t('File on the server') : t('Address'), source, t('Lists in the P2P, DAT or CIDR form, as text or packed with gzip, xz or ZIP.')),
      field(t('Name'), name),
      problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Add'), { kind: 'prominent', onClick: async () => {
        const text = source.value.trim();
        if (fromFile ? !isServerPath(text) : !/^https?:\/\/\S+$/i.test(text)) return say(problem, fromFile ? t('A folder on the server starts with “/”.') : t('That isn’t a web address.'));
        const args = fromFile ? { path: text } : { url: text };
        if (name.value.trim()) args.name = name.value.trim();
        const result = await app.act(fromFile ? 'blocklist.import' : 'blocklist.add', args);
        if (!result.ok) return;
        view.close();
        if (fromFile && Number.isFinite(result.value?.entries)) app.toast(t('Entries: %lld', result.value.entries), { kind: 'success' });
      } }),
    ],
  });
}


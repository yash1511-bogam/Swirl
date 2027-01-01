// Settings that are safe to change from afar, for devices that manage (the others see them); the page's own choices; the
// paired devices and their rights for managers; and, plainly, what can't be done from a browser.

import { h, icon, setText, uid } from '../dom.js';
import { t, N, LANGUAGES, language, relative, date } from '../i18n.js';
import { choice, choose } from '../keep.js';
import { button, toggle, choices, group, row, field, confirm, sheet, notHere, segmented, keepFocus } from '../ui.js';
import { qrElement } from '../qr.js';
import { RIGHTS } from '../signin.js';
import { serverGroup } from './server.js';

const SECTIONS = [
  {
    title: N('Bandwidth'),
    items: [
      { key: 'downloadLimitEnabled', label: N('Limit download speed'), kind: 'flag' },
      { key: 'downloadLimit', label: N('Download Limit'), kind: 'number', unit: N('KB/s'), min: 0, when: 'downloadLimitEnabled' },
      { key: 'uploadLimitEnabled', label: N('Limit upload speed'), kind: 'flag' },
      { key: 'uploadLimit', label: N('Upload Limit'), kind: 'number', unit: N('KB/s'), min: 0, when: 'uploadLimitEnabled' },
      { key: 'alternativeSpeedsEnabled', label: N('Alternative Speeds'), kind: 'flag' },
      { key: 'alternativeDownloadLimit', label: N('Download Limit'), kind: 'number', unit: N('KB/s'), min: 0, when: 'alternativeSpeedsEnabled' },
      { key: 'alternativeUploadLimit', label: N('Upload Limit'), kind: 'number', unit: N('KB/s'), min: 0, when: 'alternativeSpeedsEnabled' },
      { key: 'findsUploadSpeed', label: N('Find the best upload speed'), kind: 'flag' },
    ],
  },
  {
    title: N('Queue'),
    items: [
      { key: 'maxActiveDownloads', label: N('Active downloads'), kind: 'number', min: 1, max: 50 },
      { key: 'maxActiveSeeds', label: N('Active seeds'), kind: 'number', min: 1, max: 100 },
      { key: 'maxActiveTorrents', label: N('Active transfers'), kind: 'number', min: 1, max: 150 },
    ],
  },
  {
    title: N('Seeding Goals'),
    items: [
      { key: 'ratioLimitEnabled', label: N('Stop seeding at ratio'), kind: 'flag' },
      { key: 'ratioLimit', label: N('Ratio'), kind: 'decimal', min: 0, when: 'ratioLimitEnabled' },
      { key: 'seedTimeLimitEnabled', label: N('Stop seeding after a time'), kind: 'flag' },
      { key: 'seedTimeLimitMinutes', label: N('Minutes'), kind: 'number', min: 0, when: 'seedTimeLimitEnabled' },
      { key: 'superSeedsAutomatically', label: N('Super Seeding'), kind: 'flag' },
    ],
  },
  {
    title: N('Connections'),
    items: [
      { key: 'maxConnections', label: N('Maximum connections'), kind: 'number', min: 1, max: 10000 },
      { key: 'maxConnectionsPerTorrent', label: N('Per transfer'), kind: 'number', min: 1, max: 10000 },
      { key: 'uploadSlots', label: N('Upload slots per transfer'), kind: 'number', min: 1, max: 1000 },
      { key: 'uploadSlotsAutomatic', label: N('Automatic upload slots'), kind: 'flag' },
      { key: 'encryption', label: N('Peer encryption'), kind: 'choice', options: [{ value: 'prefer', label: N('Prefer Encrypted') }, { value: 'require', label: N('Require Encryption') }, { value: 'disabled', label: N('Allow Unencrypted Only') }] },
      { key: 'peerTransport', label: N('Peer Connections'), kind: 'choice', options: [{ value: 'tcpAndUTP', label: N('TCP and uTP') }, { value: 'preferUTP', label: N('Prefer uTP') }, { value: 'onlyTCP', label: N('Only TCP') }] },
      { key: 'dhtEnabled', label: N('DHT'), kind: 'flag' },
      { key: 'pexEnabled', label: N('Peer Exchange (PEX)'), kind: 'flag' },
      { key: 'lpdEnabled', label: N('Local Peer Discovery'), kind: 'flag' },
      { key: 'portMapping', label: N('Port Forwarding'), kind: 'flag' },
    ],
  },
  {
    title: N('Downloads'),
    items: [
      { key: 'downloadFolderPath', label: N('Download Location'), kind: 'text', hint: N('A folder on the server that other devices may use.') },
      { key: 'regularChecks', label: N('Regular Checks'), kind: 'flag' },
      { key: 'regularCheckDays', label: N('How often'), kind: 'choice', number: true, options: [{ value: '7', label: N('Every week') }, { value: '30', label: N('Every month') }, { value: '90', label: N('Every three months') }], when: 'regularChecks' },
    ],
  },
];

const NOT_FROM_AFAR = [
  N('Feed logins need passwords and sign-ins, so they’re set up on the server or in Swirl’s apps.'),
  N('Categories with their rules and the extra trackers are changed on the server or in Swirl’s apps.'),
  N('Creating torrents and uploading files need files on the server, so that’s done there.'),
  N('This page tells about finished transfers only while it’s open.'),
];

export function mount(app, container) {
  const canSet = app.can('settings.set');
  const body = h('div');
  container.replaceChildren(h('div', { class: 'screen-head' }, h('h1', { text: t('Settings') })), body);
  const pending = new Map();
  // Controls whose use depends on a switch, by that switch's key.
  const dependents = new Map();

  const send = (key, value) => app.act('settings.set', { [key]: value }, { topic: 'settings', apply: (state) => ({ ...state, [key]: value }) });

  function set(key, value) {
    clearTimeout(pending.get(key)?.timer);
    pending.set(key, { value, timer: setTimeout(() => {
      pending.delete(key);
      send(key, value);
    }, 350) });
    for (const control of dependents.get(key) ?? []) control.disabled = !canSet || !value;
  }

  function control(item, settings) {
    const value = settings[item.key];
    const disabled = !canSet || (item.when && !settings[item.when]);
    const depends = (element) => {
      if (item.when) {
        if (!dependents.has(item.when)) dependents.set(item.when, []);
        dependents.get(item.when).push(element);
      }
      return element;
    };
    switch (item.kind) {
      case 'flag':
        return toggle(t(item.label), Boolean(value), (on) => set(item.key, on), { disabled: !canSet });
      case 'choice': {
        const select = depends(choices(item.options.map((option) => ({ value: option.value, label: t(option.label) })), String(value ?? ''), (chosen) => set(item.key, item.number ? Number(chosen) : chosen), { label: t(item.label), disabled }));
        select.classList.add('row-control');
        return h('div', { class: 'row' }, h('span', { class: 'row-label', text: t(item.label) }), select);
      }
      case 'text': {
        const input = depends(h('input', { type: 'text', value: value ?? '', disabled, spellcheck: false }));
        const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
        input.addEventListener('change', () => {
          const text = input.value.trim();
          if (!text.startsWith('/')) {
            setText(problem, t('A folder on the server starts with “/”.'));
            return;
          }
          setText(problem, '');
          set(item.key, text);
        });
        return h('div', { class: 'field' }, field(t(item.label), input, item.hint ? t(item.hint) : null), problem);
      }
      default: {
        const input = depends(h('input', { type: 'number', value: value ?? '', min: item.min, max: item.max, step: item.kind === 'decimal' ? 0.1 : 1, inputMode: item.kind === 'decimal' ? 'decimal' : 'numeric', disabled }));
        input.addEventListener('change', () => {
          // An emptied field keeps the value it had rather than becoming 0.
          if (input.value.trim() === '') {
            input.value = String(app.store.value('settings')?.[item.key] ?? value ?? '');
            return;
          }
          let number = Number(input.value);
          if (!Number.isFinite(number)) return;
          if (item.min !== undefined) number = Math.max(item.min, number);
          if (item.max !== undefined) number = Math.min(item.max, number);
          if (item.kind !== 'decimal') number = Math.round(number);
          input.value = String(number);
          set(item.key, number);
        });
        input.setAttribute('aria-label', item.unit ? `${t(item.label)} (${t(item.unit)})` : t(item.label));
        return h('div', { class: 'row' }, h('span', { class: 'row-label', text: item.unit ? `${t(item.label)} (${t(item.unit)})` : t(item.label) }), input);
      }
    }
  }

  function serverSettings() {
    const settings = app.store.value('settings');
    if (!settings) return [h('p', { class: 'quiet', text: t('Loading…') })];
    return [
      canSet ? null : notHere(t('Settings are changed by devices that manage.')),
      // A server that doesn't have a section's settings, such as an older one, shows no empty group for it.
      ...SECTIONS.map((section) => {
        const items = section.items.filter((item) => item.key in settings);
        return items.length ? group(t(section.title), ...items.map((item) => control(item, settings))) : null;
      }),
    ];
  }

  function pageSettings() {
    const look = choice('appearance', 'system');
    const languages = choices(LANGUAGES.map((item) => ({ value: item.code, label: item.name })), language(), (code) => {
      choose('language', code);
      location.reload();
    }, { label: t('Language') });
    // Each language's name is in that language, and screen readers say it so.
    for (const option of languages.options) option.lang = option.value;
    return group(t('This Page'),
      h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Language') }), languages),
      h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Appearance') }),
        segmented(t('Appearance'), [{ value: 'system', label: t('System') }, { value: 'light', label: t('Light') }, { value: 'dark', label: t('Dark') }], look, (value) => {
          choose('appearance', value);
          if (value === 'system') delete document.documentElement.dataset.look;
          else document.documentElement.dataset.look = value;
        })));
  }

  async function devices() {
    if (!app.can('remote.devices')) return null;
    let list;
    try {
      list = await app.ask('remote.devices');
    } catch (error) {
      return group(t('Devices'), h('p', { class: 'line field-problem', text: app.errorText(error) }));
    }
    const rights = Object.entries(RIGHTS).map(([value, right]) => ({ value, label: t(right.name) }));
    const rows = (Array.isArray(list) ? list : []).map((device) => {
      const tools = [];
      // Every device's Remove has the same words, so each says which device it's for.
      const nameId = uid('device');
      if (app.can('remote.setRights')) {
        tools.push(choices(rights, device.rights, async (value) => {
          if (device.isThis && value !== 'manage' && !(await confirm({ title: t('Change This Browser’s Rights?'), message: t('This browser won’t be able to manage devices afterwards.'), yes: t('Change'), destructive: true }))) {
            draw();
            return;
          }
          const result = await app.act('remote.setRights', { id: device.id, rights: value }, { success: t('Changed') });
          if (!result.ok) draw();
        }, { label: t('Rights of “%@”', device.name) }));
      }
      if (app.can('remote.removeDevice') && !device.isThis) {
        tools.push(button(t('Remove'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: async () => {
          if (!(await confirm({ title: t('Remove “%@”?', device.name), message: t('It can’t control this server any more until it’s paired again.'), yes: t('Remove'), destructive: true }))) return;
          const result = await app.act('remote.removeDevice', { id: device.id }, { success: t('Removed') });
          if (result.ok) draw();
        } }));
      }
      return h('div', { class: 'line' }, icon(device.system === 'web' ? 'globe' : 'devices'),
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: nameId, text: device.isThis ? t('%@ (this browser)', device.name) : device.name }),
          h('p', { class: 'line-sub', text: [device.system, device.app, device.isConnected ? t('Connected') : device.lastUsed ? t('Last used %@', relative(device.lastUsed)) : null, device.paired ? t('Paired %@', date(device.paired, false)) : null].filter(Boolean).join(' · ') })),
        h('div', { class: 'line-actions' }, ...tools));
    });
    const invite = app.can('remote.invite') ? button(t('Invite a Browser…'), { icon: 'plus', onClick: () => inviteBrowser(app) }) : null;
    return h('div', {}, group(t('Devices'), ...rows), invite ? h('div', { class: 'tools' }, invite) : null);
  }

  function thisBrowser() {
    return group(t('This Browser'),
      row(t('Signed in as %@', app.session.device.name ?? ''), t(RIGHTS[app.rights]?.name ?? 'Look')),
      h('div', { class: 'line' }, h('div', { class: 'line-actions' },
        button(t('Sign Out'), { icon: 'signOut', onClick: () => app.signOut(false) }),
        button(t('Sign Out Everywhere'), { onClick: async () => {
          if (await confirm({ title: t('Sign Out Everywhere?'), message: t('Every browser that signed in with this sign-in has to sign in again.'), yes: t('Sign Out'), destructive: true })) app.signOut(true);
        } }),
        app.can('remote.leave') ? button(t('Remove This Browser…'), { icon: 'trash', kind: 'plain', onClick: async () => {
          if (!(await confirm({ title: t('Remove This Browser?'), message: t('Its passkey and password stop working. It needs a new invitation to sign in again.'), yes: t('Remove'), destructive: true }))) return;
          const result = await app.act('remote.leave');
          // The server ends this browser's connection with "removed", which signs it out; this is for when that doesn't come.
          if (result.ok) setTimeout(() => app.ended('removed'), 3_000);
        } }) : null)));
  }

  let drawing = 0;
  // The devices as they were last asked about stay while they're asked again, so the screen doesn't jump under the reader.
  let shownDevices = null;
  async function draw() {
    const run = ++drawing;
    const layout = () => {
      dependents.clear();
      keepFocus(body, () => body.replaceChildren(...[...serverSettings(), serverGroup(app), pageSettings(), shownDevices, thisBrowser(), group(t('Not from Afar'), ...NOT_FROM_AFAR.map((text) => h('div', { class: 'line' }, icon('lock'), h('p', { class: 'line-main', text: t(text) }))))].filter(Boolean)));
    };
    layout();
    const deviceGroup = await devices();
    if (run !== drawing) return;
    shownDevices = deviceGroup;
    layout();
  }

  // Values change while the person types; a field being edited isn't drawn again under their fingers.
  const unsubscribe = app.store.subscribe('settings', () => {
    if (body.contains(document.activeElement) && document.activeElement.matches('input, select')) return;
    draw();
  });
  draw();
  return {
    unmount() {
      unsubscribe();
      // A change made just before leaving the screen is still sent.
      for (const [key, { value, timer }] of pending) {
        clearTimeout(timer);
        send(key, value);
      }
      pending.clear();
    },
  };
}

/** An invitation for another browser: a link and a code that work once and for five minutes, with the rights chosen. */
async function inviteBrowser(app) {
  let rights = 'control';
  const result = h('div', { class: 'form', attrs: { 'aria-live': 'polite' } });
  const make = button(t('Make Link'), { kind: 'prominent', onClick: async () => {
    make.disabled = true;
    const answer = await app.act('remote.invite', { rights });
    make.disabled = false;
    if (!answer.ok) return;
    const { link, code, expires } = answer.value ?? {};
    const qr = link ? qrElement(link, t('QR code for the invitation')) : null;
    result.replaceChildren(
      qr,
      link ? h('p', { class: 'secret', text: link }) : null,
      code ? h('div', { class: 'field' }, h('p', { class: 'field-label', text: t('Invitation Code') }), h('p', { class: 'secret code-input', text: String(code).replace(/^(\d{4})(\d{4})$/, '$1 $2') })) : null,
      expires ? h('p', { class: 'field-hint', text: t('Works once, until %@.', date(expires)) }) : null,
      link && navigator.clipboard ? button(t('Copy Link'), { icon: 'copy', onClick: () => navigator.clipboard.writeText(link).then(() => app.toast(t('Copied')), () => app.toast(t('Something went wrong'), { kind: 'error' })) }) : null,
    );
  } });
  sheet({
    title: t('Invite a Browser'),
    content: [
      h('p', { class: 'sheet-message', text: t('The browser that opens the link, or types the code, sets up a passkey or a password with a code.') }),
      field(t('Rights'), choices(Object.entries(RIGHTS).map(([value, right]) => ({ value, label: `${t(right.name)}: ${t(right.about)}` })), rights, (value) => { rights = value; }, { label: t('Rights') })),
      make,
      result,
    ],
  });
}

// A server's route: which way each kind of its traffic goes, its VPN, its proxy with a password that's only ever sent and
// never shown, the exceptions, and the Test. The state `route` says what each kind does now; the setting `route` (RouteRules)
// is what was chosen. Choices of a way go by settings.set, the proxy by route.setProxy, one network by route.useInterface.

import { h, uid, setText } from '../dom.js';
import { t, N } from '../i18n.js';
import { button, choices, group, row, field, confirm, sheet } from '../ui.js';
import { pageFrame, live, changeSetting, onlyManagers, problemLine, say } from './server-common.js';

const WAYS = [
  { value: 'direct', label: N('Direct') },
  { value: 'vpn', label: N('Only through the VPN') },
  { value: 'interface', label: N('Only through one network') },
  { value: 'proxy', label: N('Through the proxy') },
  { value: 'off', label: N('Off') },
];
const PROXY_KINDS = [
  { value: 'socks5', label: 'SOCKS5' },
  { value: 'http', label: 'HTTP' },
  { value: 'https', label: 'HTTPS' },
];

/** A way in the person's words. The engine's words are looked up here, since the page names them itself. */
export function wayWords(choice) {
  switch (choice?.type) {
    case 'direct':
      return t('Direct');
    case 'vpn':
      return t('Only through the VPN');
    case 'interface':
      return choice.interface?.name ? t('Only through “%@”', choice.interface.name) : t('Only through one network');
    case 'proxy':
      return t('Through the proxy');
    case 'off':
      return t('Off');
    default:
      return '';
  }
}

/** An exception as people type it: a name, `*.home.arpa`, a network, or the local network. */
export function exceptionWords(exception) {
  switch (exception?.type) {
    case 'host':
    case 'network':
      return String(exception.value ?? '');
    case 'domain':
      return `*.${exception.value ?? ''}`;
    case 'localNetwork':
      return t('Devices on my local network');
    default:
      return '';
  }
}

/** The proxy as the form sends it to `route.setProxy`: never with its password, which goes beside it, and only once typed. */
export function proxyArguments(form, existing) {
  const proxy = {
    id: existing?.id ?? crypto.randomUUID(), kind: form.kind, host: form.host.trim(), port: Number(form.port), username: form.username.trim(),
    network: form.network === 'vpn' ? { type: 'vpn' } : form.network === 'keep' && existing?.network ? existing.network : { type: 'automatic' },
  };
  const result = { proxy };
  if (form.password) result.password = form.password;
  return result;
}

/** What's wrong with the proxy's form, or null. */
export function proxyProblem(form) {
  if (!form.host.trim() || /\s/.test(form.host.trim())) return t('Missing or wrong value: %@', t('Address'));
  const port = Number(form.port);
  if (!Number.isInteger(port) || port < 1 || port > 65_535) return t('Missing or wrong value: %@', t('Port'));
  if (form.kind !== 'socks5' && form.username.includes(':')) return t('Missing or wrong value: %@', t('Name'));
  if (form.password && !form.username.trim()) return t('Missing or wrong value: %@', t('Name'));
  return null;
}

/**
 * The emergency (`route.emergency`, such as a VPN that's gone) in its banner, inside a region with `role="alert"` that stays while
 * the page draws again: screen readers hear it when it comes and when its words change, never again with the same words.
 */
export function showEmergency(region, banner, text) {
  const words = typeof text === 'string' ? text.trim() : '';
  if (!words) {
    banner.remove();
    setText(banner, '');
    return;
  }
  setText(banner, words);
  if (banner.parentNode !== region) region.append(banner);
}

export function mount(app, container) {
  const frame = pageFrame(app, container, t('Route'));
  // The emergency is said by a region that the page never draws again, above what it does (showEmergency).
  const region = h('div', { attrs: { role: 'alert' } });
  const banner = h('p', { class: 'banner', dataset: { kind: 'warning' } });
  const body = h('div');
  frame.append(region, body);
  const canSet = app.can('settings.set');

  const setEverything = (value, state) => {
    if (value === 'interface') {
      const first = state.interfaces?.[0];
      if (first && app.can('route.useInterface')) app.act('route.useInterface', { name: first.name });
      return;
    }
    changeSetting(app, 'route', (rules) => { rules.everything = { type: value }; });
  };

  function now(state) {
    return [
      state.waiting ? h('p', { class: 'banner', dataset: { kind: 'warning' }, text: state.waiting }) : null,
      group(t('Now'), ...(state.lines ?? []).map((line) => {
        const item = row(line.name ?? '', line.summary ?? '');
        if (line.isWaiting || line.isOff) item.querySelector('.row-value').dataset.kind = 'warning';
        return item;
      }), h('p', { class: 'field-hint', text: t('Swirl’s traffic only goes the way you choose here. While that way isn’t there, such as the VPN, everything waits for it and never goes another way.') })),
    ];
  }

  function everything(state, rules) {
    const current = rules.everything?.type ?? 'direct';
    const ways = WAYS.filter((way) => way.value !== 'interface' || state.interfaces?.length || current === 'interface');
    const select = choices(ways.map((way) => ({ value: way.value, label: way.value === current ? wayWords(rules.everything) || t(way.label) : t(way.label) })), current, (value) => setEverything(value, state), {
      label: t('Everything goes'), disabled: !canSet,
    });
    select.classList.add('row-control');
    const rows = [h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Everything goes') }), select)];
    if (current === 'interface' && state.interfaces?.length && app.can('route.useInterface')) {
      const picked = rules.everything?.interface?.name ?? '';
      const options = state.interfaces.map((item) => ({ value: item.name, label: item.title || item.name }));
      if (picked && !options.some((option) => option.value === picked)) options.push({ value: picked, label: t('%@, not connected', picked) });
      const network = choices(options, picked, (name) => app.act('route.useInterface', { name }), { label: t('Network') });
      network.classList.add('row-control');
      rows.push(h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Network') }), network));
    }
    return group(t('Route'), ...rows);
  }

  function kinds(state, rules) {
    if (!state.groups?.length) return null;
    const lines = [];
    for (const each of state.groups) {
      for (const kind of each.kinds ?? []) {
        const own = rules.kinds?.[kind.id];
        const options = [{ value: '', label: t('Like everything') }, ...['direct', 'vpn', 'proxy', 'off'].map((value) => ({ value, label: wayWords({ type: value }) }))];
        if (own?.type === 'interface') options.push({ value: 'interface', label: wayWords(own) });
        const select = choices(options, own?.type ?? '', (value) => changeSetting(app, 'route', (changed) => {
          changed.kinds ??= {};
          if (!value) delete changed.kinds[kind.id];
          else if (value !== 'interface') changed.kinds[kind.id] = { type: value };
        }), { label: `${each.name}: ${kind.name}`, disabled: !canSet });
        select.classList.add('row-control');
        lines.push(h('div', { class: 'row' }, h('span', { class: 'row-label', text: `${each.name}: ${kind.name}` }), select));
      }
    }
    return group(t('Each kind of traffic'), ...lines, state.outsideVPN?.length ? h('p', { class: 'field-hint', text: t('Outside the VPN: %@', state.outsideVPN.join(', ')) }) : null);
  }

  function vpn(state, rules) {
    const found = state.vpn ? state.vpn.title || state.vpn.name : state.vpnProblem;
    const items = [row(t('VPN'), found ?? '')];
    if (app.can('route.pickVPN') && (state.candidates?.length || rules.vpn)) {
      const picked = rules.vpn?.name ?? '';
      const options = [{ value: '', label: t('Find it automatically') }, ...(state.candidates ?? []).map((item) => ({ value: item.name, label: item.title || item.name }))];
      if (picked && !options.some((option) => option.value === picked)) options.push({ value: picked, label: t('%@, not connected', picked) });
      const select = choices(options, picked, (name) => app.act('route.pickVPN', name ? { name } : {}), { label: t('Which one is the VPN') });
      select.classList.add('row-control');
      items.push(h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Which one is the VPN') }), select));
    }
    return group(t('VPN'), ...items);
  }

  function proxy(state, rules) {
    const server = rules.proxy;
    const login = !server?.username ? null : state.savedLogin ? t('%@, password saved', server.username) : t('%@, no password', server.username);
    const items = [
      row(t('Proxy'), server ? `${PROXY_KINDS.find((kind) => kind.value === server.kind)?.label ?? server.kind} ${server.host}:${server.port}` : t('None')),
      login ? row(t('Sign-in'), login) : null,
      server ? row(t('Reach the proxy'), server.network?.type === 'vpn' ? t('Only through the VPN') : server.network?.type === 'interface' ? t('Only through “%@”', server.network.interface?.name ?? '') : t('Automatically')) : null,
      state.loginUnreadable ? h('p', { class: 'line field-problem', text: t('The saved password can’t be opened on the server. Enter it again.') }) : null,
      ...(state.proxyProblems ?? []).map((problem) => h('p', { class: 'line field-problem', text: problem })),
    ];
    const tools = app.can('route.setProxy')
      ? h('div', { class: 'tools' },
          button(server ? t('Edit…') : t('Set Up…'), { icon: server ? 'pencil' : 'plus', onClick: () => editProxy(app, server, state) }),
          server ? button(t('Remove Proxy'), { icon: 'trash', onClick: async () => {
            if (!(await confirm({ title: t('Remove Proxy'), message: t('What goes through the proxy is off until you choose another way.'), yes: t('Remove'), destructive: true }))) return;
            app.act('route.setProxy', {}, { success: t('Removed') });
          } }) : null)
      : null;
    return [group(t('Proxy'), ...items, h('p', { class: 'field-hint', text: t('A proxy hides your address from peers and trackers, but not from the proxy itself, and it doesn’t make you anonymous. Swirl never goes around it: what can’t go through it is off.') })), tools];
  }

  function exceptions(rules) {
    const list = rules.exceptions ?? [];
    const lines = list.map((exception, index) => {
      const nameId = uid('exception');
      return h('div', { class: 'line' }, h('p', { class: 'line-main line-title mono', id: nameId, text: exceptionWords(exception) }),
        canSet ? h('div', { class: 'line-actions' }, button(t('Remove'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: () => changeSetting(app, 'route', (changed) => {
          changed.exceptions = (changed.exceptions ?? []).filter((_, other) => other !== index);
        }) })) : null);
    });
    let adding = null;
    if (app.can('route.addException')) {
      const input = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: 'nas.local, 192.168.1.0/24', maxLength: 255 });
      const problem = problemLine();
      adding = h('form', { class: 'form', on: { submit: async (event) => {
        event.preventDefault();
        const text = input.value.trim();
        if (!text) return;
        say(problem, '');
        const result = await app.act('route.addException', { text });
        if (result.ok) input.value = '';
        else say(problem, app.errorText(result.error));
      } } }, field(t('Add an exception'), input), h('div', { class: 'tools' }, button(t('Add'), { icon: 'plus', onClick: () => (adding.requestSubmit ? adding.requestSubmit() : adding.querySelector('[type=submit]')?.click()) })), problem,
      h('button', { type: 'submit', hidden: true }));
      // The page says what's wrong in its own words.
      adding.noValidate = true;
    }
    return group(t('Exceptions'), ...lines, adding, h('p', { class: 'field-hint', text: t('These always go directly, also while everything else takes the VPN or the proxy, unless their kind is off. Swirl compares names as they’re written and doesn’t look them up to find out.') }));
  }

  function test(state) {
    const report = state.report;
    const items = report
      ? [
          report.address ? row(t('Address others see'), report.address) : null,
          Number.isFinite(report.delay) ? row(t('Delay'), `${Math.round(report.delay)} ms`) : null,
          report.udp ? row(t('UDP'), report.udp) : null,
          report.problem ? h('p', { class: 'line field-problem', text: report.problem }) : null,
        ]
      : [];
    const tools = h('div', { class: 'tools' },
      state.isTesting
        ? app.can('route.stopTest') ? button(t('Stop'), { icon: 'stop', onClick: () => app.act('route.stopTest') }) : null
        : app.can('route.test') ? button(t('Test the way'), { icon: 'refresh', onClick: () => app.act('route.test') }) : null);
    return group(t('Test'), state.isTesting ? h('p', { class: 'line quiet', attrs: { role: 'status' }, text: t('Checking…') }) : null, ...items, tools,
      h('p', { class: 'field-hint', text: t('The Test asks two servers outside Swirl, icanhazip.com and stun.cloudflare.com, where your traffic comes from. It only runs when you ask.') }));
  }

  function draw() {
    const state = app.store.value('route');
    showEmergency(region, banner, state?.emergency);
    const rules = app.store.value('settings')?.route;
    if (!state || !rules) return h('p', { class: 'quiet', text: t('Loading…') });
    return [onlyManagers(app, 'settings.set'), now(state), everything(state, rules), kinds(state, rules), vpn(state, rules), proxy(state, rules), exceptions(rules), test(state)];
  }

  const view = live(app, body, ['route', 'settings'], draw);
  return { unmount: () => view.stop() };
}

/** The proxy's form. Its password field starts empty: a saved one stays unless another is typed, or it's removed here. */
function editProxy(app, existing, state) {
  let kind = existing?.kind ?? 'socks5';
  const kindChoice = choices(PROXY_KINDS, kind, (value) => { kind = value; }, { label: t('Kind') });
  const host = h('input', { type: 'text', value: existing?.host ?? '', spellcheck: false, autocomplete: 'off', maxLength: 253 });
  const port = h('input', { type: 'number', min: 1, max: 65_535, step: 1, value: existing?.port ?? 1080, inputMode: 'numeric' });
  const username = h('input', { type: 'text', value: existing?.username ?? '', spellcheck: false, autocomplete: 'off', maxLength: 255, placeholder: t('Optional') });
  // The browser may offer to keep it, which is the person's own choice; the server never sends it back.
  const password = h('input', { type: 'password', value: '', autocomplete: 'new-password', maxLength: 255, placeholder: state.savedLogin ? t('Saved') : t('Optional') });
  const networks = [{ value: 'automatic', label: t('Automatically') }, { value: 'vpn', label: t('Only through the VPN') }];
  let network = existing?.network?.type === 'vpn' ? 'vpn' : existing?.network?.type === 'interface' ? 'keep' : 'automatic';
  if (network === 'keep') networks.push({ value: 'keep', label: t('Only through “%@”', existing.network.interface?.name ?? '') });
  const reach = choices(networks, network, (value) => { network = value; }, { label: t('Reach the proxy') });
  const problem = problemLine();
  const removePassword = existing && state.savedLogin
    ? button(t('Remove Password'), { icon: 'trash', onClick: async () => {
        const result = await app.act('route.setProxy', { proxy: existing, password: '' }, { success: t('Removed') });
        if (result.ok) view.close();
      } })
    : null;
  const view = sheet({
    title: t('Proxy'),
    content: h('div', { class: 'form' },
      field(t('Kind'), kindChoice),
      h('div', { class: 'inline-fields' }, field(t('Address'), host), field(t('Port'), port)),
      field(t('Name'), username),
      field(t('Password'), password, t('The password is kept in Swirl’s encrypted store on the server, never in the settings, and no device is ever shown it.')),
      removePassword,
      field(t('Reach the proxy'), reach),
      problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Save'), { kind: 'prominent', onClick: async () => {
        const form = { kind, host: host.value, port: port.value, username: username.value, password: password.value, network };
        const mistake = proxyProblem(form);
        if (mistake) {
          say(problem, mistake);
          return;
        }
        const result = await app.act('route.setProxy', proxyArguments(form, existing), { success: t('Saved') });
        // What was typed goes from the page as soon as it was sent.
        password.value = '';
        if (result.ok) view.close();
      } }),
    ],
  });
}


// A server's time plans and conditions: what holds its transfers back now, its plans with an editor, what they do over the
// coming week (queue.timeline), slow transfers, the order of seeding, and the conditions it can tell. All of it is the setting
// `queue` (QueueRules in Docs/MOBILE.md), which devices that manage change whole with settings.set; the others see it.

import { h, uid } from '../dom.js';
import { t, N, bytes, speed, duration, relative, localeCode } from '../i18n.js';
import { button, toggle, choices, group, row, field, confirm, sheet, segmented, notHere } from '../ui.js';
import { pageFrame, live, changeSetting, onlyManagers, problemLine, say, clockTime, timeField, fieldMinutes, weekOrder, dayName } from './server-common.js';

const PATIENCES = [30, 60, 120, 300, 600, 1800, 3600];
const KINDS = [
  { value: 'alternativeSpeeds', label: N('Alternative Limits') },
  { value: 'limits', label: N('Limits of Its Own') },
  { value: 'pause', label: N('Pause') },
];
// About 10 GB/s, as for a transfer's own limits.
const MOST_KB = 10_000_000;
const WEEK = 7 * 86_400;

/** The days of a plan in words: every day, weekdays, the weekend, or their names. */
export function daysWords(days) {
  const set = new Set(days ?? []);
  if (set.size === 7) return t('Every Day');
  if (set.size === 5 && [2, 3, 4, 5, 6].every((day) => set.has(day))) return t('Weekdays');
  if (set.size === 2 && set.has(1) && set.has(7)) return t('Weekend');
  if (!set.size) return t('No days');
  return weekOrder().filter((day) => set.has(day)).map((day) => dayName(day)).join(', ');
}

/** What a plan does, in a few words. */
export function actionWords(action) {
  switch (action?.kind) {
    case 'alternativeSpeeds':
      return t('Alternative Limits');
    case 'limits':
      return [t('Limits of Its Own'), action.download ? `↓ ${speed(action.download)}` : null, action.upload ? `↑ ${speed(action.upload)}` : null].filter(Boolean).join(' ');
    case 'pause':
      return t('Pause');
    default:
      return '';
  }
}

/** A plan's name, or what it does and when for one without a name. */
export function planTitle(plan) {
  const name = String(plan?.name ?? '').trim();
  return name || `${actionWords(plan?.action)} · ${daysWords(plan?.days)}`;
}

/** When a plan applies: its days, from its start to its end, which past midnight is on the next day. */
export function planWhen(plan) {
  const start = plan.start ?? 0, end = plan.end ?? 0;
  const times = start % 1440 === end % 1440 ? t('All day from %@', clockTime(start)) : `${clockTime(start)}–${clockTime(end)}`;
  return `${daysWords(plan.days)}, ${times}`;
}

/** A new plan as the editor starts it: weekday nights, pausing. */
export function newPlan(id) {
  return { id, name: '', isEnabled: true, days: [2, 3, 4, 5, 6], start: 22 * 60, end: 6 * 60, action: { kind: 'pause' }, categories: [] };
}

/** What's wrong with a plan from the editor, in words, or null. */
export function planProblem(plan) {
  if (!plan.days?.length) return t('Choose at least one day.');
  if (plan.action?.kind === 'limits' && !plan.action.download && !plan.action.upload) return t('Choose a limit, or let the plan pause transfers.');
  if (plan.onlySome && !plan.categories?.length) return t('Choose at least one category.');
  return null;
}

/** The spans of `queue.timeline` in which a plan applies, with the plans' names, at most 60. */
export function timelineRows(spans, plans) {
  const names = new Map((plans ?? []).map((plan) => [plan.id, planTitle(plan)]));
  return (Array.isArray(spans) ? spans : [])
    .filter((span) => Array.isArray(span?.active) && span.active.length && Number.isFinite(span.start) && Number.isFinite(span.end) && span.end > span.start)
    .slice(0, 60)
    .map((span) => ({ start: span.start, end: span.end, names: span.active.map((id) => names.get(id) ?? t('A plan that was removed')) }));
}

export function mount(app, container) {
  const body = pageFrame(app, container, t('Time Plans and Conditions'));
  const canSet = app.can('settings.set');
  let timeline = null;
  let asked = '';

  function askTimeline(plans) {
    if (!app.can('queue.timeline')) return;
    // Asked again only when the plans changed, since what they do follows from them and the clock.
    const signature = JSON.stringify(plans ?? []);
    if (signature === asked) return;
    asked = signature;
    const from = Math.floor(Date.now() / 1000);
    app.ask('queue.timeline', { from, to: from + WEEK }).then((answer) => {
      if (signature !== asked) return;
      timeline = { spans: answer?.spans ?? [], failed: null };
      view.refresh();
    }, (error) => {
      timeline = { spans: [], failed: app.errorText(error) };
      view.refresh();
    });
  }

  function now(queue, statistics) {
    const active = (statistics?.activePlans ?? []).map((id) => queue.plans?.find((plan) => plan.id === id)).filter(Boolean).map(planTitle);
    return group(t('Now'),
      row(t('Transfers'), statistics?.waiting?.message ?? t('Nothing holds transfers back now.')),
      row(t('Time Plans'), active.length ? active.join(', ') : t('No plan')),
      statistics?.nextPlanChange ? row(t('Next change'), relative(statistics.nextPlanChange)) : null);
  }

  function planLines(queue, categories) {
    const names = new Map(categories.map((item) => [item.id, item.name]));
    const lines = (queue.plans ?? []).map((plan) => {
      const titleId = uid('plan');
      const only = plan.categories?.length ? t('Only for %@', plan.categories.map((id) => names.get(id) ?? t('A category that was removed')).join(', ')) : t('Every Transfer');
      const use = toggle(t('Use this plan'), plan.isEnabled !== false, (on) => changeSetting(app, 'queue', (rules) => {
        const found = rules.plans.find((item) => item.id === plan.id);
        if (found) found.isEnabled = on;
      }), { disabled: !canSet });
      use.querySelector('input').setAttribute('aria-describedby', titleId);
      const tools = canSet
        ? [
            button(t('Edit…'), { icon: 'pencil', quiet: true, attrs: { 'aria-describedby': titleId }, onClick: () => editPlan(app, plan, categories) }),
            button(t('Remove…'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': titleId }, onClick: async () => {
              if (!(await confirm({ title: t('Remove This Time Plan?'), message: planTitle(plan), yes: t('Remove'), destructive: true }))) return;
              changeSetting(app, 'queue', (rules) => { rules.plans = rules.plans.filter((item) => item.id !== plan.id); });
            } }),
          ]
        : [];
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: titleId, text: planTitle(plan) }),
          h('p', { class: 'line-sub', text: [planWhen(plan), actionWords(plan.action), only].join(' · ') }),
          use),
        h('div', { class: 'line-actions' }, ...tools));
    });
    const add = canSet ? h('div', { class: 'tools' }, button(t('Add Time Plan…'), { icon: 'plus', onClick: () => editPlan(app, null, categories) })) : null;
    return [
      group(t('Time Plans'),
        ...(lines.length ? lines : [h('p', { class: 'line quiet', text: t('No time plans yet.') })]),
        h('p', { class: 'field-hint', text: t('Each plan applies on its days from its start to its end, by the server’s clock. When several apply at once, the strictest of each counts. A plan that pauses leaves what was force-started running.') })),
      add,
    ];
  }

  function week(queue) {
    if (!app.can('queue.timeline') || !queue.plans?.length) return null;
    if (!timeline) return group(t('The Coming Week'), h('p', { class: 'line quiet', text: t('Loading…') }));
    if (timeline.failed) return group(t('The Coming Week'), h('p', { class: 'line field-problem', text: timeline.failed }));
    const rows = timelineRows(timeline.spans, queue.plans);
    const when = new Intl.DateTimeFormat(localeCode(), { weekday: 'short', hour: 'numeric', minute: '2-digit' });
    return group(t('The Coming Week'),
      rows.length
        ? h('ol', { class: 'timeline' }, ...rows.map((span) => h('li', {},
            h('span', { class: 'timeline-when', text: `${when.format(new Date(span.start * 1000))} – ${when.format(new Date(span.end * 1000))}` }),
            h('span', { class: 'timeline-what', text: span.names.join(', ') }))))
        : h('p', { class: 'line quiet', text: t('No plan applies in the coming week.') }),
      h('p', { class: 'field-hint', text: t('In this browser’s time.') }));
  }

  function slow(queue) {
    const rules = queue.slow ?? {};
    const off = !canSet || !rules.isEnabled;
    const number = (label, key) => {
      const input = h('input', { type: 'number', min: 0, max: 100_000, step: 1, value: Math.round((rules[key] ?? 2048) / 1024), inputMode: 'numeric', disabled: off, attrs: { 'aria-label': `${label} (${t('KB/s')})` } });
      input.addEventListener('change', () => {
        const value = Number(input.value);
        if (input.value.trim() === '' || !Number.isFinite(value) || value < 0) return;
        changeSetting(app, 'queue', (queueRules) => { queueRules.slow[key] = Math.min(Math.round(value), 100_000) * 1024; });
      });
      return h('div', { class: 'row' }, h('span', { class: 'row-label', text: `${label} (${t('KB/s')})` }), input);
    };
    const patience = rules.patience ?? 60;
    const options = (PATIENCES.includes(patience) ? PATIENCES : [...PATIENCES, patience].sort((a, b) => a - b)).map((seconds) => ({ value: String(seconds), label: duration(seconds) }));
    const wait = choices(options, String(patience), (value) => changeSetting(app, 'queue', (queueRules) => { queueRules.slow.patience = Number(value); }), { label: t('For at least'), disabled: off });
    wait.classList.add('row-control');
    return group(t('Slow Transfers'),
      toggle(t('Let others start while a transfer hardly moves'), Boolean(rules.isEnabled), (on) => changeSetting(app, 'queue', (queueRules) => { queueRules.slow.isEnabled = on; }), { disabled: !canSet }),
      number(t('Downloads slower than'), 'downloadThreshold'),
      number(t('Seeds slower than'), 'uploadThreshold'),
      h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('For at least') }), wait),
      h('p', { class: 'field-hint', text: t('A transfer that’s this slow for a while doesn’t take a place in the queue, so the next one can start. It takes its place again as soon as it’s faster.') }));
  }

  function order(queue) {
    const chosen = queue.seedingOrder === 'need' ? 'need' : 'queue';
    const control = canSet
      ? segmented(t('Seeding order'), [{ value: 'queue', label: t('Queue Order') }, { value: 'need', label: t('Those That Need It Most') }], chosen, (value) => changeSetting(app, 'queue', (rules) => { rules.seedingOrder = value; }))
      : h('span', { class: 'row-value', text: chosen === 'need' ? t('Those That Need It Most') : t('Queue Order') });
    return group(t('Seeding order'), field(t('Seeding order'), control,
      chosen === 'need'
        ? t('Within each priority, first those furthest from their seeding goal, then those whose swarm has the fewest seeds, then those that went longest without uploading. A seed that started keeps its place for a while.')
        : t('Within each priority, finished transfers seed in the order of the queue.')));
  }

  function conditions(queue, statistics) {
    const rule = queue.conditions?.mobileData ?? { kind: 'allowed' };
    const kind = ['allowed', 'never', 'limited'].includes(rule.kind) ? rule.kind : 'never';
    const use = statistics?.mobileData;
    const mobile = choices([{ value: 'allowed', label: t('Use It Freely') }, { value: 'never', label: t('Never Use It') }, { value: 'limited', label: t('Up to a Limit Each Month') }], kind, (value) => {
      changeSetting(app, 'queue', (rules) => {
        rules.conditions.mobileData = value === 'limited' ? { kind: 'limited', bytes: rule.bytes ?? 5e9, resetDay: rule.resetDay ?? 1 } : { kind: value };
      });
    }, { label: t('Mobile Data'), disabled: !canSet });
    mobile.classList.add('row-control');
    let limitRows = [];
    if (kind === 'limited') {
      const limit = h('input', { type: 'number', min: 0.1, max: 100_000, step: 0.1, value: Math.round((rule.bytes ?? 0) / 1e8) / 10, inputMode: 'decimal', disabled: !canSet, attrs: { 'aria-label': `${t('Limit')} (GB)` } });
      limit.addEventListener('change', () => {
        const value = Number(limit.value);
        if (!Number.isFinite(value) || value <= 0) return;
        changeSetting(app, 'queue', (rules) => { rules.conditions.mobileData = { kind: 'limited', bytes: Math.round(Math.min(value, 100_000) * 1e9), resetDay: rule.resetDay ?? 1 }; });
      });
      const day = choices(Array.from({ length: 31 }, (_, i) => ({ value: String(i + 1), label: t('The month starts on day %lld', i + 1) })), String(rule.resetDay ?? 1), (value) => {
        changeSetting(app, 'queue', (rules) => { rules.conditions.mobileData = { kind: 'limited', bytes: rule.bytes ?? 5e9, resetDay: Number(value) }; });
      }, { label: t('Mobile Data'), disabled: !canSet });
      day.classList.add('row-control');
      limitRows = [h('div', { class: 'row' }, h('span', { class: 'row-label', text: `${t('Limit')} (GB)` }), limit), h('div', { class: 'row' }, h('span', { class: 'row-label' }), day)];
    }
    const counted = use ? row(t('Used this month'), use.limit ? t('%@ of %@', bytes(use.used ?? 0), bytes(use.limit)) : bytes(use.used ?? 0)) : null;
    const reset = use && app.can('mobileData.reset') ? h('div', { class: 'tools' }, button(t('Reset Count'), { icon: 'refresh', onClick: () => app.act('mobileData.reset', {}, { success: t('Done') }) })) : null;
    const networks = [...(queue.conditions?.onlyNetworks ?? []).map((name) => ({ name, list: 'onlyNetworks' })), ...(queue.conditions?.avoidedNetworks ?? []).map((name) => ({ name, list: 'avoidedNetworks' }))];
    const networkLines = networks.map((network) => {
      const nameId = uid('network');
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' }, h('p', { class: 'line-title', id: nameId, text: network.name }), h('p', { class: 'line-sub', text: network.list === 'onlyNetworks' ? t('Only on These Networks') : t('Never on These Networks') })),
        canSet ? h('div', { class: 'line-actions' }, button(t('Remove'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: () => changeSetting(app, 'queue', (rules) => {
          rules.conditions[network.list] = (rules.conditions[network.list] ?? []).filter((name) => name !== network.name);
        }) })) : null);
    });
    return [
      group(t('Mobile Data'),
        h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Mobile Data') }), mobile),
        ...limitRows,
        counted,
        h('p', { class: 'field-hint', text: t('Swirl Server counts what its transfers use on a network its system reports as mobile data, such as a modem with a SIM card.') })),
      reset,
      networkLines.length ? group(t('Wi-Fi'), ...networkLines, h('p', { class: 'field-hint', text: t('Swirl Server can’t tell the name of a Wi-Fi network, so while networks are named here, its transfers wait whenever it’s on Wi-Fi.') })) : null,
      group(t('Conditions'), notHere(t('Swirl Server can’t tell its battery, its heat, roaming or whether someone uses it, so those conditions hold nothing back there.'))),
    ];
  }

  function draw() {
    const settings = app.store.value('settings');
    const queue = settings?.queue;
    if (!queue) return settings ? notHere(t('This server can’t do that.')) : h('p', { class: 'quiet', text: t('Loading…') });
    askTimeline(queue.plans);
    const statistics = app.store.value('update')?.statistics;
    const categories = settings.categories?.categories ?? [];
    return [onlyManagers(app, 'settings.set'), now(queue, statistics), planLines(queue, categories), week(queue), slow(queue), order(queue), conditions(queue, statistics)];
  }

  // The statistics change every second; this page only shows what holds transfers back, the plans that apply and mobile data.
  const view = live(app, body, ['settings', 'update'], draw, {
    update: (value) => {
      const statistics = value?.statistics;
      return JSON.stringify([statistics?.waiting?.message, statistics?.activePlans, statistics?.nextPlanChange, statistics?.mobileData]);
    },
  });
  return { unmount: () => view.stop() };
}

/** The editor of a time plan: a new one, or a copy of `original` that takes its place when it's done. */
function editPlan(app, original, categories) {
  const plan = original ? structuredClone(original) : newPlan(crypto.randomUUID());
  const days = new Set(plan.days ?? []);
  const name = h('input', { type: 'text', value: plan.name ?? '', maxLength: 200, autocomplete: 'off', placeholder: t('Optional') });
  const dayBoxes = weekOrder().map((day) => {
    // The short name is shown, and the whole one is read out.
    const box = h('input', { type: 'checkbox', checked: days.has(day), id: uid('day'), attrs: { 'aria-label': dayName(day, 'long') }, on: { change: () => { if (box.checked) days.add(day); else days.delete(day); } } });
    return { day, box, element: h('span', { class: 'day' }, box, h('label', { htmlFor: box.id, text: dayName(day) })) };
  });
  const pick = (wanted) => {
    days.clear();
    for (const entry of dayBoxes) {
      entry.box.checked = wanted.includes(entry.day);
      if (entry.box.checked) days.add(entry.day);
    }
  };
  const dayField = h('fieldset', { class: 'days' }, h('legend', { text: t('Days') }), ...dayBoxes.map((entry) => entry.element),
    h('span', { class: 'button-row' },
      button(t('Every Day'), { onClick: () => pick([1, 2, 3, 4, 5, 6, 7]) }),
      button(t('Weekdays'), { onClick: () => pick([2, 3, 4, 5, 6]) }),
      button(t('Weekend'), { onClick: () => pick([1, 7]) })));
  const start = h('input', { type: 'time', value: timeField(plan.start), step: 60 });
  const end = h('input', { type: 'time', value: timeField(plan.end), step: 60 });
  const span = h('p', { class: 'field-hint', attrs: { 'aria-live': 'polite' } });
  const showSpan = () => {
    const from = fieldMinutes(start.value), to = fieldMinutes(end.value);
    say(span, from === null || to === null ? '' : from === to ? t('The same start and end is a whole day, from that time on.') : to < from ? t('It ends on the next day.') : '');
  };
  start.addEventListener('input', showSpan);
  end.addEventListener('input', showSpan);
  showSpan();
  let kind = KINDS.some((item) => item.value === plan.action?.kind) ? plan.action.kind : 'pause';
  const kb = (value) => (value ? String(Math.round(value / 1024)) : '');
  const download = h('input', { type: 'number', min: 1, max: MOST_KB, step: 1, value: kb(plan.action?.download), inputMode: 'numeric', placeholder: t('No limit') });
  const upload = h('input', { type: 'number', min: 1, max: MOST_KB, step: 1, value: kb(plan.action?.upload), inputMode: 'numeric', placeholder: t('No limit') });
  const limits = h('div', { class: 'inline-fields', hidden: kind !== 'limits' }, field(`${t('Download')} (${t('KB/s')})`, download), field(`${t('Upload')} (${t('KB/s')})`, upload));
  const what = segmented(t('What It Does'), KINDS.map((item) => ({ value: item.value, label: t(item.label) })), kind, (value) => {
    kind = value;
    limits.hidden = value !== 'limits';
  });
  let onlySome = Boolean(plan.categories?.length);
  const chosen = new Set(plan.categories ?? []);
  const categoryBoxes = h('fieldset', { class: 'kinds', hidden: !onlySome }, h('legend', { text: t('Categories') }), ...categories.map((category) => {
    const box = h('input', { type: 'checkbox', checked: chosen.has(category.id), id: uid('category'), on: { change: () => { if (box.checked) chosen.add(category.id); else chosen.delete(category.id); } } });
    return h('span', { class: 'day' }, box, h('label', { htmlFor: box.id, text: category.name }));
  }));
  const forWhom = categories.length
    ? segmented(t('For'), [{ value: 'all', label: t('Every Transfer') }, { value: 'some', label: t('Only Some Categories') }], onlySome ? 'some' : 'all', (value) => {
        onlySome = value === 'some';
        categoryBoxes.hidden = !onlySome;
      })
    : null;
  const problem = problemLine();
  const view = sheet({
    title: original ? t('Edit “%@”', planTitle(original)) : t('Add Time Plan'),
    wide: true,
    content: h('div', { class: 'form' },
      field(t('Name'), name),
      dayField,
      h('div', { class: 'inline-fields' }, field(t('From'), start), field(t('To'), end)),
      span,
      field(t('What It Does'), what),
      limits,
      forWhom ? field(t('For'), forWhom) : null,
      categoryBoxes,
      problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Done'), { kind: 'prominent', onClick: () => {
        const from = fieldMinutes(start.value), to = fieldMinutes(end.value);
        if (from === null || to === null) {
          say(problem, t('Missing or wrong value: %@', t('When')));
          return;
        }
        const amount = (input) => {
          const value = Number(input.value);
          return input.value.trim() === '' || !Number.isFinite(value) || value <= 0 ? undefined : Math.round(Math.min(value, MOST_KB) * 1024);
        };
        const action = kind === 'limits' ? { kind, download: amount(download), upload: amount(upload) } : { kind };
        if (action.download === undefined) delete action.download;
        if (action.upload === undefined) delete action.upload;
        const result = {
          ...plan, name: name.value.trim().slice(0, 200), days: [...days].sort((a, b) => a - b), start: from, end: to, action,
          categories: onlySome ? [...chosen].filter((id) => categories.some((category) => category.id === id)) : [],
        };
        const mistake = planProblem({ ...result, onlySome });
        if (mistake) {
          say(problem, mistake);
          return;
        }
        view.close();
        changeSetting(app, 'queue', (rules) => {
          const index = rules.plans.findIndex((item) => item.id === result.id);
          if (index >= 0) rules.plans[index] = result;
          else rules.plans.push(result);
        });
      } }),
    ],
  });
}

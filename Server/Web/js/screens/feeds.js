// Feeds: Items · Rules · History, as in the apps. Items of each feed with downloading and read state; rules apart from feeds,
// in their order, with an editor whose preview shows for every item whether it fits and why; and what the rules downloaded.

import { h, icon, setText, uid } from '../dom.js';
import { t, N, bytes, relative, date, duration, number, localeCode } from '../i18n.js';
import { changeItems } from '../store.js';
import { button, menuButton, empty, ask, confirm, sheet, field, segmented, toggle, choices, group, notHere, keepFocus } from '../ui.js';
import { PRIORITIES } from './common.js';
import { openMediaAdd } from './media.js';

const PARTS = [
  { value: 'items', label: N('Items') },
  { value: 'rules', label: N('Rules') },
  { value: 'history', label: N('History') },
];

const CONDITIONS = [
  { value: 'containsAll', label: N('Contains all of'), text: true },
  { value: 'containsAny', label: N('Contains any of'), text: true },
  { value: 'containsNone', label: N('Contains none of'), text: true },
  { value: 'matches', label: N('Matches the pattern'), text: true, pattern: true },
  { value: 'doesNotMatch', label: N('Doesn’t match the pattern'), text: true, pattern: true },
  { value: 'category', label: N('Category in the feed'), text: true },
  { value: 'size', label: N('Size') },
  { value: 'age', label: N('Not older than') },
  { value: 'seeds', label: N('Seeds') },
];

const DECISIONS = {
  download: N('It would be downloaded.'),
  wait: N('Waits for it'),
  skip: N('Doesn’t fit'),
  noMatch: N('Doesn’t fit'),
  downloaded: N('It was downloaded already.'),
  otherRule: N('Another rule'),
};

const OUTCOMES = { added: N('Added'), alreadyThere: N('Already there'), failed: N('Didn’t work') };
const MB = 1_000_000;

// A megabyte's short name in the person's language, such as "MB" or "МБ", for the fields of a size.
function megabytes() {
  try {
    return new Intl.NumberFormat(localeCode(), { style: 'unit', unit: 'megabyte', unitDisplay: 'short' }).formatToParts(1).find((part) => part.type === 'unit')?.value ?? 'MB';
  } catch {
    return 'MB';
  }
}

export function mount(app, container, route) {
  let part = PARTS.some((item) => item.value === route.parts[0]) ? route.parts[0] : 'items';
  let feed = null;
  const partChoice = segmented(t('Feeds'), PARTS.map((item) => ({ value: item.value, label: t(item.label) })), part, (value) => {
    part = value;
    history.replaceState(null, '', `#/feeds/${value}`);
    draw();
  });
  const refreshAll = app.can('feed.refreshAll') ? button(t('Refresh Feeds'), { icon: 'refresh', onClick: () => app.act('feed.refreshAll') }) : null;
  const addFeed = app.can('feed.add') ? button(t('Add Feed…'), { icon: 'plus', onClick: () => newFeed() }) : null;
  const head = h('div', { class: 'screen-head' }, h('h1', { text: t('Feeds') }), refreshAll, addFeed);
  const body = h('div');
  container.replaceChildren(head, h('div', { class: 'tools' }, partChoice), body);

  async function newFeed() {
    const url = await ask({ title: t('Add Feed'), label: t('Feed URL'), placeholder: 'https://example.org/rss', type: 'url', yes: t('Subscribe'), check: (text) => (/^https?:\/\//i.test(text) ? null : t('That isn’t a web address.')) });
    if (url) app.act('feed.add', { url, filter: '' }, { success: t('Subscribe') });
  }

  function draw() {
    keepFocus(body, () => {
      if (part === 'items') items();
      else if (part === 'rules') rules();
      else historyPart();
    });
  }

  // A feed item can be a video page; the server then answers with its address, which goes to video and audio.
  async function download(entry) {
    const result = await app.act('feed.download', { feedID: entry.feedID, itemID: entry.id }, { topic: 'feeds', apply: (value) => changeFeedItem(value, entry, { isDownloaded: true, isRead: true }) });
    if (!result.ok) return;
    if (typeof result.value?.media === 'string') openMediaAdd(app, result.value.media);
    else app.toast(t('Added to Swirl'), { kind: 'success' });
  }

  const ruleName = (id) => (app.store.value('feedRules')?.rules ?? []).find((rule) => rule.id === id)?.name;

  function items() {
    const state = app.store.value('feeds');
    const feeds = state?.feeds ?? [];
    if (!feeds.length) {
      body.replaceChildren(empty('feed', t('No Feeds'), t('There are no feeds yet.'), addFeed ? button(t('Add Feed…'), { kind: 'prominent', icon: 'plus', onClick: () => newFeed() }) : null));
      return;
    }
    if (feed && !feeds.some((item) => item.id === feed)) feed = null;
    const unreadOf = (id) => (state.items?.[id] ?? []).filter((item) => !item.isRead).length;
    const feedButton = (id, title, unread, sub) => {
      const chosen = feed === id;
      const element = h('button', { type: 'button', class: 'line menu-item', attrs: { 'aria-pressed': String(chosen) }, on: { click: () => { feed = id; draw(); } } },
        icon(id ? 'rss' : 'feed'),
        h('span', { class: 'line-main' }, h('span', { class: 'line-title', text: title }), sub ? h('br') : null, sub ? h('span', { class: 'line-sub', text: sub }) : null),
        unread ? h('span', { class: 'badge', dataset: { kind: 'download' }, text: String(unread) }) : null);
      return element;
    };
    const total = feeds.reduce((sum, item) => sum + unreadOf(item.id), 0);
    const side = group(t('Feeds'),
      feedButton(null, t('All Items'), total),
      ...feeds.map((item) => feedButton(item.id, item.title || item.url, unreadOf(item.id), item.problem ?? (item.lastRefreshed ? t('Last looked') + ' ' + relative(item.lastRefreshed) : null))));
    const shownFeeds = feed ? feeds.filter((item) => item.id === feed) : feeds;
    const list = shownFeeds.flatMap((item) => (state.items?.[item.id] ?? []).map((entry) => ({ ...entry, feedTitle: item.title })));
    list.sort((a, b) => (b.published ?? b.firstSeen ?? 0) - (a.published ?? a.firstSeen ?? 0));
    const current = feed ? feeds.find((item) => item.id === feed) : null;
    const tools = h('div', { class: 'tools' },
      current && app.can('feed.refresh') ? button(t('Refresh'), { icon: 'refresh', onClick: () => app.act('feed.refresh', { id: current.id }) }) : null,
      app.can('feed.markAllRead') ? button(t('Mark All as Read'), { icon: 'check', onClick: () => app.act('feed.markAllRead', current ? { id: current.id } : {}, { topic: 'feeds', apply: (value) => markAll(value, current?.id) }) }) : null,
      current && app.can('feed.remove') ? button(t('Unsubscribe…'), { icon: 'trash', kind: 'plain', onClick: async () => {
        if (await confirm({ title: t('Unsubscribe from “%@”?', current.title || current.url), yes: t('Unsubscribe'), destructive: true })) {
          feed = null;
          app.act('feed.remove', { id: current.id });
        }
      } }) : null,
      current && app.can('feed.setInterval') ? menuButton(t('How Often'), () => [300, 900, 1800, 3600, 21600, 86400].map((seconds) => ({
        label: t('Every %@', duration(seconds)),
        checked: (current.interval ?? 1800) === seconds,
        onSelect: () => app.act('feed.setInterval', { id: current.id, seconds: seconds === 1800 ? undefined : seconds }),
      })), { icon: 'history' }) : null);
    const rows = list.slice(0, 500).map((entry) => {
      const actions = [];
      // Every item's buttons have the same words, so each says which item it's for.
      const titleId = uid('item');
      const about = { 'aria-describedby': titleId };
      // As in the apps: a torrent file or magnet link, or a web page, which the server answers with where to look for its video.
      if (!entry.isDownloaded && app.can('feed.download') && (entry.torrentURL || /^https?:\/\//i.test(entry.link ?? ''))) {
        actions.push(button(t('Download'), { icon: 'download', quiet: true, attrs: about, onClick: () => download(entry) }));
      }
      if (app.can('feed.markRead')) {
        actions.push(button(entry.isRead ? t('Mark as Unread') : t('Mark as Read'), { icon: entry.isRead ? 'more' : 'check', quiet: true, attrs: about, onClick: () => app.act('feed.markRead', { feedID: entry.feedID, itemID: entry.id, read: !entry.isRead }, { topic: 'feeds', apply: (value) => changeFeedItem(value, entry, { isRead: !entry.isRead }) }) }));
      }
      if (app.can('feed.rule.save')) actions.push(button(t('New Rule from This Item…'), { icon: 'rules', quiet: true, attrs: about, onClick: () => editRule(app, ruleFromItem(entry)) }));
      const page = /^https?:\/\//i.test(entry.link ?? '') ? h('a', { href: entry.link, target: '_blank', rel: 'noopener noreferrer', text: t('Open Website'), attrs: about }) : null;
      return h('div', { class: 'line' }, icon(entry.isDownloaded ? 'check' : entry.isRead ? 'file' : 'star'),
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: titleId, text: entry.title }),
          h('p', { class: 'line-sub', text: [feed ? null : entry.feedTitle, entry.published ? relative(entry.published) : null, entry.size ? bytes(entry.size) : null, entry.seeds !== undefined ? t('Seeds: %lld', entry.seeds) : null, entry.isDownloaded ? t('Downloaded') : null, entry.pickedBy && ruleName(entry.pickedBy) ? `${t('Downloaded by')} ${ruleName(entry.pickedBy)}` : null, entry.problem].filter(Boolean).join(' · ') }),
          page),
        h('div', { class: 'line-actions' }, ...actions));
    });
    body.replaceChildren(h('div', { class: 'split' }, side, h('div', {}, tools, rows.length ? group(current?.title ?? t('All Items'), ...rows) : empty('feed', t('No Items'), null))));
  }

  function rules() {
    const state = app.store.value('feedRules');
    const list = state?.rules ?? [];
    const canEdit = app.can('feed.rule.save');
    const tools = h('div', { class: 'tools' }, canEdit ? button(t('New Rule…'), { icon: 'plus', kind: 'prominent', onClick: () => editRule(app, null) }) : null);
    if (!list.length) {
      body.replaceChildren(tools, empty('rules', t('No Rules'), t('Rules download new items of feeds by themselves.')));
      return;
    }
    const feeds = app.store.value('feeds')?.feeds ?? [];
    const rows = list.map((rule, index) => {
      const tools = [];
      // Every rule's switch and menu have the same words, so each says which rule it's for.
      const titleId = uid('rule');
      if (app.can('feed.rule.setEnabled')) {
        const use = toggle(t('Use this rule'), rule.isEnabled, (on) => app.act('feed.rule.setEnabled', { id: rule.id, on }, { topic: 'feedRules', apply: (value) => changeItems(value, 'rules', [rule.id], () => ({ isEnabled: on })) }));
        use.querySelector('input').setAttribute('aria-describedby', titleId);
        tools.push(use);
      }
      const menuItems = () => [
        { label: canEdit ? t('Edit…') : t('Look at What Would Happen'), icon: canEdit ? 'pencil' : 'search', onSelect: () => editRule(app, rule) },
        app.can('feed.rule.move') && index > 0 ? { label: t('Move Up'), icon: 'arrowUp', onSelect: () => app.act('feed.rule.move', { id: rule.id, to: index - 1 }) } : null,
        app.can('feed.rule.move') && index < list.length - 1 ? { label: t('Move Down'), icon: 'arrowDown', onSelect: () => app.act('feed.rule.move', { id: rule.id, to: index + 1 }) } : null,
        app.can('feed.rule.resetEpisodes') && rule.series ? { label: t('Reset Episodes…'), icon: 'refresh', onSelect: async () => { if (await confirm({ title: t('Reset the Episodes of “%@”?', rule.name), yes: t('Reset Episodes'), destructive: true })) app.act('feed.rule.resetEpisodes', { id: rule.id }); } } : null,
        app.can('feed.rule.clearHistory') ? { label: t('Clear Its History'), icon: 'history', onSelect: () => app.act('feed.rule.clearHistory', { id: rule.id }) } : null,
        app.can('feed.rule.remove') ? null : undefined,
        app.can('feed.rule.remove') ? { label: t('Remove Rule…'), icon: 'trash', destructive: true, onSelect: async () => { if (await confirm({ title: t('Remove This Rule?'), message: rule.name, yes: t('Remove Rule'), destructive: true })) app.act('feed.rule.remove', { id: rule.id }); } } : null,
      ].filter((item) => item !== undefined);
      const reads = rule.feeds?.length ? rule.feeds.map((id) => feeds.find((item) => item.id === id)?.title).filter(Boolean).join(', ') : t('All Feeds');
      const more = menuButton(t('More'), menuItems);
      more.setAttribute('aria-describedby', titleId);
      return h('div', { class: 'line' }, icon('rules'),
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: titleId, text: rule.name || t('Rule') }),
          h('p', { class: 'line-sub', text: [reads, rule.series?.title ? t('Each episode of “%@” once', rule.series.title) : null, rule.lastMatched ? t('Last match: %@', relative(rule.lastMatched)) : null, rule.problem].filter(Boolean).join(' · ') })),
        h('div', { class: 'line-actions' }, ...tools, more));
    });
    const waiting = state?.waiting ?? [];
    body.replaceChildren(
      tools,
      group(t('Rules'), ...rows),
      waiting.length ? group(t('Waiting for a better quality: %lld', waiting.length), ...waiting.map((entry) => h('div', { class: 'line' }, icon('history'), h('div', { class: 'line-main' }, h('p', { class: 'line-title', text: `${entry.show} ${entry.episode ?? ''}`.trim() }), h('p', { class: 'line-sub', text: t('Waits until %@.', date(entry.until)) }))))) : null,
      canEdit ? null : notHere(t('Rules are changed by devices that manage.')),
    );
  }

  function historyPart() {
    const entries = app.store.value('feedRules')?.history ?? [];
    const tools = h('div', { class: 'tools' }, app.can('feed.rule.clearHistory') && entries.length ? button(t('Clear History…'), { icon: 'trash', onClick: async () => {
      if (await confirm({ title: t('Clear the Whole History?'), yes: t('Clear History'), destructive: true })) app.act('feed.rule.clearHistory', {}, { topic: 'feedRules', apply: (value) => ({ ...value, history: [] }) });
    } }) : null);
    if (!entries.length) {
      body.replaceChildren(tools, empty('history', t('No History'), null));
      return;
    }
    body.replaceChildren(tools, group(t('Feed History'), ...entries.map((entry) => h('div', { class: 'line' }, icon(entry.outcome === 'failed' ? 'warning' : 'check'),
      h('div', { class: 'line-main' },
        h('p', { class: 'line-title', text: entry.title }),
        h('p', { class: 'line-sub', text: [date(entry.date), entry.ruleName, entry.feedTitle, entry.episode, Object.hasOwn(OUTCOMES, entry.outcome ?? '') ? t(OUTCOMES[entry.outcome]) : entry.outcome, entry.message].filter(Boolean).join(' · ') }))))));
  }

  const stop = [app.store.subscribe('feeds', () => part === 'items' && draw()), app.store.subscribe('feedRules', () => part !== 'items' && draw())];
  draw();
  return {
    update(next) {
      const wanted = PARTS.some((item) => item.value === next.parts[0]) ? next.parts[0] : part;
      if (wanted !== part) {
        part = wanted;
        const radio = partChoice.querySelector(`input[value="${wanted}"]`);
        if (radio) radio.checked = true;
        draw();
      }
    },
    unmount: () => stop.forEach((unsubscribe) => unsubscribe()),
  };
}

function markAll(state, id) {
  if (!state?.items) return state;
  const items = {};
  for (const [feedID, list] of Object.entries(state.items)) items[feedID] = !id || feedID === id ? list.map((item) => (item.isRead ? item : { ...item, isRead: true })) : list;
  return { ...state, items };
}

function changeFeedItem(state, entry, change) {
  const list = state?.items?.[entry.feedID];
  if (!Array.isArray(list)) return state;
  return { ...state, items: { ...state.items, [entry.feedID]: list.map((item) => (item.id === entry.id ? { ...item, ...change } : item)) } };
}

function ruleFromItem(entry) {
  return {
    name: entry.title.slice(0, 80),
    isEnabled: true,
    feeds: [entry.feedID],
    conditions: [{ type: 'containsAll', text: entry.title.replace(/[._]/g, ' ').split(/\s+/).slice(0, 3).join(' ') }],
    action: { startsPaused: false, labels: [] },
  };
}

/** The editor of a rule, with a live preview of every item. Devices that may only look get the preview alone. */
export function editRule(app, original) {
  const canSave = app.can('feed.rule.save');
  const rule = structuredClone(original ?? { name: '', isEnabled: true, feeds: [], conditions: [], action: { startsPaused: false, labels: [] } });
  rule.id ??= crypto.randomUUID();
  rule.conditions ??= [];
  rule.feeds ??= [];
  rule.action ??= { startsPaused: false, labels: [] };
  const feeds = app.store.value('feeds')?.feeds ?? [];
  const categories = app.store.value('settings')?.categories?.categories ?? [];
  const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
  // Only the count is read out as it changes; the items are there to be read when wanted. The count stays in its place, since
  // a region that's made anew isn't read out.
  const fits = h('p', { class: 'quiet', attrs: { 'aria-live': 'polite' } });
  const previewHead = h('div', { hidden: true }, h('h3', { text: t('What Fits') }), fits);
  const preview = h('div');
  let timer = null;
  let asked = 0;
  let checked = 0;

  const changed = () => {
    clearTimeout(timer);
    timer = setTimeout(showPreview, 400);
  };

  const name = h('input', { type: 'text', value: rule.name ?? '', maxLength: 200, disabled: !canSave });
  name.addEventListener('input', () => { rule.name = name.value; });

  const feedBoxes = feeds.map((item) => {
    const box = h('input', { type: 'checkbox', checked: rule.feeds.includes(item.id), disabled: !canSave, id: crypto.randomUUID() });
    box.addEventListener('change', () => {
      rule.feeds = feeds.filter((other, i) => feedBoxes[i].querySelector('input').checked).map((other) => other.id);
      changed();
    });
    return h('label', { class: 'toggle', htmlFor: box.id }, h('span', { class: 'toggle-label', text: item.title || item.url }), box);
  });

  const conditionList = h('div', { class: 'form' });
  const drawConditions = () => {
    keepFocus(conditionList, () => conditionList.replaceChildren(...rule.conditions.map((condition, index) => conditionRow(condition, index)), canSave && rule.conditions.length < 32 ? button(t('Add Condition'), { icon: 'plus', onClick: () => { rule.conditions.push({ type: 'containsAll', text: '' }); drawConditions(); changed(); conditionList.querySelectorAll('input')[conditionList.querySelectorAll('input').length - 1]?.focus(); } }) : null));
  };
  const conditionRow = (condition, index) => {
    const kind = CONDITIONS.find((item) => item.value === condition.type) ?? CONDITIONS[0];
    const type = choices(CONDITIONS.map((item) => ({ value: item.value, label: t(item.label) })), condition.type, (value) => {
      rule.conditions[index] = value === 'size' ? { type: value } : value === 'age' ? { type: value, atMost: 7 * 86_400 } : value === 'seeds' ? { type: value, atLeast: 1 } : { type: value, text: condition.text ?? '' };
      drawConditions();
      changed();
    }, { label: t('Condition'), disabled: !canSave });
    const fields = [];
    const hint = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
    if (kind.text) {
      const text = h('input', { type: 'text', value: condition.text ?? '', disabled: !canSave, spellcheck: false, attrs: { 'aria-label': t(kind.label) } });
      text.addEventListener('input', () => {
        condition.text = text.value;
        changed();
        if (kind.pattern && app.can('feed.rule.checkPattern')) {
          // Answers can come in another order than they were asked; only the last one counts.
          const ask = ++checked;
          app.ask('feed.rule.checkPattern', { pattern: text.value }).then((answer) => { if (ask === checked) setText(hint, answer?.problem ?? ''); }).catch(() => {});
        }
      });
      fields.push(text);
    } else if (kind.value === 'size') {
      const unit = megabytes();
      const least = h('input', { type: 'number', min: 0, step: 1, value: condition.atLeast ? Math.round(condition.atLeast / MB) : '', placeholder: t('At least'), disabled: !canSave, attrs: { 'aria-label': `${t('At least')} (${unit})` } });
      const most = h('input', { type: 'number', min: 0, step: 1, value: condition.atMost ? Math.round(condition.atMost / MB) : '', placeholder: t('At most'), disabled: !canSave, attrs: { 'aria-label': `${t('At most')} (${unit})` } });
      const set = () => {
        condition.atLeast = least.value ? Math.round(Number(least.value) * MB) : undefined;
        condition.atMost = most.value ? Math.round(Number(most.value) * MB) : undefined;
        changed();
      };
      least.addEventListener('input', set);
      most.addEventListener('input', set);
      fields.push(least, most, h('span', { class: 'quiet', text: unit }));
    } else if (kind.value === 'age') {
      const days = h('input', { type: 'number', min: 0, step: 1, value: Math.round((condition.atMost ?? 0) / 86_400), disabled: !canSave, attrs: { 'aria-label': t('Days') } });
      days.addEventListener('input', () => { condition.atMost = Math.max(0, Number(days.value) || 0) * 86_400; changed(); });
      fields.push(days, h('span', { class: 'quiet', text: t('Days') }));
    } else {
      const seeds = h('input', { type: 'number', min: 0, step: 1, value: condition.atLeast ?? 0, disabled: !canSave, attrs: { 'aria-label': t('At least') } });
      seeds.addEventListener('input', () => { condition.atLeast = Math.max(0, Math.round(Number(seeds.value) || 0)); changed(); });
      fields.push(h('span', { class: 'quiet', text: t('At least') }), seeds);
    }
    const remove = canSave ? button(t('Remove Condition'), { icon: 'trash', quiet: true, onClick: () => { rule.conditions.splice(index, 1); drawConditions(); changed(); } }) : null;
    return h('div', {}, h('div', { class: 'inline-fields' }, type, ...fields, remove), hint);
  };

  // Following a series: each episode once, from a chosen one, in a preferred quality with a wait.
  const follows = Boolean(rule.series);
  const seriesTitle = h('input', { type: 'text', value: rule.series?.title ?? '', disabled: !canSave, placeholder: t('Series Name') });
  const start = h('input', { type: 'text', value: rule.series?.start ? (rule.series.start.date ?? `S${String(rule.series.start.season).padStart(2, '0')}E${String(rule.series.start.episode).padStart(2, '0')}`) : '', disabled: !canSave, placeholder: 'S01E01' });
  const resolution = choices([{ value: '', label: t('Any') }, ...[2160, 1080, 720, 480].map((value) => ({ value: String(value), label: `${value}p` }))], rule.series?.quality?.resolution ? String(rule.series.quality.resolution) : '', () => setSeries(), { label: t('Resolution'), disabled: !canSave });
  const wait = h('input', { type: 'number', min: 0, step: 1, value: Math.round((rule.series?.wait ?? 0) / 3600), disabled: !canSave });
  let corrections = rule.series?.takesCorrections ?? true;
  let seasons = rule.series?.takesSeasonPacks ?? false;
  const seriesFields = h('div', { class: 'form', hidden: !follows },
    field(t('Series Name'), seriesTitle),
    field(t('From episode'), start, t('S01E01, 1x01 or a date such as 2024-03-01')),
    h('div', { class: 'inline-fields' }, field(t('Resolution'), resolution), field(t('Hours to wait for the quality'), wait)),
    toggle(t('Takes PROPER and REPACK'), corrections, (on) => { corrections = on; setSeries(); }, { disabled: !canSave }),
    toggle(t('Take whole seasons'), seasons, (on) => { seasons = on; setSeries(); }, { disabled: !canSave }));
  function setSeries() {
    if (seriesFields.hidden) {
      delete rule.series;
    } else {
      const text = start.value.trim();
      let first;
      const episode = /^s(\d{1,3})e(\d{1,4})$/i.exec(text) ?? /^(\d{1,3})x(\d{1,4})$/i.exec(text);
      if (episode) first = { season: Number(episode[1]), episode: Number(episode[2]) };
      else if (/^\d{4}-\d{2}-\d{2}$/.test(text)) first = { date: text };
      const quality = { ...(rule.series?.quality ?? {}), avoidsPoorCopies: rule.series?.quality?.avoidsPoorCopies ?? true };
      if (resolution.value) quality.resolution = Number(resolution.value);
      else delete quality.resolution;
      rule.series = {
        ...(rule.series ?? {}),
        title: seriesTitle.value.trim(),
        wait: Math.max(0, Number(wait.value) || 0) * 3600,
        takesCorrections: corrections,
        takesSeasonPacks: seasons,
        quality,
      };
      if (first) rule.series.start = first;
      else delete rule.series.start;
    }
    changed();
  }
  for (const input of [seriesTitle, start, wait]) input.addEventListener('input', setSeries);
  const followSwitch = toggle(t('Follow a series'), follows, (on) => { seriesFields.hidden = !on; setSeries(); }, { disabled: !canSave });

  // What it does with what fits.
  const action = rule.action;
  const categoryChoice = categories.length ? choices([{ value: '', label: t('No Category') }, ...categories.map((item) => ({ value: item.id, label: item.name }))], action.category ?? '', (value) => {
    if (value) action.category = value;
    else delete action.category;
  }, { label: t('Category'), disabled: !canSave }) : null;
  const folder = h('input', { type: 'text', value: action.place?.folder ?? '', disabled: !canSave, spellcheck: false, placeholder: t('Usual Place') });
  folder.addEventListener('input', () => {
    if (folder.value.trim()) action.place = { folder: folder.value.trim() };
    else if (action.place?.folder !== undefined) delete action.place;
  });
  const labels = h('input', { type: 'text', value: (action.labels ?? []).join(', '), disabled: !canSave, placeholder: t('Add labels') });
  labels.addEventListener('input', () => { action.labels = labels.value.split(',').map((item) => item.trim()).filter(Boolean).slice(0, 32); });
  const priority = choices([{ value: '', label: t('Category’s or Normal') }, ...PRIORITIES.map((item) => ({ value: String(item.value), label: t(item.label) }))], action.priority ? String(action.priority) : '', (value) => {
    if (value) action.priority = Number(value);
    else delete action.priority;
  }, { label: t('Priority'), disabled: !canSave });

  async function showPreview() {
    if (!app.can('feed.rule.preview')) return;
    const ask = ++asked;
    let answer;
    try {
      answer = await app.ask('feed.rule.preview', { rule });
    } catch (error) {
      if (ask === asked) preview.replaceChildren(h('p', { class: 'field-problem', text: app.errorText(error) }));
      return;
    }
    if (ask !== asked) return;
    const entries = answer?.entries ?? [];
    const fitting = entries.filter((entry) => entry.decision === 'download').length;
    previewHead.hidden = false;
    setText(fits, t('Fits: %@', `${number(fitting)} / ${number(entries.length)}`));
    preview.replaceChildren(
      group(null, ...entries.slice(0, 200).map((entry) => h('div', { class: 'line' }, icon(entry.decision === 'download' ? 'download' : entry.decision === 'wait' ? 'history' : entry.decision === 'downloaded' ? 'check' : 'close'),
        h('div', { class: 'line-main' },
          h('p', { class: 'line-title', text: entry.title }),
          h('p', { class: 'line-sub', text: [Object.hasOwn(DECISIONS, entry.decision ?? '') ? t(DECISIONS[entry.decision]) : entry.decision, entry.feedTitle, entry.episode, entry.quality, entry.waitsUntil ? t('Waits until %@.', date(entry.waitsUntil)) : null].filter(Boolean).join(' · ') }),
          entry.reasons?.length ? h('ul', { class: 'reason-list' }, ...entry.reasons.map((reason) => h('li', { class: reason.fits ? 'fits' : null, text: reason.text }))) : null)))),
    );
  }

  const save = async (applyNow) => {
    setText(problem, '');
    rule.name = name.value.trim();
    if (!rule.name && !rule.series?.title && !rule.conditions.length) {
      setText(problem, t('A rule needs a name, a series or a condition.'));
      return;
    }
    // What was typed and can't be used would otherwise be left out without a word.
    if (rule.series && start.value.trim() && !rule.series.start) {
      setText(problem, t('Missing or wrong value: %@', t('From episode')));
      start.focus();
      return;
    }
    if (action.place?.folder !== undefined && !action.place.folder.startsWith('/')) {
      setText(problem, t('A folder on the server starts with “/”.'));
      folder.focus();
      return;
    }
    const result = await app.act('feed.rule.save', { rule, applyNow }, { success: t('Saved'), failure: t('Couldn’t Save the Rule') });
    if (result.ok) view.close();
    else setText(problem, app.errorText(result.error));
  };

  drawConditions();
  const view = sheet({
    title: original?.id ? t('Edit “%@”…', original.name || t('Rule')) : t('New Rule'),
    wide: true,
    content: [
      h('div', { class: 'form' },
        field(t('Name'), name),
        feeds.length ? group(t('Feeds'), h('p', { class: 'field-hint line', text: t('None chosen reads every feed.') }), ...feedBoxes) : null,
        group(t('Conditions'), h('div', { class: 'line' }, conditionList)),
        group(t('Series'), followSwitch, h('div', { class: 'line' }, seriesFields)),
        group(t('What It Does'), h('div', { class: 'line' }, h('div', { class: 'form' },
          categoryChoice ? field(t('Category'), categoryChoice) : null,
          field(t('Folder on the server'), folder),
          field(t('Labels'), labels),
          field(t('Priority'), priority),
          toggle(t('Add paused'), Boolean(action.startsPaused), (on) => { action.startsPaused = on; }, { disabled: !canSave }))))),
      problem,
      previewHead,
      preview,
    ],
    actions: canSave
      ? [button(t('Cancel'), { onClick: () => view.close() }), button(t('Save and Download'), { onClick: () => save(true) }), button(t('Save'), { kind: 'prominent', onClick: () => save(false) })]
      : [button(t('Close'), { onClick: () => view.close() })],
    onClose: () => clearTimeout(timer),
  });
  showPreview();
}

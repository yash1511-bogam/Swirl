// Transfers: the list with sorting, filters and search, cards with progress, speeds and why something waits, the actions of
// each, and choosing several at once. Cards are kept by id and only change what changed, so a thousand transfers stay smooth.

import { h, icon, setText, setAttr, uid } from '../dom.js';
import { t, N, speed, compareText } from '../i18n.js';
import { choice, choose } from '../keep.js';
import { button, menuButton, menu, progress, empty, announce } from '../ui.js';
import { transferActions, transferMenu, statusOf, numbersOf, progressKind, shownProgress, isResting } from './common.js';
import { openAdd } from './add.js';

const FILTERS = [
  { id: 'all', label: N('All'), test: () => true },
  { id: 'downloading', label: N('Downloading'), test: (torrent) => ['downloading', 'fetchingMetadata', 'queuedForDownload'].includes(torrent.activity) || (!torrent.isComplete && torrent.activity === 'checking') },
  { id: 'seeding', label: N('Seeding'), test: (torrent) => torrent.activity === 'seeding' || torrent.activity === 'queuedForSeeding' },
  { id: 'completed', label: N('Completed'), test: (torrent) => torrent.isComplete },
  { id: 'active', label: N('Active'), test: (torrent) => torrent.downloadRate > 0 || torrent.uploadRate > 0 },
  { id: 'paused', label: N('Paused'), test: (torrent) => torrent.activity === 'paused' || torrent.activity === 'stopped' },
  { id: 'waiting', label: N('Waiting'), test: (torrent) => Boolean(torrent.waitReason) || torrent.activity.startsWith('queued') },
  { id: 'errors', label: N('Errors'), test: (torrent) => torrent.activity === 'error' || Boolean(torrent.errorMessage) },
];

const SORTS = [
  { id: 'queue', label: N('Queue Order'), key: (torrent) => torrent.queuePosition ?? 0 },
  { id: 'name', label: N('Name'), text: true, key: (torrent) => torrent.name ?? '' },
  { id: 'added', label: N('Date Added'), key: (torrent) => torrent.addedDate ?? 0 },
  { id: 'progress', label: N('Progress'), key: (torrent) => torrent.progress ?? 0 },
  { id: 'size', label: N('Size'), key: (torrent) => torrent.wantedSize ?? torrent.totalSize ?? 0 },
  { id: 'down', label: N('Download speed'), key: (torrent) => torrent.downloadRate ?? 0 },
  { id: 'up', label: N('Upload speed'), key: (torrent) => torrent.uploadRate ?? 0 },
  { id: 'eta', label: N('Time Remaining'), key: (torrent) => torrent.eta ?? Infinity },
  { id: 'ratio', label: N('Ratio'), key: (torrent) => torrent.ratio ?? 0 },
];

function normalized(text) {
  return String(text ?? '').normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase();
}

export function mount(app, container, route) {
  const actions = transferActions(app);
  const view = {
    filter: choice('filter', 'all'),
    sort: choice('sort', { by: 'queue', ascending: true }),
    group: null,
    search: '',
    selecting: false,
    selected: new Set(),
    anchor: null,
    current: route.parts[0] ?? null,
  };
  if (!FILTERS.some((filter) => filter.id === view.filter)) view.filter = 'all';
  if (!SORTS.some((sort) => sort.id === view.sort?.by)) view.sort = { by: 'queue', ascending: true };

  const open = (torrent) => app.navigate(`transfers/${encodeURIComponent(torrent.id)}`);
  const torrents = () => app.store.value('update')?.torrents ?? [];
  const byId = () => new Map(torrents().map((torrent) => [torrent.id, torrent]));

  // The heading and its tools.
  const count = h('p', { class: 'quiet' });
  const selectButton = button(t('Select'), { icon: 'select', onClick: () => setSelecting(!view.selecting), attrs: { 'aria-pressed': 'false' } });
  const sortButton = menuButton(t('Sort By'), () => sortMenu(), { icon: 'sort' });
  const allButton = menuButton(t('Resume or pause all'), () => [
    app.can('torrent.resumeAll') ? { label: t('Resume All'), icon: 'play', onSelect: () => app.act('torrent.resumeAll') } : null,
    app.can('torrent.pauseAll') ? { label: t('Pause All'), icon: 'pause', onSelect: () => app.act('torrent.pauseAll') } : null,
  ].filter(Boolean), { icon: 'more' });
  allButton.hidden = !app.can('torrent.resumeAll') && !app.can('torrent.pauseAll');
  const head = h('div', { class: 'screen-head' }, h('h1', { text: t('Transfers') }), selectButton, sortButton, allButton);

  const searchInput = h('input', { type: 'search', placeholder: t('Search Transfers'), autocomplete: 'off', spellcheck: false, attrs: { 'aria-label': t('Search Transfers'), 'data-search': '' } });
  searchInput.addEventListener('input', () => {
    view.search = normalized(searchInput.value.trim());
    refresh();
  });
  const groupSelect = h('select', { attrs: { 'aria-label': t('Filters') } });
  groupSelect.addEventListener('change', () => {
    view.group = groupSelect.value || null;
    refresh();
  });
  const chips = h('div', { class: 'chips', attrs: { role: 'group', 'aria-label': t('Filters') } });
  const chipButtons = new Map();
  for (const filter of FILTERS) {
    const chip = h('button', { type: 'button', class: 'chip', attrs: { 'aria-pressed': String(filter.id === view.filter) } }, h('span', { text: t(filter.label) }), h('span', { class: 'chip-count' }));
    chip.addEventListener('click', () => {
      view.filter = filter.id;
      choose('filter', filter.id);
      for (const [id, other] of chipButtons) setAttr(other, 'aria-pressed', String(id === filter.id));
      refresh();
    });
    chipButtons.set(filter.id, chip);
    chips.append(chip);
  }
  const tools = h('div', { class: 'tools' }, h('div', { class: 'search' }, icon('search'), searchInput), groupSelect);

  const waiting = h('div', { class: 'banner', hidden: true, dataset: { kind: 'warning' }, attrs: { role: 'status' } });
  const listId = uid('transfers');
  const list = h('ul', { class: 'list', id: listId, attrs: { 'aria-label': t('Transfers') } });
  const emptyBox = h('div', { hidden: true });

  // The row at the bottom: the speeds and +, or what's chosen and what to do with it.
  const down = h('span', { class: 'down' });
  const up = h('span', { class: 'up' });
  const alternative = h('span', { class: 'badge', hidden: true, text: t('Alternative Speeds') });
  const speeds = h('div', { class: 'speeds', attrs: { role: 'group', 'aria-label': t('Speeds') } }, down, up, alternative);
  const selectionCount = h('span', { class: 'selection-count', hidden: true, attrs: { 'aria-live': 'polite' } });
  const selectionActions = h('div', { class: 'button-row', hidden: true });
  const addRound = button(t('Add'), { icon: 'plus', quiet: true, kind: 'round', onClick: () => openAdd(app, {}) });
  addRound.classList.add('button-round');
  addRound.hidden = !['torrent.addMagnet', 'torrent.add', 'media.add', 'web.add'].some((method) => app.can(method));
  const bottom = h('div', { class: 'bottom-row' }, speeds, selectionCount, selectionActions, addRound);

  container.replaceChildren(head, count, tools, chips, waiting, list, emptyBox, bottom);

  const cards = new Map();
  let order = [];

  function setSelecting(on) {
    view.selecting = on;
    if (!on) view.selected.clear();
    list.classList.toggle('selecting', on);
    setAttr(selectButton, 'aria-pressed', String(on));
    setText(selectButton.querySelector('.button-label'), on ? t('Done') : t('Select'));
    for (const card of cards.values()) card.setSelected(view.selected.has(card.id));
    updateSelection();
  }

  function toggleSelected(id, { range = false } = {}) {
    if (!view.selecting) setSelecting(true);
    if (range && view.anchor && order.includes(view.anchor)) {
      const from = order.indexOf(view.anchor);
      const to = order.indexOf(id);
      const [start, end] = from < to ? [from, to] : [to, from];
      for (const each of order.slice(start, end + 1)) view.selected.add(each);
    } else if (view.selected.has(id)) {
      view.selected.delete(id);
    } else {
      view.selected.add(id);
    }
    view.anchor = id;
    for (const card of cards.values()) card.setSelected(view.selected.has(card.id));
    updateSelection();
  }

  function selectAll() {
    if (!view.selecting) setSelecting(true);
    for (const id of order) view.selected.add(id);
    for (const card of cards.values()) card.setSelected(view.selected.has(card.id));
    updateSelection();
    announce(t('%lld selected', view.selected.size));
  }

  function selectedTorrents() {
    const all = byId();
    return [...view.selected].map((id) => all.get(id)).filter(Boolean);
  }

  // The selection's buttons are made once and only enabled or not, so the focus stays on them while updates come.
  const chosenIds = () => selectedTorrents().map((torrent) => torrent.id);
  const selectionButtons = [
    button(t('Select All'), { icon: 'check', quiet: true, onClick: selectAll }),
    app.can('torrent.resume') ? button(t('Resume'), { icon: 'play', quiet: true, onClick: () => actions.resume(chosenIds()) }) : null,
    app.can('torrent.pause') ? button(t('Pause'), { icon: 'pause', quiet: true, onClick: () => actions.pause(chosenIds()) }) : null,
    app.can('torrent.remove') ? button(t('Remove'), { icon: 'trash', quiet: true, onClick: async () => { if (await actions.remove(chosenIds())) setSelecting(false); } }) : null,
    menuButton(t('More'), () => transferMenu(app, actions, selectedTorrents())),
  ].filter(Boolean);
  selectionActions.append(...selectionButtons);

  function updateSelection() {
    speeds.hidden = view.selecting;
    addRound.hidden = view.selecting || !['torrent.addMagnet', 'torrent.add', 'media.add', 'web.add'].some((method) => app.can(method));
    selectionCount.hidden = !view.selecting;
    selectionActions.hidden = !view.selecting;
    setText(selectionCount, view.selected.size === 1 ? t('1 selected') : t('%lld selected', view.selected.size));
    const none = view.selecting ? selectedTorrents().length === 0 : true;
    for (const each of selectionButtons.slice(1)) each.disabled = none;
  }

  function sortMenu() {
    const items = SORTS.map((sort) => ({
      label: t(sort.label),
      checked: view.sort.by === sort.id,
      onSelect: () => {
        view.sort = { by: sort.id, ascending: view.sort.by === sort.id ? !view.sort.ascending : sort.id === 'queue' || sort.id === 'name' || sort.id === 'eta' };
        choose('sort', view.sort);
        refresh();
      },
    }));
    items.push(null, {
      label: view.sort.ascending ? t('Ascending') : t('Descending'),
      icon: view.sort.ascending ? 'arrowUp' : 'arrowDown',
      onSelect: () => {
        view.sort = { ...view.sort, ascending: !view.sort.ascending };
        choose('sort', view.sort);
        refresh();
      },
    });
    return items;
  }

  function makeCard(torrent) {
    const id = torrent.id;
    const titleId = uid('title');
    const statusId = uid('status');
    const item = h('li', { class: 'card', tabIndex: -1, dataset: { id }, attrs: { 'aria-labelledby': titleId, 'aria-describedby': statusId } });
    const pick = h('input', { type: 'checkbox', attrs: { 'aria-labelledby': titleId } });
    pick.addEventListener('click', (event) => {
      toggleSelected(id, { range: event.shiftKey });
    });
    const title = h('button', { type: 'button', id: titleId });
    title.addEventListener('click', (event) => {
      if (view.selecting || event.shiftKey || event.metaKey || event.ctrlKey) {
        toggleSelected(id, { range: event.shiftKey });
        return;
      }
      open(currentTorrent());
    });
    const status = h('p', { class: 'card-status', id: statusId });
    const bar = progress(t('Progress'));
    const size = h('span');
    const downRate = h('span', { class: 'down' });
    const upRate = h('span', { class: 'up' });
    const eta = h('span');
    const peers = h('span');
    const ratio = h('span');
    const numbers = h('p', { class: 'card-numbers' }, size, downRate, upRate, eta, peers, ratio);
    const toggleButton = button(t('Pause'), { icon: 'pause', quiet: true });
    toggleButton.addEventListener('click', () => {
      const now = currentTorrent();
      if (isResting(now)) actions.resume([id]);
      else actions.pause([id]);
    });
    const more = menuButton(t('More'), () => transferMenu(app, actions, [currentTorrent()], { open }));
    // Every card's menu has the same words, so each says which transfer it's for.
    more.setAttribute('aria-describedby', titleId);
    const actionsBox = h('div', { class: 'card-actions' }, toggleButton, more);
    item.append(h('div', { class: 'card-pick' }, pick), h('div', { class: 'card-title' }, title), status, actionsBox, bar, numbers);

    let shown = null;
    const currentTorrent = () => byId().get(id) ?? shown;
    const card = {
      id,
      element: item,
      update(next) {
        if (next === shown) return;
        shown = next;
        setText(title, next.name || t('Fetching Metadata'));
        const state = statusOf(next);
        setText(status, state.text);
        status.dataset.kind = state.kind;
        const kind = progressKind(next);
        bar.update(shownProgress(next), kind, { indeterminate: next.activity === 'fetchingMetadata' });
        const n = numbersOf(next);
        setText(size, n.size);
        setText(downRate, n.down);
        setText(upRate, n.up);
        setText(eta, n.eta);
        setText(peers, n.peers);
        setText(ratio, n.ratio);
        const resting = isResting(next);
        const canToggle = app.can(resting ? 'torrent.resume' : 'torrent.pause');
        toggleButton.hidden = !canToggle;
        const label = resting ? t('Resume %@', next.name) : t('Pause %@', next.name);
        setAttr(toggleButton, 'aria-label', label);
        setAttr(toggleButton, 'title', resting ? t('Resume') : t('Pause'));
        const path = toggleButton.querySelector('path');
        path.setAttribute('d', resting ? 'M8 5.5v13l11-6.5z' : 'M9 6v12M15 6v12');
        path.setAttribute('fill', resting ? 'currentColor' : 'none');
        path.setAttribute('stroke', resting ? 'none' : 'currentColor');
      },
      setSelected(on) {
        pick.checked = on;
        item.classList.toggle('is-chosen', view.selecting && on);
      },
    };
    card.update(torrent);
    card.setSelected(view.selected.has(id));
    return card;
  }

  function visible(all) {
    const filter = FILTERS.find((item) => item.id === view.filter) ?? FILTERS[0];
    const colon = view.group ? view.group.indexOf(':') : -1;
    const kind = colon > 0 ? view.group.slice(0, colon) : null;
    const value = colon > 0 ? view.group.slice(colon + 1) : null;
    const matches = (torrent) => {
      if (!filter.test(torrent)) return false;
      if (kind === 'label' && !(torrent.labels ?? []).includes(value)) return false;
      if (kind === 'tracker' && !(torrent.trackerHosts ?? []).includes(value)) return false;
      if (kind === 'category' && (torrent.category ?? '') !== value) return false;
      if (view.search) {
        const haystack = normalized(`${torrent.name} ${(torrent.labels ?? []).join(' ')}`);
        if (!view.search.split(/\s+/).every((word) => haystack.includes(word))) return false;
      }
      return true;
    };
    const sort = SORTS.find((item) => item.id === view.sort.by) ?? SORTS[0];
    const direction = view.sort.ascending ? 1 : -1;
    return all.filter(matches).sort((a, b) => {
      const result = sort.text ? compareText(sort.key(a), sort.key(b)) : sort.key(a) - sort.key(b);
      return (Number.isNaN(result) ? 0 : result) * direction || compareText(a.name, b.name);
    });
  }

  let groupsShown = null;
  function updateGroups(state) {
    const labels = state?.labels ?? [];
    const trackers = state?.trackers ?? [];
    const categories = app.store.value('settings')?.categories?.categories ?? [];
    // Compared by what the options say, inside their groups too, so a new label, tracker or count shows; the options are only
    // made again then, and the list keeps its focus.
    const signature = JSON.stringify([labels.map((label) => [label.name, label.count]), categories.map((category) => [category.id, category.name]), trackers.map((tracker) => [tracker.host, tracker.count])]);
    if (groupsShown !== signature) {
      const options = [h('option', { value: '', text: t('Everything') })];
      if (labels.length) options.push(h('optgroup', { label: t('Labels') }, ...labels.map((label) => h('option', { value: `label:${label.name}`, text: `${label.name} (${label.count ?? 0})` }))));
      if (categories.length) options.push(h('optgroup', { label: t('Categories') }, ...categories.map((category) => h('option', { value: `category:${category.id}`, text: category.name }))));
      if (trackers.length) options.push(h('optgroup', { label: t('Trackers') }, ...trackers.map((tracker) => h('option', { value: `tracker:${tracker.host}`, text: `${tracker.host} (${tracker.count ?? 0})` }))));
      groupSelect.replaceChildren(...options);
      groupsShown = signature;
      groupSelect.value = view.group ?? '';
      if (groupSelect.value !== (view.group ?? '')) view.group = null;
    }
    groupSelect.hidden = !labels.length && !categories.length && !trackers.length;
  }

  function refresh() {
    const state = app.store.value('update');
    const all = state?.torrents ?? [];
    const statistics = state?.statistics ?? {};
    updateGroups(state);
    for (const filter of FILTERS) setText(chipButtons.get(filter.id).querySelector('.chip-count'), String(all.filter(filter.test).length));
    setText(down, `↓ ${speed(statistics.downloadRate ?? 0)}`);
    setText(up, `↑ ${speed(statistics.uploadRate ?? 0)}`);
    setAttr(speeds, 'aria-label', t('Downloading at %@, uploading at %@', speed(statistics.downloadRate ?? 0), speed(statistics.uploadRate ?? 0)));
    alternative.hidden = !statistics.alternativeSpeedsActive;
    waiting.hidden = !statistics.waiting?.message;
    setText(waiting, statistics.waiting?.message ?? '');

    const shown = visible(all);
    setText(count, state ? t('Transfers: %lld', all.length) : '');
    const ids = shown.map((torrent) => torrent.id);
    const seen = new Set(ids);
    for (const [id, card] of cards) {
      if (!seen.has(id)) {
        card.element.remove();
        cards.delete(id);
        view.selected.delete(id);
      }
    }
    for (const torrent of shown) {
      const card = cards.get(torrent.id);
      if (card) card.update(torrent);
      else cards.set(torrent.id, makeCard(torrent));
    }
    const sameOrder = ids.length === order.length && ids.every((id, i) => id === order[i]);
    if (!sameOrder) {
      // Only the cards that are out of place move, so focus and the scroll position stay where they are.
      let previous = null;
      for (const id of ids) {
        const element = cards.get(id).element;
        const expected = previous ? previous.nextSibling : list.firstChild;
        if (element !== expected) list.insertBefore(element, expected);
        previous = element;
      }
      order = ids;
    }
    markCurrent();
    const focusable = list.querySelector('.card[tabindex="0"]');
    if (!focusable && list.firstElementChild) list.firstElementChild.tabIndex = 0;

    emptyBox.hidden = state ? shown.length > 0 : false;
    // What the empty screen says is only made again when it says something else, so its button keeps the focus.
    const emptyKind = !state ? 'loading' : shown.length ? 'none' : all.length ? 'filtered' : 'empty';
    if (emptyKind === emptyBox.dataset.kind) {
      if (view.selecting) updateSelection();
      return;
    }
    emptyBox.dataset.kind = emptyKind;
    if (!shown.length && state) {
      const addHere = ['torrent.addMagnet', 'torrent.add'].some((method) => app.can(method));
      emptyBox.replaceChildren(
        all.length
          ? empty('search', t('Nothing Here'), t('No transfers fit the filter.'), button(t('Show All'), { onClick: () => { view.filter = 'all'; view.group = null; view.search = ''; searchInput.value = ''; groupSelect.value = ''; for (const [id, chip] of chipButtons) setAttr(chip, 'aria-pressed', String(id === 'all')); refresh(); } }))
          : empty('transfers', t('No Transfers'), addHere ? t('Add a magnet link or a torrent file to start.') : t('Transfers that are added on the server appear here.'), addHere ? button(t('Add Transfer'), { kind: 'prominent', icon: 'plus', onClick: () => openAdd(app, {}) }) : null),
      );
    } else if (!state) {
      emptyBox.replaceChildren(empty('transfers', t('Loading…'), null));
    }
    if (view.selecting) updateSelection();
  }

  function markCurrent() {
    for (const card of cards.values()) card.element.classList.toggle('is-current', card.id === view.current);
  }

  // The keyboard in the list: arrows move, Enter opens, Space pauses or chooses, Delete removes.
  list.addEventListener('keydown', (event) => {
    const item = event.target.closest?.('.card');
    if (!item || event.isComposing) return;
    const id = item.dataset.id;
    const move = (to) => {
      if (!to) return;
      event.preventDefault();
      item.tabIndex = -1;
      to.tabIndex = 0;
      to.focus();
    };
    const onCard = event.target === item;
    switch (event.key) {
      case 'ArrowDown':
        move(item.nextElementSibling);
        break;
      case 'ArrowUp':
        move(item.previousElementSibling);
        break;
      case 'Home':
        if (onCard) move(list.firstElementChild);
        break;
      case 'End':
        if (onCard) move(list.lastElementChild);
        break;
      case 'Enter':
        if (onCard) {
          event.preventDefault();
          if (view.selecting) toggleSelected(id);
          else open(byId().get(id));
        }
        break;
      case ' ':
        if (onCard) {
          event.preventDefault();
          if (view.selecting) toggleSelected(id, { range: event.shiftKey });
          else {
            const torrent = byId().get(id);
            if (torrent && app.can(isResting(torrent) ? 'torrent.resume' : 'torrent.pause')) (isResting(torrent) ? actions.resume : actions.pause)([id]);
          }
        }
        break;
      case 'Delete':
      case 'Backspace':
        if (onCard && app.can('torrent.remove')) {
          event.preventDefault();
          actions.remove(view.selecting && view.selected.size ? [...view.selected] : [id]);
        }
        break;
      case 'a':
      case 'A':
        if (event.metaKey || event.ctrlKey) {
          event.preventDefault();
          selectAll();
        }
        break;
      case 's':
      case 'S':
        if (!event.metaKey && !event.ctrlKey && !event.altKey) {
          event.preventDefault();
          setSelecting(!view.selecting);
        }
        break;
      case 'Escape':
        if (view.selecting) {
          event.preventDefault();
          setSelecting(false);
        }
        break;
      default:
    }
  });
  list.addEventListener('focusin', (event) => {
    const item = event.target.closest?.('.card');
    if (!item) return;
    for (const other of list.querySelectorAll('.card[tabindex="0"]')) if (other !== item) other.tabIndex = -1;
    item.tabIndex = 0;
  });
  // Before the page's own keys (capture), so Escape ends a selection before it closes a transfer's details.
  const onKey = (event) => {
    if (event.defaultPrevented || document.querySelector('dialog[open], .menu')) return;
    if (event.target instanceof Element && event.target.closest('input, textarea, select')) return;
    if ((event.key === 's' || event.key === 'S') && !event.metaKey && !event.ctrlKey && !event.altKey && !list.contains(event.target)) {
      event.preventDefault();
      setSelecting(!view.selecting);
    } else if (event.key === 'Escape' && view.selecting) {
      event.preventDefault();
      setSelecting(false);
    }
  };
  document.addEventListener('keydown', onKey, true);

  const stop = [app.store.subscribe('update', refresh), app.store.subscribe('settings', refresh)];
  refresh();

  return {
    update(next) {
      view.current = next.parts[0] ?? null;
      markCurrent();
    },
    unmount() {
      for (const unsubscribe of stop) unsubscribe();
      document.removeEventListener('keydown', onKey, true);
    },
  };
}

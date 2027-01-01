// The page's controls: sheets, menus, messages, progress, fields and switches, each with its name for screen readers and
// working with the keyboard alone.

import { h, icon, uid, setText, setAttr } from './dom.js';
import { t, percent } from './i18n.js';

/** A button with an icon and words; `quiet` buttons show only the icon and say the words to screen readers. */
export function button(label, { icon: name, onClick, kind = 'plain', quiet = false, disabled = false, attrs = {}, title } = {}) {
  const element = h(
    'button',
    { type: 'button', class: ['button', `button-${kind}`, quiet && 'button-icon'], disabled, on: onClick ? { click: onClick } : undefined, attrs: { ...attrs, 'aria-label': quiet ? label : attrs['aria-label'] }, title: title ?? (quiet ? label : undefined) },
    name ? icon(name) : null,
    quiet ? null : h('span', { class: 'button-label', text: label }),
  );
  return element;
}

// Whatever opens a sheet gets the focus back when it closes.
const openers = new WeakMap();

/**
 * A sheet over the page (a modal dialog): the title, the content, and buttons at the end. Closes with Escape, its close
 * button and `close()`. Resolves `closed` with the value it closed with.
 */
export function sheet({ title, content = [], actions = [], wide = false, onClose, label } = {}) {
  const titleId = uid('sheet-title');
  const dialog = h('dialog', { class: ['sheet', wide && 'sheet-wide'], attrs: { 'aria-labelledby': title ? titleId : undefined, 'aria-label': title ? undefined : label } });
  const body = h('div', { class: 'sheet-body' });
  let resolveClosed;
  const closed = new Promise((resolve) => {
    resolveClosed = resolve;
  });
  let value;
  const close = (result) => {
    value = result;
    if (dialog.open) dialog.close();
  };
  const header = h(
    'header',
    { class: 'sheet-header' },
    title ? h('h2', { id: titleId, class: 'sheet-title', text: title }) : null,
    button(t('Close'), { icon: 'close', quiet: true, onClick: () => close(undefined), attrs: { class: 'button button-plain button-icon sheet-close' } }),
  );
  const footer = h('footer', { class: 'sheet-actions' });
  dialog.append(header, body, footer);
  const fill = (children, buttons) => {
    body.replaceChildren(...[children].flat().filter(Boolean));
    footer.replaceChildren(...[buttons].flat().filter(Boolean));
    footer.hidden = footer.childElementCount === 0;
  };
  fill(content, actions);
  dialog.addEventListener('close', () => {
    dialog.remove();
    onClose?.(value);
    resolveClosed(value);
    const opener = openers.get(dialog);
    if (opener?.isConnected) opener.focus();
  });
  const outside = (event) => {
    if (event.target !== dialog) return false;
    const box = dialog.getBoundingClientRect();
    return event.clientX < box.left || event.clientX > box.right || event.clientY < box.top || event.clientY > box.bottom;
  };
  let pressedOutside = false;
  dialog.addEventListener('pointerdown', (event) => {
    pressedOutside = outside(event);
  });
  dialog.addEventListener('click', (event) => {
    // A press and release on the backdrop closes the sheet like Escape; selecting text that ends there doesn't.
    if (pressedOutside && outside(event)) close(undefined);
    pressedOutside = false;
  });
  openers.set(dialog, document.activeElement);
  document.body.append(dialog);
  dialog.showModal();
  let first = body.querySelector('[autofocus], input:not([type=hidden]), select, textarea, button');
  // A choice that isn't the chosen one would be chosen by Space, so the chosen one of its group takes the focus.
  if (first?.type === 'radio' && !first.checked) first = body.querySelector(`input[type=radio][name="${CSS.escape(first.name)}"]:checked`) ?? first;
  (first ?? dialog).focus?.();
  return { dialog, body, footer, close, closed, fill, setTitle: (text) => setText(header.querySelector('h2') ?? header, text) };
}

/** Asks before something that can't be undone. Resolves to true for yes. */
export function confirm({ title, message, yes, no = t('Cancel'), destructive = false }) {
  return new Promise((resolve) => {
    let answer = false;
    const view = sheet({
      title,
      content: message ? h('p', { class: 'sheet-message', text: message }) : null,
      actions: [
        button(no, { onClick: () => view.close(false) }),
        button(yes, { kind: destructive ? 'destructive' : 'prominent', onClick: () => { answer = true; view.close(true); }, attrs: { autofocus: destructive ? undefined : true } }),
      ],
      onClose: () => resolve(answer),
    });
  });
}

/** Asks for one line of text. Resolves to the text, or null when cancelled. `check` gives the words of a mistake, or null. */
export function ask({ title, label, value = '', placeholder = '', yes = t('Done'), check, type = 'text', inputMode, autocomplete = 'off', allowEmpty = false }) {
  return new Promise((resolve) => {
    let answer = null;
    const input = h('input', { type, value, placeholder, autocomplete, inputMode, spellcheck: false, attrs: { autofocus: true } });
    const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
    const form = h('form', { class: 'form', on: { submit: (event) => {
      event.preventDefault();
      const text = input.value.trim();
      const mistake = text || allowEmpty ? check?.(text) ?? null : t('This can’t be empty.');
      if (mistake) {
        setText(problem, mistake);
        input.setAttribute('aria-invalid', 'true');
        input.focus();
        return;
      }
      answer = text;
      view.close(text);
    } } }, field(label, input), problem, h('button', { type: 'submit', hidden: true }));
    // The page says what's wrong in its own words, in the person's language, not the browser's.
    form.noValidate = true;
    const view = sheet({
      title,
      content: form,
      // Safari before 16 has no requestSubmit; the form's own hidden button does the same there.
      actions: [button(t('Cancel'), { onClick: () => view.close(null) }), button(yes, { kind: 'prominent', onClick: () => (form.requestSubmit ? form.requestSubmit() : form.querySelector('[type=submit]')?.click()) })],
      onClose: () => resolve(answer),
    });
  });
}

/** A label with its control, and words below it. */
export function field(label, control, hint) {
  const id = control.id || uid('field');
  control.id = id;
  const hintElement = hint ? h('p', { class: 'field-hint', id: `${id}-hint`, text: hint }) : null;
  if (hintElement) control.setAttribute('aria-describedby', hintElement.id);
  // A label only names form controls; a group of choices is named by the label's text instead.
  if (control.getAttribute('role') === 'radiogroup') {
    const labelId = `${id}-label`;
    control.setAttribute('aria-labelledby', labelId);
    control.removeAttribute('aria-label');
    return h('div', { class: 'field' }, h('span', { class: 'field-label', id: labelId, text: label }), control, hintElement);
  }
  return h('div', { class: 'field' }, h('label', { class: 'field-label', htmlFor: id, text: label }), control, hintElement);
}

/** A switch: a checkbox that says on or off. */
export function toggle(label, checked, onChange, { disabled = false, hint } = {}) {
  const input = h('input', { type: 'checkbox', checked, disabled, attrs: { role: 'switch' }, on: { change: () => onChange(input.checked, input) } });
  const id = uid('switch');
  input.id = id;
  const hintElement = hint ? h('span', { class: 'field-hint', id: `${id}-hint`, text: hint }) : null;
  if (hintElement) input.setAttribute('aria-describedby', hintElement.id);
  return h('div', { class: 'toggle' }, h('span', { class: 'toggle-label' }, h('label', { htmlFor: id, text: label }), hintElement), input);
}

/** Choices side by side, of which one is chosen: a group of radio buttons that the arrow keys move through. */
export function segmented(label, options, value, onChange) {
  const name = uid('segment');
  const group = h('div', { class: 'segmented', attrs: { role: 'radiogroup', 'aria-label': label } });
  for (const option of options) {
    const input = h('input', { type: 'radio', name, value: option.value, checked: option.value === value, id: uid('segment-option'), on: { change: () => onChange(option.value) } });
    group.append(h('span', { class: 'segment' }, input, h('label', { htmlFor: input.id, text: option.label })));
  }
  return group;
}

/** A list to choose from: a native select, which every system's screen reader knows. */
export function choices(options, value, onChange, { label, disabled = false } = {}) {
  const select = h('select', { disabled, attrs: { 'aria-label': label }, on: { change: () => onChange(select.value) } });
  for (const option of options) select.append(h('option', { value: option.value, text: option.label, selected: option.value === value }));
  return select;
}

/** A bar that fills; `kind` is the colour of what it stands for: download, upload, checking, warning, error or resting. */
export function progress(label) {
  const fill = h('div', { class: 'progress-fill' });
  const bar = h('div', { class: 'progress', attrs: { role: 'progressbar', 'aria-label': label, 'aria-valuemin': '0', 'aria-valuemax': '100' } }, fill);
  bar.update = (fraction, kind = 'download', { indeterminate = false } = {}) => {
    const value = Math.min(1, Math.max(0, Number(fraction) || 0));
    bar.dataset.kind = kind;
    bar.classList.toggle('progress-indeterminate', indeterminate);
    fill.style.setProperty('--value', String(value));
    if (indeterminate) {
      setAttr(bar, 'aria-valuenow', null);
      setAttr(bar, 'aria-valuetext', null);
    } else {
      setAttr(bar, 'aria-valuenow', String(Math.round(value * 100)));
      setAttr(bar, 'aria-valuetext', percent(value));
    }
  };
  return bar;
}

let menuOpen = null;

/**
 * A menu for a button: items {label, icon, onSelect, destructive, disabled, checked} and null for a line between groups.
 * Arrow keys move, Enter chooses, Escape closes, and the focus goes back to the button.
 */
export function menu(anchor, items) {
  menuOpen?.close();
  if (!items.some((item) => item && !item.disabled)) return null;
  const list = h('div', { class: 'menu', attrs: { role: 'menu', 'aria-label': anchor.getAttribute('aria-label') ?? anchor.textContent } });
  const entries = [];
  for (const item of items) {
    if (!item) {
      if (list.lastChild && !list.lastChild.classList.contains('menu-separator')) list.append(h('div', { class: 'menu-separator', attrs: { role: 'separator' } }));
      continue;
    }
    const role = item.checked === undefined ? 'menuitem' : 'menuitemcheckbox';
    const entry = h(
      'button',
      { type: 'button', class: ['menu-item', item.destructive && 'menu-item-destructive'], tabIndex: -1, attrs: { role, 'aria-disabled': item.disabled ? 'true' : undefined, 'aria-checked': item.checked === undefined ? undefined : String(Boolean(item.checked)) }, on: { click: () => { if (item.disabled) return; close(); item.onSelect?.(); } } },
      item.checked === undefined ? icon(item.icon ?? 'chevronRight') : icon(item.checked ? 'check' : 'more'),
      h('span', { text: item.label }),
    );
    if (item.checked === false) entry.querySelector('svg').classList.add('icon-hidden');
    if (!item.icon && item.checked === undefined) entry.querySelector('svg').classList.add('icon-hidden');
    entries.push(entry);
    list.append(entry);
  }
  while (list.lastChild?.classList.contains('menu-separator')) list.lastChild.remove();
  const scrim = h('div', { class: 'menu-scrim', on: { click: () => close() } });
  document.body.append(scrim, list);
  const box = anchor.getBoundingClientRect();
  const width = Math.min(320, window.innerWidth - 16);
  list.style.setProperty('--menu-width', `${width}px`);
  const left = Math.max(8, Math.min(box.right - width, window.innerWidth - width - 8));
  list.style.setProperty('--menu-left', `${left}px`);
  const height = list.getBoundingClientRect().height;
  const below = box.bottom + 4 + height <= window.innerHeight - 8;
  list.style.setProperty('--menu-top', `${below ? box.bottom + 4 : Math.max(8, box.top - 4 - height)}px`);
  anchor.setAttribute('aria-expanded', 'true');
  // Items that can't be chosen are still read out, so the arrows reach them too.
  const enabled = () => entries;
  const focusAt = (index) => {
    const usable = enabled();
    if (usable.length) usable[(index + usable.length) % usable.length].focus();
  };
  const onKey = (event) => {
    const usable = enabled();
    const index = usable.indexOf(document.activeElement);
    switch (event.key) {
      case 'ArrowDown': event.preventDefault(); focusAt(index + 1); break;
      case 'ArrowUp': event.preventDefault(); focusAt(index - 1); break;
      case 'Home': event.preventDefault(); focusAt(0); break;
      case 'End': event.preventDefault(); focusAt(usable.length - 1); break;
      case 'Escape': event.preventDefault(); event.stopPropagation(); close(); break;
      case 'Tab': event.preventDefault(); close(); break;
      default:
        if (event.key.length === 1) {
          const letter = event.key.toLowerCase();
          const found = usable.findIndex((entry, i) => i > index && entry.textContent.trim().toLowerCase().startsWith(letter));
          if (found >= 0) usable[found].focus();
        }
    }
  };
  document.addEventListener('keydown', onKey, true);
  const close = () => {
    if (menuOpen !== handle) return;
    menuOpen = null;
    document.removeEventListener('keydown', onKey, true);
    list.remove();
    scrim.remove();
    anchor.setAttribute('aria-expanded', 'false');
    if (anchor.isConnected) anchor.focus();
  };
  const handle = { close };
  menuOpen = handle;
  focusAt(entries.findIndex((entry) => entry.getAttribute('aria-disabled') !== 'true'));
  return handle;
}

/** Closes the open menu and every sheet, such as when the session ended. */
export function closeEverything() {
  menuOpen?.close();
  for (const dialog of document.querySelectorAll('dialog[open]')) dialog.close();
}

/** Draws a part of a screen again and puts the focus back on the same control, found by its name and place. */
export function keepFocus(container, redraw) {
  const focused = document.activeElement;
  let identity = null;
  if (focused && focused !== container && container.contains(focused)) {
    const name = (element) => element.getAttribute('aria-label') || element.getAttribute('title') || element.textContent.trim().slice(0, 80);
    const same = [...container.querySelectorAll(focused.tagName)].filter((element) => name(element) === name(focused));
    identity = { tag: focused.tagName, name: name(focused), index: same.indexOf(focused), find: (root) => [...root.querySelectorAll(focused.tagName)].filter((element) => name(element) === identity.name) };
  }
  redraw();
  if (!identity || container.contains(document.activeElement)) return;
  const matches = identity.find(container);
  (matches[identity.index] ?? matches[0])?.focus({ preventScroll: true });
}

/** A button that opens a menu, which it describes to screen readers. */
export function menuButton(label, items, { icon: name = 'more', quiet = true, kind = 'plain' } = {}) {
  const element = button(label, { icon: name, quiet, kind, attrs: { 'aria-haspopup': 'menu', 'aria-expanded': 'false' } });
  element.addEventListener('click', () => menu(element, typeof items === 'function' ? items() : items));
  return element;
}

let toastArea = null;

/** A short message at the bottom, read out by screen readers. `action` {label, onSelect} offers one thing to do. */
// What's behind a sheet can't be seen, touched or read, so messages go into the sheet that's open.
function topSheet() {
  return [...document.querySelectorAll('dialog[open]')].at(-1) ?? null;
}

export function toast(message, { kind = 'info', action, duration = 6_000, lasts = false } = {}) {
  toastArea ??= document.getElementById('toasts');
  const sheetOpen = topSheet();
  let area = toastArea, isNew = false;
  if (sheetOpen) {
    area = sheetOpen.querySelector(':scope > .toasts');
    if (!area) {
      area = h('div', { class: 'toasts toasts-sheet', attrs: { role: 'status', 'aria-live': 'polite' } });
      sheetOpen.append(area);
      isNew = true;
    }
  }
  // One that `lasts`, such as while files move, stays until it's closed, and its words change with what it says.
  if (!area) return { update: () => {}, close: () => {} };
  const words = h('p', { text: message });
  const item = h('div', { class: ['toast', `toast-${kind}`], attrs: { role: kind === 'error' ? 'alert' : undefined } }, icon(kind === 'error' ? 'warning' : kind === 'success' ? 'check' : 'info'), words);
  if (action) item.append(button(action.label, { kind: 'plain', onClick: () => { action.onSelect(); remove(); } }));
  item.append(button(t('Dismiss'), { icon: 'close', quiet: true, onClick: () => remove() }));
  let timer = null, isClosed = false;
  const remove = () => {
    isClosed = true;
    clearTimeout(timer);
    item.remove();
  };
  const start = () => {
    clearTimeout(timer);
    if (!lasts) timer = setTimeout(remove, duration);
  };
  // It stays while the pointer or the focus is on it, so there's time to read it.
  item.addEventListener('pointerenter', () => clearTimeout(timer));
  item.addEventListener('pointerleave', start);
  item.addEventListener('focusin', () => clearTimeout(timer));
  item.addEventListener('focusout', start);
  while (area.childElementCount >= 3) area.firstElementChild.remove();
  // Screen readers only hear what changes in a region they already know, so a new one gets its first message a moment later.
  if (isNew) {
    setTimeout(() => {
      if (isClosed) return;
      area.append(item);
      start();
    }, 150);
  } else {
    area.append(item);
    start();
  }
  return { update: (text) => setText(words, text), close: remove };
}

let announcer = null;
let lastAnnouncement = 0;

/** Tells screen readers something without moving the focus. `polite` waits for a pause; changes come at most every few seconds. */
export function announce(text, { urgent = false, rare = false } = {}) {
  const now = Date.now();
  if (rare && now - lastAnnouncement < 10_000) return;
  lastAnnouncement = now;
  announcer ??= { polite: document.getElementById('announcer'), urgent: document.getElementById('alerts') };
  let region = urgent ? announcer.urgent : announcer.polite;
  const sheetOpen = topSheet();
  if (sheetOpen) {
    const kind = urgent ? 'assertive' : 'polite';
    region = sheetOpen.querySelector(`:scope > .visually-hidden[aria-live="${kind}"]`);
    if (!region) {
      region = h('div', { class: 'visually-hidden', attrs: { 'aria-live': kind, 'aria-atomic': 'true' } });
      sheetOpen.append(region);
    }
  }
  if (!region) return;
  region.textContent = '';
  // A new text node after a moment is read even when the words are the same as before.
  setTimeout(() => {
    region.textContent = text;
  }, 60);
}

/** A screen without content yet, centred in the free space. */
export function empty(name, title, message, ...actions) {
  return h('div', { class: 'empty' }, icon(name), h('h3', { text: title }), message ? h('p', { text: message }) : null, actions.length ? h('div', { class: 'empty-actions' }, ...actions) : null);
}

/** A group of rows with a title, like the apps' cards. */
export function group(title, ...rows) {
  const titleId = title ? uid('group') : null;
  // A group, not a landmark: a page has many of them.
  return h('div', { class: 'group', attrs: { role: 'group', 'aria-labelledby': titleId } }, title ? h('h3', { class: 'group-title', id: titleId, text: title }) : null, h('div', { class: 'group-rows' }, ...rows));
}

/** One row: a name and its value. */
export function row(label, value, ...extra) {
  return h('div', { class: 'row' }, h('span', { class: 'row-label', text: label }), h('span', { class: 'row-value', text: value ?? '' }), ...extra);
}

/** A note that says plainly what can't be done from afar. */
export function notHere(text) {
  return h('p', { class: 'not-here' }, icon('lock'), h('span', { text }));
}

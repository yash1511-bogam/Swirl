// A server's watched folders: the folders it looks into for torrent files and magnet links, what each one did last (the
// state `watchedFolders`), and, for devices that manage, adding, changing and removing them. They're the setting
// `watchedFolders` (WatchedFolderSettings), sent whole with settings.set; the server checks that every path in it is one of
// the folders other devices may name.

import { h, uid } from '../dom.js';
import { t, relative, number } from '../i18n.js';
import { button, toggle, choices, group, field, confirm, sheet } from '../ui.js';
import { pageFrame, live, changeSetting, onlyManagers, problemLine, say, isServerPath } from './server-common.js';

const AFTERWARDS = ['leave', 'delete', 'move'];

/** The last part of a path, which a folder is called by. */
export function folderName(path) {
  const parts = String(path ?? '').split('/').filter(Boolean);
  return parts.at(-1) ?? '/';
}

/** A watched folder from the editor's form, keeping what the form doesn't show, such as another system's way to find it. */
export function folderFrom(form, existing) {
  const path = form.path.trim();
  const folder = { ...(existing ?? { id: crypto.randomUUID(), isEnabled: true }), name: form.name.trim() || folderName(path), path };
  folder.includesSubfolders = Boolean(form.includesSubfolders);
  folder.addsPaused = Boolean(form.addsPaused);
  folder.afterwards = AFTERWARDS.includes(form.afterwards) ? form.afterwards : 'leave';
  if (form.category) folder.category = form.category;
  else delete folder.category;
  const moveTo = folder.afterwards === 'move' ? form.moveTo.trim() : '';
  if (moveTo) folder.moveTo = { name: folderName(moveTo), path: moveTo };
  else delete folder.moveTo;
  return folder;
}

/** What's wrong with the form, or null. */
export function folderProblem(form, folders, id) {
  const path = form.path.trim();
  if (!isServerPath(path)) return t('A folder on the server starts with “/”.');
  if (folders.some((folder) => folder.id !== id && folder.path === path)) return t('Swirl watches this folder already.');
  if (form.afterwards === 'move' && form.moveTo.trim() && !isServerPath(form.moveTo.trim())) return t('A folder on the server starts with “/”.');
  return null;
}

function afterwardsWords(value) {
  switch (value) {
    case 'delete':
      return t('Move the file to the Trash');
    case 'move':
      return t('Move the file to a folder');
    default:
      return t('Leave the file');
  }
}

export function mount(app, container) {
  const body = pageFrame(app, container, t('Watched Folders'));
  const canSet = app.can('settings.set');

  function folderLine(folder, status, categories) {
    const titleId = uid('watched');
    const category = folder.category ? categories.find((item) => item.id === folder.category)?.name ?? t('A category that was removed') : t('Chosen by the rules');
    const facts = [
      status?.lastLook ? t('Looked %@', relative(status.lastLook)) : null,
      status?.added ? t('Added: %lld', status.added) : null,
      status?.waiting ? `${t('Waiting')}: ${number(status.waiting)}` : null,
      category,
      afterwardsWords(folder.afterwards),
    ].filter(Boolean).join(' · ');
    const use = toggle(t('Watch this folder'), folder.isEnabled !== false, (on) => changeSetting(app, 'watchedFolders', (settings) => {
      const found = settings.folders.find((item) => item.id === folder.id);
      if (found) found.isEnabled = on;
    }), { disabled: !canSet });
    use.querySelector('input').setAttribute('aria-describedby', titleId);
    const tools = canSet
      ? [
          button(t('Edit…'), { icon: 'pencil', quiet: true, attrs: { 'aria-describedby': titleId }, onClick: () => editFolder(app, folder) }),
          button(t('Stop Watching'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': titleId }, onClick: async () => {
            if (!(await confirm({ title: t('Stop Watching'), message: folder.path ?? folder.name, yes: t('Stop Watching'), destructive: true }))) return;
            changeSetting(app, 'watchedFolders', (settings) => { settings.folders = settings.folders.filter((item) => item.id !== folder.id); });
          } }),
        ]
      : [];
    return h('div', { class: 'line' },
      h('div', { class: 'line-main' },
        h('p', { class: 'line-title', id: titleId, text: folder.name || folderName(folder.path) }),
        folder.path ? h('p', { class: 'line-sub mono', text: folder.path }) : h('p', { class: 'line-sub', text: t('Only on the device that chose it') }),
        h('p', { class: 'line-sub', text: facts }),
        status?.problem ? h('p', { class: 'line-sub field-problem', text: status.problem }) : null,
        status?.recent?.length ? h('p', { class: 'line-sub', text: `${t('Recently')}: ${status.recent.slice(0, 10).join(', ')}` }) : null,
        status?.setAside?.length ? h('ul', { class: 'reason-list' }, ...status.setAside.slice(0, 20).map((item) => h('li', { text: `${item.name}: ${item.reason}` }))) : null,
        status?.failures?.length ? h('ul', { class: 'reason-list' }, ...status.failures.slice(0, 20).map((text) => h('li', { text }))) : null,
        use),
      h('div', { class: 'line-actions' }, ...tools));
  }

  function draw() {
    const settings = app.store.value('settings');
    const watched = settings?.watchedFolders;
    if (!watched) return settings ? h('p', { class: 'quiet', text: t('This server can’t do that.') }) : h('p', { class: 'quiet', text: t('Loading…') });
    const state = app.store.value('watchedFolders') ?? {};
    const categories = settings.categories?.categories ?? [];
    const folders = watched.folders ?? [];
    return [
      onlyManagers(app, 'settings.set'),
      group(t('Watched Folders'),
        ...(folders.length ? folders.map((folder) => folderLine(folder, state.folders?.[folder.id], categories)) : [h('p', { class: 'line quiet', text: t('No watched folders yet.') })]),
        h('p', { class: 'field-hint', text: t('Swirl adds the torrent files and magnet links that appear in these folders while it runs, at once and also on network drives. Text files count when they have magnet links, one per line.') }),
        state.notAddedFolder ? h('p', { class: 'field-hint', text: t('Files that can’t be added go to “%@” in their folder, with a note that says why.', state.notAddedFolder) }) : null),
      canSet ? h('div', { class: 'tools' }, button(t('Add Folder…'), { icon: 'plus', onClick: () => editFolder(app, null) })) : null,
    ];
  }

  const view = live(app, body, ['settings', 'watchedFolders'], draw);
  return { unmount: () => view.stop() };
}

/** Adds a folder, or changes `existing`. The folder has to be one that other devices may name, which the server checks. */
function editFolder(app, existing) {
  const settings = app.store.value('settings') ?? {};
  const categories = settings.categories?.categories ?? [];
  const added = app.store.value('watchedFolders')?.addedFolder;
  const path = h('input', { type: 'text', value: existing?.path ?? '', spellcheck: false, autocomplete: 'off', placeholder: '/srv/torrents' });
  const name = h('input', { type: 'text', value: existing?.name ?? '', maxLength: 255, autocomplete: 'off', placeholder: t('Optional') });
  let category = existing?.category ?? '';
  const categoryChoice = choices([{ value: '', label: t('Chosen by the rules') }, ...categories.map((item) => ({ value: item.id, label: item.name }))], category, (value) => { category = value; }, { label: t('Category') });
  let includesSubfolders = Boolean(existing?.includesSubfolders), addsPaused = Boolean(existing?.addsPaused);
  let afterwards = AFTERWARDS.includes(existing?.afterwards) ? existing.afterwards : 'leave';
  const hint = h('p', { class: 'field-hint', attrs: { 'aria-live': 'polite' } });
  const moveTo = h('input', { type: 'text', value: existing?.moveTo?.path ?? '', spellcheck: false, autocomplete: 'off', placeholder: added ? t('A folder “%@” inside the watched one', added) : t('Optional') });
  const moveField = field(t('Move to'), moveTo);
  const explain = () => {
    moveField.hidden = afterwards !== 'move';
    say(hint, afterwards === 'delete'
      ? t('Once it’s added, the file goes to the Trash. On servers without a Trash, it’s deleted.')
      : afterwards === 'move' ? t('Once it’s added, the file moves there. A file of the same name is never replaced.') : t('Swirl remembers the file and doesn’t add it again, also after a restart.'));
  };
  const afterChoice = choices(AFTERWARDS.map((value) => ({ value, label: afterwardsWords(value) })), afterwards, (value) => {
    afterwards = value;
    explain();
  }, { label: t('Afterwards') });
  explain();
  const problem = problemLine();
  const view = sheet({
    title: existing ? t('Edit “%@”', existing.name || folderName(existing.path)) : t('Add Folder'),
    content: h('div', { class: 'form' },
      field(t('Folder on the server'), path, t('The folders other devices may use are set on the server.')),
      field(t('Name'), name),
      categories.length ? field(t('Category'), categoryChoice, t('The categories’ rules can also choose by the watched folder something came from.')) : null,
      toggle(t('Include subfolders'), includesSubfolders, (on) => { includesSubfolders = on; }),
      toggle(t('Add paused'), addsPaused, (on) => { addsPaused = on; }),
      field(t('Afterwards'), afterChoice),
      hint,
      moveField,
      problem),
    actions: [
      button(t('Cancel'), { onClick: () => view.close() }),
      button(t('Done'), { kind: 'prominent', onClick: async () => {
        const form = { path: path.value, name: name.value, category, includesSubfolders, addsPaused, afterwards, moveTo: moveTo.value };
        const folders = app.store.value('settings')?.watchedFolders?.folders ?? [];
        const mistake = folderProblem(form, folders, existing?.id);
        if (mistake) {
          say(problem, mistake);
          return;
        }
        const folder = folderFrom(form, existing);
        const result = await changeSetting(app, 'watchedFolders', (watched) => {
          const index = watched.folders.findIndex((item) => item.id === folder.id);
          if (index >= 0) watched.folders[index] = folder;
          else watched.folders.push(folder);
        });
        if (result.ok) view.close();
        else if (result.error) say(problem, app.errorText(result.error));
      } }),
    ],
  });
}

// Cloud: the server's connections, browsing their folders, playing what's there in the browser (the server streams it), new
// folders and deleting for devices that manage, and the uploads with their progress. A browser that manages also adds,
// changes, tests and removes connections there (connection.js), whose passwords and keys the server keeps.

import { h, icon, setText, uid } from '../dom.js';
import { t, bytes, date, percent, compareText } from '../i18n.js';
import { changeItems, withoutItems } from '../store.js';
import { button, progress, empty, ask, confirm, group, notHere, keepFocus } from '../ui.js';
import { play, isPlayable } from '../player.js';
import { openConnection, testConnection, removeConnection, chooseService } from './connection.js';

const PROVIDERS = {
  s3: 'Amazon S3', r2: 'Cloudflare R2', backblaze: 'Backblaze B2', gcs: 'Google Cloud Storage', azure: 'Azure Blob Storage', sftp: 'SFTP', ftp: 'FTP',
  webdav: 'WebDAV', smb: 'SMB',
};

function parent(path) {
  const index = path.lastIndexOf('/');
  return index <= 0 ? '' : path.slice(0, index);
}

function nameOf(path) {
  return path.slice(path.lastIndexOf('/') + 1) || path;
}

export function mount(app, container) {
  const view = { account: null, path: '', items: null, problem: null, loading: false, showAll: false };
  const head = h('div', { class: 'screen-head' }, h('h1', { text: t('Cloud') }));
  const split = h('div', { class: 'split' });
  const accountsBox = h('div');
  const browser = h('div');
  const uploadsBox = h('section', { attrs: { 'aria-label': t('Uploads') } });
  split.append(accountsBox, browser);
  container.replaceChildren(head, split, uploadsBox);

  function accounts() {
    return app.store.value('cloud')?.accounts ?? [];
  }

  function drawAccounts() {
    keepFocus(accountsBox, drawAccountList);
  }

  /** Adding a connection with the right to manage, or why there's no way to. */
  function adding() {
    return app.can('cloud.connect')
      ? button(t('Add Storage'), { icon: 'plus', onClick: () => chooseService(app) })
      : notHere(t('Adding and changing a server’s connections needs the right to manage it there.'));
  }

  /** Changing, testing and removing the chosen connection, with the right to manage. One of a retired service can only go. */
  function connectionTools(account) {
    if (!account) return [];
    const gone = () => {
      view.account = null;
      drawAccounts();
      drawBrowser();
    };
    return [
      app.can('cloud.connect') && !account.retired ? button(t('Edit Connection…'), { icon: 'pencil', onClick: () => openConnection(app, { account }) }) : null,
      app.can('cloud.connect') && !account.retired ? button(t('Test'), { icon: 'check', onClick: () => testConnection(app, account) }) : null,
      app.can('cloud.remove') ? button(t('Remove Connection…'), { icon: 'trash', onClick: () => removeConnection(app, account, { done: gone }) }) : null,
    ];
  }

  function drawAccountList() {
    const list = accounts();
    if (!list.length) {
      accountsBox.replaceChildren(empty('cloud', t('No Cloud Connections'), null, adding()));
      browser.replaceChildren();
      return;
    }
    if (!view.account || !list.some((account) => account.id === view.account)) view.account = null;
    accountsBox.replaceChildren(group(t('Cloud Connections'), ...list.map((account) => {
      const chosen = account.id === view.account;
      const item = h('button', { type: 'button', class: 'line', attrs: { 'aria-pressed': String(chosen) } },
        icon('cloud'),
        h('span', { class: 'line-main' }, h('span', { class: 'line-title', text: account.name || PROVIDERS[account.provider] || account.provider }), h('br'), h('span', { class: 'line-sub', text: account.retired || PROVIDERS[account.provider] || account.provider })),
        chosen ? icon('check') : icon('chevronRight'));
      item.classList.add('menu-item');
      item.addEventListener('click', () => open(account.id, ''));
      return item;
    })), adding());
  }

  async function open(account, path) {
    view.account = account;
    view.path = path;
    view.items = null;
    view.problem = null;
    view.showAll = false;
    drawAccounts();
    drawBrowser();
    if (!app.can('cloud.list')) return;
    view.loading = true;
    drawBrowser();
    try {
      const answer = await app.ask('cloud.list', { id: account, path });
      if (view.account !== account || view.path !== path) return;
      view.items = answer?.items ?? [];
    } catch (error) {
      if (view.account !== account || view.path !== path) return;
      view.problem = app.errorText(error);
    } finally {
      if (view.account === account && view.path === path) view.loading = false;
    }
    drawBrowser(true);
  }

  function drawBrowser(opened = false) {
    keepFocus(browser, drawFolder);
    // Opening a folder puts the focus on where it is now, so the keyboard doesn't start from the top of the page.
    if (opened && !browser.contains(document.activeElement)) browser.querySelector('[aria-current="page"]')?.focus({ preventScroll: true });
  }

  function drawFolder() {
    if (!view.account) {
      browser.replaceChildren(accounts().length ? empty('folder', t('Choose a Folder'), t('Choose a cloud connection to look inside it.')) : '');
      return;
    }
    if (!app.can('cloud.list')) {
      browser.replaceChildren(notHere(t('Browsing the cloud needs the right to control.')));
      return;
    }
    const account = accounts().find((item) => item.id === view.account);
    const parts = view.path ? view.path.split('/') : [];
    const crumbs = h('ol', { class: 'crumbs', attrs: { 'aria-label': t('Folder') } },
      h('li', {}, h('button', { type: 'button', text: account?.name || PROVIDERS[account?.provider] || t('Top folder'), attrs: { 'aria-current': parts.length ? null : 'page' }, on: { click: () => open(view.account, '') } })),
      ...parts.map((part, index) => h('li', {}, icon('chevronRight'), h('button', { type: 'button', text: part, attrs: { 'aria-current': index === parts.length - 1 ? 'page' : null }, on: { click: () => open(view.account, parts.slice(0, index + 1).join('/')) } }))));
    const tools = h('div', { class: 'tools' },
      view.path ? button(t('Back'), { icon: 'chevronLeft', onClick: () => open(view.account, parent(view.path)) }) : null,
      button(t('Refresh'), { icon: 'refresh', onClick: () => open(view.account, view.path) }),
      app.can('cloud.createFolder') ? button(t('New Folder…'), { icon: 'folder', onClick: async () => {
        const name = await ask({ title: t('New Folder'), label: t('Name'), yes: t('Create'), check: (text) => (/[\/\\]/.test(text) ? t('Names can’t have “/” in them.') : null) });
        if (!name) return;
        const result = await app.act('cloud.createFolder', { id: view.account, path: view.path ? `${view.path}/${name}` : name });
        if (result.ok) open(view.account, view.path);
      } }) : null,
      ...connectionTools(account));
    let body;
    if (view.loading) body = h('p', { class: 'quiet', attrs: { role: 'status' }, text: t('Loading…') });
    else if (view.problem) body = empty('warning', t('Couldn’t Open This Folder'), view.problem, button(t('Try Again'), { onClick: () => open(view.account, view.path) }));
    else if (!view.items?.length) body = empty('folder', t('Empty Folder'), null);
    else {
      const items = [...view.items].sort((a, b) => (b.isFolder ? 1 : 0) - (a.isFolder ? 1 : 0) || compareText(nameOf(a.path), nameOf(b.path)));
      // A folder of thousands of files shows the first ones at once, and the rest when asked, so the page doesn't stall.
      const shown = view.showAll ? items : items.slice(0, 500);
      body = [group(null, ...shown.map((item) => {
        const name = nameOf(item.path);
        const tools = [];
        // Every file's buttons have the same words, so each says which file it's for.
        const nameId = uid('cloud');
        if (!item.isFolder && isPlayable(name) && app.can('cloud.playURL')) {
          tools.push(button(t('Play'), { icon: 'play', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: () => play(app, { method: 'cloud.playURL', args: { id: view.account, path: item.path }, name, stop: (url) => app.can('cloud.stopPlaying') && app.act('cloud.stopPlaying', { url }) }) }));
        }
        if (app.can('cloud.delete')) {
          tools.push(button(t('Delete'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': nameId }, onClick: async () => {
            if (!(await confirm({ title: t('Delete “%@”?', name), message: t('This can’t be undone.'), yes: t('Delete'), destructive: true }))) return;
            const result = await app.act('cloud.delete', { id: view.account, path: item.path });
            if (result.ok) {
              view.items = view.items.filter((other) => other.path !== item.path);
              drawBrowser();
            }
          } }));
        }
        const opener = item.isFolder
          ? h('button', { type: 'button', class: 'line-main menu-item', on: { click: () => open(view.account, item.path) } }, h('span', { class: 'line-title', id: nameId, text: name }))
          : h('div', { class: 'line-main' }, h('p', { class: 'line-title', id: nameId, text: name }), h('p', { class: 'line-sub', text: [item.size !== undefined ? bytes(item.size) : null, item.modified ? date(item.modified) : null].filter(Boolean).join(' · ') }));
        return h('div', { class: 'line' }, icon(item.isFolder ? 'folder' : 'file'), opener, h('div', { class: 'line-actions' }, ...tools));
      })), shown.length < items.length ? button(t('Show All'), { onClick: () => {
        const at = shown.length;
        view.showAll = true;
        drawBrowser();
        // The focus goes on where the list went on, instead of being lost with the button.
        browser.querySelectorAll('.group-rows > .line')[at]?.querySelector('button')?.focus();
      } }) : null];
    }
    browser.replaceChildren(crumbs, tools, ...[body].flat().filter(Boolean));
  }

  function drawUploads() {
    keepFocus(uploadsBox, drawUploadList);
  }

  function drawUploadList() {
    const state = app.store.value('uploads');
    const items = state?.items ?? [];
    const done = state?.done ?? [];
    if (!items.length && !done.length) {
      uploadsBox.replaceChildren();
      return;
    }
    const problemWords = { waiting: t('Waiting'), signIn: t('Sign in to the cloud connection again.'), storageFull: t('The cloud storage is full.'), permission: t('The cloud connection may not write there.') };
    uploadsBox.replaceChildren(
      h('h2', { text: t('Uploads') }),
      state?.held ? h('p', { class: 'banner', dataset: { kind: 'warning' }, text: t('Uploads wait while the conditions hold back every transfer.') }) : null,
      items.length ? group(null, ...items.map((upload) => {
        const bar = progress(t('Progress of “%@”', upload.name));
        bar.update(upload.size ? upload.sent / upload.size : 0, upload.problem ? 'warning' : 'upload');
        const tools = [];
        // Every upload's buttons have the same words, so each says which file it's for.
        const nameId = uid('upload');
        const about = { 'aria-describedby': nameId };
        if (upload.problem && app.can('cloud.retryUpload')) tools.push(button(t('Try Again'), { icon: 'refresh', quiet: true, attrs: about, onClick: () => app.act('cloud.retryUpload', { id: upload.id }, { topic: 'uploads', apply: (current) => changeItems(current, 'items', [upload.id], () => ({ problem: undefined, problemKind: undefined })) }) }));
        if (app.can('cloud.cancelUpload')) tools.push(button(t('Cancel'), { icon: 'close', quiet: true, attrs: about, onClick: () => app.act('cloud.cancelUpload', { id: upload.id }, { topic: 'uploads', apply: (current) => withoutItems(current, 'items', [upload.id]) }) }));
        return h('div', { class: 'line' }, icon('upload'), h('div', { class: 'line-main' },
          h('p', { class: 'line-title', id: nameId, text: upload.name }),
          h('p', { class: 'line-sub', text: [t('%@ of %@', bytes(upload.sent), bytes(upload.size)), percent(upload.size ? upload.sent / upload.size : 0), upload.problem ? problemWords[upload.problemKind] ?? upload.problem : null].filter(Boolean).join(' · ') }),
          bar), h('div', { class: 'line-actions' }, ...tools));
      })) : null,
      done.length ? group(t('Uploaded Files'), ...done.slice(0, 100).map((upload) => h('div', { class: 'line' }, icon('check'), h('div', { class: 'line-main' },
        h('p', { class: 'line-title', text: upload.name }),
        h('p', { class: 'line-sub', text: [bytes(upload.size), upload.verification === 'checked' ? t('Checked') : upload.verification === 'sizeMatches' ? t('Size matches') : t('Not checked'), upload.problem].filter(Boolean).join(' · ') }))))) : null,
    );
  }

  const stop = [app.store.subscribe('cloud', () => { drawAccounts(); if (view.account) drawBrowser(); }), app.store.subscribe('uploads', drawUploads)];
  drawAccounts();
  drawBrowser();
  drawUploads();
  return { unmount: () => stop.forEach((unsubscribe) => unsubscribe()) };
}

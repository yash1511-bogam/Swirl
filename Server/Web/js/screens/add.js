// Adding: magnet links, torrent files by upload (with the choice of files), and links from the web through the server's own
// classifier (web.inspect), which hands each to torrents, video and audio, web downloads or a page's files. Where it goes:
// a folder on the server, or a cloud folder, with a category, labels, priority, and paused or not.

import { h, icon, setText, uid } from '../dom.js';
import { t, N, bytes, number } from '../i18n.js';
import { sheet, button, field, segmented, toggle, choices, group, row, notHere, announce } from '../ui.js';
import { PRIORITIES } from './common.js';
import { openMediaAdd } from './media.js';

// Torrent files go whole in one message of at most 4 MB, which base64 makes a third larger.
const MAX_TORRENT = 3 * 1024 * 1024;
const MAX_LINKS = 200;

const KINDS = {
  magnet: N('Magnet Link'),
  torrent: N('Torrent File'),
  metalink: N('Metalink File'),
  videoPage: N('Video or Audio'),
  page: N('Web Pages'),
  file: N('File'),
};

// The kinds of files a page links to (DownloadKit's ContentKind), named as the apps name them where they're chosen.
const PAGE_KINDS = {
  webPage: N('Web Pages'), program: N('Programs'), archive: N('Archives'), diskImage: N('Disk Images'), document: N('Documents'),
  image: N('Pictures'), video: N('Videos'), audio: N('Audio'), torrent: N('Torrents'), text: N('Text'),
};

function base64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

function links(text) {
  return [...new Set(String(text ?? '').split(/\s+/).map((part) => part.trim()).filter((part) => /^(magnet:\?|https?:\/\/)/i.test(part)))].slice(0, MAX_LINKS);
}

/** The place and options every way of adding shares, as fields, and the arguments they make. */
export function placeOptions(app, { torrents = true } = {}) {
  const settings = app.store.value('settings') ?? {};
  // A connection of a service Swirl no longer works with can only be removed, so nothing goes there.
  const accounts = (app.store.value('cloud')?.accounts ?? []).filter((item) => !item.retired);
  const usual = settings.downloadFolderPath ?? '';
  let where = 'server';
  const folder = h('input', { type: 'text', value: usual, spellcheck: false, autocomplete: 'off', placeholder: t('Usual Place') });
  let account = accounts[0]?.id ?? '';
  const accountChoice = choices(accounts.map((item) => ({ value: item.id, label: item.name || item.provider })), account, (value) => {
    account = value;
  }, { label: t('Account') });
  const cloudPath = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: t('Top folder') });
  const serverFields = field(t('Folder on the server'), folder, t('The folders other devices may use are set on the server.'));
  const cloudFields = h('div', { class: 'inline-fields', hidden: true }, field(t('Account'), accountChoice), field(t('Folder'), cloudPath));
  const whereChoice = accounts.length && app.can('cloud.list')
    ? segmented(t('Where It Goes'), [{ value: 'server', label: t('On the Server') }, { value: 'cloud', label: t('In the Cloud') }], where, (value) => {
        where = value;
        serverFields.hidden = value !== 'server';
        cloudFields.hidden = value !== 'cloud';
      })
    : null;

  const categories = settings.categories?.categories ?? [];
  let category = null;
  const categoryChoice = torrents && categories.length
    ? choices([{ value: '@auto', label: t('Automatic, by the rules') }, { value: '', label: t('No Category') }, ...categories.map((item) => ({ value: item.id, label: item.name }))], '@auto', (value) => {
        category = value === '@auto' ? null : value;
      }, { label: t('Category') })
    : null;
  const labels = h('input', { type: 'text', spellcheck: false, autocomplete: 'off', placeholder: t('Add labels') });
  let paused = false;
  let sequential = false;
  let priority = 2;
  const priorityChoice = choices(PRIORITIES.map((item) => ({ value: String(item.value), label: t(item.label) })), '2', (value) => {
    priority = Number(value);
  }, { label: t('Priority') });

  const element = h('div', { class: 'form' },
    whereChoice ? field(t('Where It Goes'), whereChoice) : null,
    serverFields,
    cloudFields,
    categoryChoice ? field(t('Category'), categoryChoice) : null,
    torrents ? field(t('Labels'), labels, t('Separated by commas')) : null,
    torrents ? field(t('Priority'), priorityChoice) : null,
    torrents ? toggle(t('Add paused'), false, (on) => { paused = on; }) : null,
    torrents ? toggle(t('Download sequentially'), false, (on) => { sequential = on; }) : null);

  return {
    element,
    /** The place as the bridge takes it, or undefined for the usual one. */
    save() {
      if (where === 'cloud' && account) return { cloud: { account, path: cloudPath.value.trim().replace(/^\/+/, '') } };
      const chosen = folder.value.trim();
      return chosen && chosen !== usual ? { folder: chosen } : undefined;
    },
    check() {
      const chosen = folder.value.trim();
      if (where === 'server' && chosen && !chosen.startsWith('/')) return t('A folder on the server starts with “/”.');
      return null;
    },
    torrentArguments() {
      const save = this.save();
      const result = { paused, sequential, priority, labels: labels.value.split(',').map((label) => label.trim()).filter(Boolean).slice(0, 32) };
      if (save) {
        result.save = save;
        result.placeIsChosen = true;
      }
      if (category !== null) result.category = category;
      return result;
    },
    get paused() {
      return paused;
    },
  };
}

/** The add sheet. `text` is a link or several handed to the page; `files` are torrent files. */
export function openAdd(app, { text, files } = {}) {
  const canMagnet = app.can('torrent.addMagnet');
  const canFile = app.can('torrent.inspect') && app.can('torrent.add');
  const canWeb = app.can('web.inspect') || app.can('media.info');
  const handed = links(text);
  const modes = [
    canMagnet ? { value: 'magnet', label: t('Magnet Links') } : null,
    canFile ? { value: 'file', label: t('Torrent Files') } : null,
    canWeb ? { value: 'web', label: t('From the Web') } : null,
  ].filter(Boolean);
  if (!modes.length) {
    app.toast(t('This browser may only look, not add.'), { kind: 'error' });
    return;
  }
  let mode = files?.length && canFile ? 'file' : handed.some((link) => /^https?:/i.test(link)) && canWeb ? 'web' : modes[0].value;
  const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
  const content = h('div', { class: 'form' });
  const options = placeOptions(app);
  let submit = async () => {};
  const addButton = button(t('Add'), { kind: 'prominent', onClick: () => submit() });

  // Magnet links, one or many.
  const magnets = h('textarea', { rows: 4, spellcheck: false, placeholder: 'magnet:?xt=urn:btih:…', attrs: { 'aria-label': t('Magnet Links') } });
  magnets.value = handed.filter((link) => /^magnet:/i.test(link)).join('\n');

  // Torrent files.
  const picked = [];
  // One press adds once, and adding waits until every chosen file was read, so none is left out without a word.
  let busy = false;
  const updateAddButton = () => {
    addButton.disabled = busy || (mode === 'file' && picked.some((entry) => !entry.inspected && !entry.problem));
  };
  const fileInput = h('input', { type: 'file', multiple: true, accept: '.torrent,application/x-bittorrent', attrs: { 'aria-label': t('Choose File…') } });
  const fileList = h('div', { class: 'form' });
  const readFiles = async (chosen) => {
    for (const file of chosen) {
      if (file.size > MAX_TORRENT) {
        picked.push({ file, problem: t('“%@” is larger than %@, too large to send.', file.name, bytes(MAX_TORRENT)) });
        continue;
      }
      const entry = { file, inspected: null, problem: null, skipped: new Set() };
      picked.push(entry);
      drawFiles();
      try {
        entry.inspected = await app.ask('torrent.inspect', { base64: base64(await file.arrayBuffer()) });
      } catch (error) {
        entry.problem = app.errorText(error);
      }
      drawFiles();
    }
    drawFiles();
  };
  fileInput.addEventListener('change', () => readFiles([...fileInput.files]));
  const drawFiles = () => {
    updateAddButton();
    fileList.replaceChildren(...picked.map((entry) => {
      if (entry.problem) return h('p', { class: 'field-problem', text: `${entry.file.name}: ${entry.problem}` });
      if (!entry.inspected) return h('p', { class: 'quiet', text: t('Reading %@…', entry.file.name) });
      const info = entry.inspected;
      const rows = [row(t('Size'), bytes(info.totalSize)), row(t('Files'), String(info.files?.length ?? 0))];
      if (info.isPrivate) rows.push(row(t('Private torrent'), t('Only its own trackers')));
      if (info.temporarySpace?.note) rows.push(h('p', { class: 'field-hint', text: info.temporarySpace.note }));
      const choose = (info.files?.length ?? 0) > 1
        ? h('details', {}, h('summary', { text: t('Choose What to Download') }),
            h('ul', { class: 'tree' }, ...info.files.map((file) => {
              const box = h('input', { type: 'checkbox', checked: !entry.skipped.has(file.index), attrs: { 'aria-label': (file.path ?? []).join('/') } });
              box.addEventListener('change', () => {
                if (box.checked) entry.skipped.delete(file.index);
                else entry.skipped.add(file.index);
              });
              return h('li', { class: 'tree-row' }, box, h('span', { class: 'tree-name', text: (file.path ?? []).join(' / ') }), h('span', { class: 'quiet', text: bytes(file.length) }));
            })))
        : null;
      return group(info.name ?? entry.file.name, ...rows, choose ? h('div', { class: 'line' }, choose) : null);
    }));
  };

  // Links from the web, which the server looks at first.
  const webLinks = h('textarea', { rows: 4, spellcheck: false, placeholder: 'https://…', attrs: { 'aria-label': t('Paste one or more links') } });
  webLinks.value = handed.filter((link) => /^https?:/i.test(link)).join('\n');
  // Links another app or site handed over aren't typed by the person, even when they're in the field.
  let webTyped = false;
  webLinks.addEventListener('input', () => {
    webTyped = true;
  });
  const webResults = h('div', { class: 'form' });

  const modeChoice = modes.length > 1 ? segmented(t('Add'), modes, mode, (value) => { mode = value; draw(); }) : null;

  const draw = () => {
    setText(problem, '');
    updateAddButton();
    if (mode === 'magnet') {
      content.replaceChildren(field(t('Magnet Links'), magnets, t('Paste one or more links')), options.element);
      submit = addMagnets;
      setText(addButton.querySelector('.button-label'), t('Add'));
    } else if (mode === 'file') {
      content.replaceChildren(field(t('Torrent Files'), fileInput, t('Or drop them anywhere on the page.')), fileList, options.element);
      submit = addFiles;
      setText(addButton.querySelector('.button-label'), t('Add'));
    } else {
      const classifier = app.can('web.inspect');
      content.replaceChildren(
        field(t('Paste one or more links'), webLinks, classifier ? t('Swirl Server looks at each link first and adds it where its kind belongs.') : null),
        classifier ? null : notHere(t('This server adds video and audio from websites; other web links need a newer Swirl Server.')),
        webResults,
        classifier ? options.element : null,
      );
      submit = lookAtLinks;
      setText(addButton.querySelector('.button-label'), t('Look at the Links'));
    }
  };

  const finish = (added, failures) => {
    if (added) {
      const words = added === 1 ? t('Added to Swirl') : t('Added: %lld', added);
      app.toast(words, { kind: 'success' });
      announce(words);
    }
    if (failures.length) setText(problem, failures.join('\n'));
    else view.close();
  };

  async function addMagnets() {
    const list = links(magnets.value).filter((link) => /^magnet:/i.test(link));
    if (!list.length) return setText(problem, t('This isn’t a magnet link.'));
    const mistake = options.check();
    if (mistake) return setText(problem, mistake);
    busy = true;
    updateAddButton();
    let added = 0;
    const failures = [];
    const left = [];
    for (const uri of list) {
      const result = await app.act('torrent.addMagnet', { uri, ...options.torrentArguments() }, { failure: t('Couldn’t Add the Torrent') });
      if (result.ok) {
        added += 1;
      } else {
        failures.push(app.errorText(result.error));
        left.push(uri);
      }
    }
    // What was added leaves the field, so trying again doesn't add it twice.
    magnets.value = left.join('\n');
    busy = false;
    updateAddButton();
    finish(added, failures);
    return undefined;
  }

  async function addFiles() {
    const ready = picked.filter((entry) => entry.inspected && !entry.added);
    if (!ready.length) return setText(problem, t('Choose a torrent file first.'));
    const mistake = options.check();
    if (mistake) return setText(problem, mistake);
    busy = true;
    updateAddButton();
    let added = 0;
    const failures = [];
    for (const entry of ready) {
      const filePriorities = {};
      for (const index of entry.skipped) filePriorities[String(index)] = 0;
      const result = await app.act('torrent.add', { token: entry.inspected.token, filePriorities, skipHashCheck: false, ...options.torrentArguments() }, { failure: t('Couldn’t Add the Torrent') });
      if (result.ok) {
        entry.added = true;
        added += 1;
      } else {
        failures.push(app.errorText(result.error));
      }
    }
    busy = false;
    updateAddButton();
    finish(added, failures);
    return undefined;
  }

  // A typed address may lead into the server's own network, which only a browser that manages may have it visit; for the
  // others, and for links handed over, the server takes the address as a link from anywhere.
  function typed() {
    return webTyped && app.atLeast('manage') ? { typed: true } : {};
  }

  async function lookAtLinks() {
    const list = links(webLinks.value).filter((link) => /^https?:/i.test(link));
    if (!list.length) return setText(problem, t('That isn’t a web address.'));
    if (!app.can('web.inspect')) {
      view.close();
      openMediaAdd(app, list[0]);
      return undefined;
    }
    busy = true;
    updateAddButton();
    webResults.replaceChildren(h('p', { class: 'quiet', attrs: { role: 'status' }, text: t('Looking at links') }));
    const facts = [];
    for (const url of list) {
      try {
        facts.push({ url, facts: await app.ask('web.inspect', { url, ...typed() }) });
      } catch (error) {
        facts.push({ url, problem: app.errorText(error) });
      }
    }
    busy = false;
    updateAddButton();
    webResults.replaceChildren(group(null, ...facts.map((entry) => linkRow(entry))));
    setText(addButton.querySelector('.button-label'), t('Look Again'));
    return undefined;
  }

  function linkRow({ url, facts, problem: failed }) {
    if (failed || !facts || facts.problem) return h('div', { class: 'line' }, icon('warning'), h('div', { class: 'line-main' }, h('p', { class: 'line-title mono', text: url }), h('p', { class: 'line-sub', text: failed ?? facts?.problem ?? t('Something went wrong') })));
    const kind = Object.hasOwn(KINDS, facts.kind ?? '') ? t(KINDS[facts.kind]) : facts.kind;
    const subtitle = [kind, facts.size ? bytes(facts.size) : null, facts.type].filter(Boolean).join(' · ');
    const target = facts.url ?? url;
    // Every link's button has the same words, so each says which link it's for.
    const titleId = uid('link');
    const main = h('div', { class: 'line-main' }, h('p', { class: 'line-title', id: titleId, text: facts.name || url }), h('p', { class: 'line-sub', text: subtitle }));
    const symbol = icon(facts.kind === 'videoPage' ? 'film' : facts.kind === 'magnet' || facts.kind === 'torrent' ? 'magnet' : 'link');
    // A torrent file behind a link would have to be fetched by this page, which may only speak to its own server.
    if (facts.handler === 'torrents' && facts.kind !== 'magnet') {
      main.append(notHere(t('A torrent file from a link can’t be added from a browser. Download it, then add it under Torrent Files.')));
      return h('div', { class: 'line' }, symbol, main);
    }
    let pending = false;
    let done = false;
    // The files a page links to are chosen by kind first, as in the apps, so a page full of pictures doesn't fill the server.
    let kinds = null;
    const chooseKinds = async () => {
      const page = await app.ask('web.pageLinks', { url: target, ...typed() }).catch((error) => {
        app.toast(app.errorText(error), { kind: 'error' });
        return null;
      });
      if (!page) return;
      const offered = (Array.isArray(page.kinds) ? page.kinds : []).filter((name) => typeof name === 'string');
      const found = Array.isArray(page.links) ? page.links : [];
      if (!offered.length) {
        const words = t('This page doesn’t link to any files.');
        main.append(h('p', { class: 'field-hint', text: words }));
        announce(words);
        done = true;
        addThis.setAttribute('aria-disabled', 'true');
        return;
      }
      kinds = new Set();
      const boxes = offered.map((name) => {
        const box = h('input', { type: 'checkbox' });
        box.addEventListener('change', () => {
          if (box.checked) kinds.add(name);
          else kinds.delete(name);
          addThis.disabled = kinds.size === 0;
        });
        const count = found.filter((link) => link?.kind === name).length;
        return h('label', {}, box, h('span', { text: `${Object.hasOwn(PAGE_KINDS, name) ? t(PAGE_KINDS[name]) : name} (${number(count)})` }));
      });
      main.append(h('fieldset', { class: 'kinds' }, h('legend', { text: t('Choose What to Download') }), ...boxes));
      // The focus goes to the choice before the button waits for it.
      boxes[0].querySelector('input').focus();
      addThis.disabled = true;
    };
    const take = async () => {
      if (pending || done) return;
      const mistake = options.check();
      if (mistake) {
        setText(problem, mistake);
        return;
      }
      setText(problem, '');
      const save = options.save();
      const place = save ? { save } : {};
      let result = { ok: false };
      pending = true;
      try {
        switch (facts.handler) {
          case 'torrents':
            if (app.can('torrent.addMagnet')) result = await app.act('torrent.addMagnet', { uri: target, ...options.torrentArguments() });
            else app.toast(t('This server can’t do that.'), { kind: 'error' });
            break;
          case 'media':
            view.close();
            openMediaAdd(app, target);
            return;
          case 'pageFiles':
            if (!app.can('web.addPage') || !app.can('web.pageLinks')) app.toast(t('This server can’t do that.'), { kind: 'error' });
            else if (!kinds) await chooseKinds();
            else if (kinds.size) result = await app.act('web.addPage', { url: target, kinds: [...kinds], ...typed(), ...place, paused: options.paused });
            break;
          default:
            // A Metalink file lists the files to download, with their mirrors and checksums; the others are one file each.
            if (facts.kind === 'metalink' && app.can('web.addMetalink')) result = await app.act('web.addMetalink', { url: target, ...typed(), ...place, paused: options.paused });
            else if (facts.kind !== 'metalink' && app.can('web.add')) result = await app.act('web.add', { urls: [target], ...typed(), ...place, paused: options.paused });
            else app.toast(t('This server can’t do that.'), { kind: 'error' });
        }
      } finally {
        pending = false;
      }
      if (result.ok) {
        // The button keeps the focus, and only says that it's done.
        done = true;
        addThis.setAttribute('aria-disabled', 'true');
        setText(addThis.querySelector('.button-label'), t('Added'));
        announce(t('Added to Swirl'));
      }
    };
    const addThis = button(t('Add'), { kind: 'prominent', icon: 'plus', onClick: take, attrs: { 'aria-describedby': titleId } });
    return h('div', { class: 'line' }, symbol, main, addThis);
  }

  const view = sheet({
    title: t('Add Transfer'),
    wide: true,
    content: [modeChoice, content, problem],
    actions: [button(t('Cancel'), { onClick: () => view.close() }), addButton],
  });
  draw();
  // The sheet starts on the way of adding that's chosen, or on its field when there's only one way.
  (modeChoice?.querySelector('input:checked') ?? content.querySelector('textarea, input'))?.focus();
  if (files?.length && canFile) readFiles(files);
}

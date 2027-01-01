// One of the server's cloud connections, added, changed or tested from the browser, with the right to manage the server.
// The form goes over the page's socket as the bridge's cloud.connect (Docs/MOBILE.md). The server checks it by saving a small
// file there, keeps it in its own encrypted store, and never sends a password or key back, so a credential that's left empty
// stays as it's saved. An SFTP server that's new, or whose key changed, answers with its key's fingerprint first, and nothing
// else is sent: the person compares it, and the form goes again with it.

import { h, setText, uid } from '../dom.js';
import { t, date } from '../i18n.js';
import { sheet, button, field, toggle, choices, confirm, group } from '../ui.js';

/** The services, in the apps' order, with their fields in the order the apps ask for them (CloudProvider in CloudStorage). */
export const PROVIDERS = [
  { id: 'backblaze', title: 'Backblaze B2', fields: ['keyID', 'secretKey', 'bucket'] },
  { id: 'r2', title: 'Cloudflare R2', fields: ['accountID', 'keyID', 'secretKey', 'bucket'] },
  { id: 's3', title: 'Amazon S3', fields: ['keyID', 'secretKey', 'region', 'bucket'] },
  { id: 'azure', title: 'Azure Blob Storage', fields: ['accountName', 'secretKey', 'bucket'] },
  { id: 'gcs', title: 'Google Cloud Storage', fields: ['keyID', 'secretKey', 'bucket'] },
  { id: 'sftp', title: 'SFTP', fields: ['host', 'port', 'username', 'password', 'privateKey'] },
  { id: 'ftp', title: 'FTP', fields: ['host', 'port', 'security', 'username', 'password'] },
  { id: 'smb', title: 'SMB', fields: ['host', 'port', 'share', 'folder', 'security', 'username', 'password', 'domain'] },
  { id: 'webdav', title: 'WebDAV', fields: ['host', 'username', 'password'] },
];

/** What signs in, which the server never shows again, and of that what's hidden while it's typed. */
const CREDENTIALS = new Set(['keyID', 'secretKey', 'accountID', 'accountName', 'username', 'password', 'privateKey', 'domain']);
const SECRETS = new Set(['secretKey', 'password', 'privateKey']);
/** The errors whose detail is the fingerprint of an SFTP server's key that waits for the person's yes. */
const QUESTIONS = new Set(['unknownServer', 'serverKeyChanged', 'wrongFingerprint']);
/** The same dots for every length, so they give nothing away. */
const KEPT = '••••••••••••';
/** A private key, a certificate: more than this isn't one. */
const LARGEST_KEY = 64 * 1024;

function isOptional(provider, name) {
  return name === 'port' || name === 'security' || (provider === 'sftp' && (name === 'password' || name === 'privateKey')) || (provider === 'smb' && ['folder', 'password', 'domain'].includes(name));
}

function label(provider, name) {
  switch (name) {
    case 'keyID':
      return provider === 'backblaze' ? t('Key ID') : provider === 'gcs' ? t('Access Key') : t('Access Key ID');
    case 'secretKey':
      if (provider === 'backblaze') return t('Application Key');
      if (provider === 'azure') return t('Access Key');
      return provider === 'gcs' ? t('Secret') : t('Secret Access Key');
    case 'accountID': return t('Account ID');
    case 'accountName': return t('Storage Account');
    case 'region': return t('Region');
    case 'bucket': return provider === 'azure' ? t('Container') : t('Bucket');
    case 'host': return t('Server');
    case 'port': return t('Port');
    case 'security': return t('Security');
    case 'username': return t('User Name');
    case 'password': return t('Password');
    case 'privateKey': return t('Private Key');
    case 'share': return t('Shared Folder');
    case 'folder': return t('Folder');
    case 'domain': return t('Domain');
    default: return name;
  }
}

/** An example in the empty field, which isn't translated. */
function example(provider, name) {
  switch (name) {
    case 'region': return 'us-east-1';
    case 'bucket': return 'my-files';
    case 'host': return provider === 'webdav' ? 'https://cloud.example.com' : provider === 'smb' ? 'nas.local' : `${provider}.example.com`;
    case 'port': return provider === 'sftp' ? '22' : provider === 'smb' ? '445' : '21';
    case 'share': return 'Media';
    default: return '';
  }
}

function guide(provider) {
  switch (provider) {
    case 'backblaze': return t('In Backblaze, open Application Keys and add a key that can read and write your bucket. The master key doesn’t work here.');
    case 'r2': return t('In the Cloudflare dashboard, open R2 › API Tokens and create a token with Object Read & Write permission.');
    case 's3': return t('In the AWS console, create an IAM user that can list, read, write and delete objects in your bucket, then create an access key for it.');
    case 'azure': return t('In the Azure portal, open your storage account › Access keys and copy one of the keys.');
    case 'gcs': return t('In the Google Cloud console, open Cloud Storage › Settings › Interoperability and create an HMAC key for a service account.');
    case 'sftp': return t('Use your server’s user name with a password or a private key. If the key has a passphrase, enter it as the password.');
    case 'ftp': return t('Use the user name and password from your server or hosting provider.');
    case 'webdav': return t('For Nextcloud and ownCloud, the server’s address is enough. Create an app password in their security settings and use it instead of your password. With two-step verification, only an app password works. For a NAS, use the WebDAV address and port from its settings. Uploads to Nextcloud and ownCloud continue after an interruption. Other servers start the file again.');
    case 'smb': return t('For a shared folder on a computer or NAS at home. Sign in with an account on it. SMB is meant for the home network: from elsewhere, use a VPN. Swirl signs everything, and encrypts it when the server has SMB 3.');
    default: return '';
  }
}

function securities(provider) {
  return provider === 'smb'
    ? [{ value: 'automatic', label: t('Automatic (recommended)') }, { value: 'encrypted', label: t('Always encrypted') }, { value: 'guest', label: t('Guest without a password') }]
    : [{ value: 'explicitTLS', label: t('TLS (recommended)') }, { value: 'implicitTLS', label: t('TLS from the start') }, { value: 'none', label: t('None') }];
}

/** Whether a typed fingerprint is the one shown, for saying so while it's typed; null when it isn't OpenSSH's SHA-256 form. */
export function sameFingerprint(shown, typed) {
  const sha = (text) => {
    const match = /^(?:SHA256:)?([A-Za-z0-9+/]{43})=?$/.exec(String(text ?? '').trim());
    return match ? match[1] : null;
  };
  const a = sha(shown), b = sha(typed);
  return a && b ? a === b : null;
}

/** The fingerprint that waits for the person's yes in an error of cloud.connect, or null. */
export function fingerprintIn(error) {
  if (!QUESTIONS.has(error?.code)) return null;
  const text = String(error.detail ?? '').trim();
  return text.length >= 8 && text.length <= 128 && /^[\x21-\x7e]+$/.test(text) ? text : null;
}

/** A text file that the person picked, at most `largest` bytes, or null. */
async function readFile(file, largest = LARGEST_KEY) {
  if (!file || file.size > largest) return null;
  try {
    return await file.text();
  } catch {
    return null;
  }
}

/** A file input that isn't shown, for a button that opens it. */
function picker(onText, largest) {
  const input = h('input', { type: 'file', hidden: true, on: { change: async () => { onText(await readFile(input.files?.[0], largest)); input.value = ''; } } });
  return input;
}

async function clipboardText() {
  try {
    return await navigator.clipboard.readText();
  } catch {
    return null;
  }
}

/**
 * The form for a new connection of `provider`, or for the saved `account` of the cloud state. `question` is a fingerprint that a
 * test found, {message, fingerprint}, to compare at once.
 */
export function openConnection(app, { provider, account, question: asked } = {}) {
  const kind = PROVIDERS.find((item) => item.id === (account?.provider ?? provider));
  if (!kind) return;
  const isNew = !account;
  // A new one keeps the ID it's sent with, so that a second try after the server's key was compared is the same connection.
  const id = account?.id ?? crypto.randomUUID();
  const shown = account?.shown ?? {};
  const ssh = account?.ssh ?? {};
  const savedEncryption = account?.encryption ?? null;
  const serverName = app.connection.welcome?.server?.name || app.session.server?.name || 'Swirl';

  let question = asked ?? null;
  let busy = false;
  let privateKey = '';
  let certificate = null;
  let isThrough = Boolean(ssh.jump);
  let jumpKey = '';
  let encrypting = Boolean(savedEncryption);
  let plainAllowed = null;
  const authorities = (ssh.authorities ?? []).map((item) => ({ line: item.line, fingerprint: item.fingerprint, names: item.names }));
  const originalAuthorities = authorities.map((item) => item.line).join('\n');

  const problem = h('p', { class: 'field-problem', attrs: { role: 'alert' } });
  const status = h('p', { class: 'quiet', attrs: { role: 'status' } });
  const nameInput = h('input', { type: 'text', value: account?.name && account.name !== kind.title ? account.name : '', placeholder: kind.title, autocomplete: 'off', spellcheck: false });

  // The connection's own fields.
  const inputs = {};
  const rows = [field(t('Name'), nameInput)];
  for (const name of kind.fields) {
    const isKept = !isNew && CREDENTIALS.has(name);
    const hint = isKept ? KEPT : isOptional(kind.id, name) && name !== 'port' ? t('Optional') : example(kind.id, name);
    if (name === 'security') {
      const options = securities(kind.id);
      const select = choices(options, shown.security ?? options[0].value, () => drawNotes(), { label: label(kind.id, name) });
      inputs[name] = select;
      rows.push(field(label(kind.id, name), select));
    } else if (name === 'privateKey') {
      const state = h('span', { class: 'quiet', text: isKept ? KEPT : t('Optional') });
      const take = (text) => {
        if (!text || !text.includes('PRIVATE KEY')) return setText(problem, t('This private key couldn’t be read. Paste the whole key, including its first and last lines. If it has a passphrase, enter that as the password.'));
        privateKey = text;
        setText(state, t('Added'));
        setText(problem, '');
      };
      const file = picker(take);
      rows.push(h('div', { class: 'field' }, h('span', { class: 'field-label', text: label(kind.id, name) }), h('div', { class: 'tools' }, state,
        button(t('Choose File…'), { icon: 'file', onClick: () => file.click() }),
        navigator.clipboard?.readText ? button(t('Paste'), { onClick: async () => take(await clipboardText()) }) : null, file)));
    } else {
      const secret = SECRETS.has(name);
      const input = h('input', {
        type: secret ? 'password' : 'text', value: isKept || secret ? '' : shown[name] ?? '', placeholder: hint, spellcheck: false,
        // A browser's own password for this page isn't the service's.
        autocomplete: secret ? 'new-password' : 'off', inputMode: name === 'port' ? 'numeric' : name === 'host' ? 'url' : undefined,
        on: { input: () => drawNotes() },
      });
      inputs[name] = input;
      rows.push(field(label(kind.id, name), input));
    }
  }

  // Encrypting files before they're uploaded. The server keeps its passwords and never sends them.
  const encryptionBox = h('div', { class: 'form' });
  const encryptionPassword = h('input', { type: 'password', autocomplete: 'new-password', placeholder: savedEncryption ? KEPT : '', spellcheck: false });
  const encryptionRepeat = h('input', { type: 'password', autocomplete: 'new-password', spellcheck: false });
  const encryptionSalt = h('input', { type: 'password', autocomplete: 'new-password', placeholder: savedEncryption?.hasSalt ? KEPT : t('Optional'), spellcheck: false });
  let names = savedEncryption?.names ?? 'standard';
  let folderNames = savedEncryption?.folderNames ?? true;
  let encoding = savedEncryption?.encoding ?? 'base32';
  const encryptionFolder = h('input', { type: 'text', value: savedEncryption?.folder ?? '', placeholder: t('Top folder'), autocomplete: 'off', spellcheck: false });
  function drawEncryption() {
    encryptionBox.replaceChildren(...(encrypting ? [
      field(t('Password'), encryptionPassword),
      field(t('Repeat Password'), encryptionRepeat),
      field(t('Second Password'), encryptionSalt),
      field(t('Names'), choices([{ value: 'standard', label: t('Encrypted') }, { value: 'obfuscate', label: t('Obfuscated') }, { value: 'off', label: t('Not encrypted') }], names, (value) => { names = value; drawEncryption(); }, { label: t('Names') })),
      names !== 'off' ? toggle(t('Encrypt folder names too'), folderNames, (on) => { folderNames = on; }) : null,
      names === 'standard' ? field(t('Name Encoding'), choices([{ value: 'base32', label: t('Base32, for every service') }, { value: 'base64', label: t('Base64, for services that tell capital letters apart') }], encoding, (value) => { encoding = value; }, { label: t('Name Encoding') })) : null,
      field(t('Encrypted Folder'), encryptionFolder),
      h('p', { class: 'field-hint', text: t('Nobody can open these files without the password, not even Swirl’s makers. If it’s lost, so are the files. rclone opens them with a crypt remote that has the same passwords and settings.') }),
    ] : []).filter(Boolean));
  }

  // An SFTP connection's SSH options: what the server keeps, and what changes.
  const shellBox = h('div', { class: 'form' });
  const authorityInput = h('input', { type: 'text', placeholder: t('Paste an authority’s public key'), autocomplete: 'off', spellcheck: false });
  const jumpInputs = {
    host: h('input', { type: 'text', value: ssh.jump?.host ?? '', placeholder: example('sftp', 'host'), autocomplete: 'off', spellcheck: false, inputMode: 'url' }),
    port: h('input', { type: 'text', value: ssh.jump?.port ?? '', placeholder: '22', autocomplete: 'off', inputMode: 'numeric' }),
    username: h('input', { type: 'text', placeholder: ssh.jump?.hasUsername ? KEPT : '', autocomplete: 'off', spellcheck: false }),
    password: h('input', { type: 'password', placeholder: ssh.jump?.hasPassword ? KEPT : t('Optional'), autocomplete: 'new-password' }),
  };
  const certificateFile = picker((text) => takeCertificate(text), 32 * 1024);
  const jumpKeyFile = picker((text) => takeJumpKey(text));
  function takeCertificate(text) {
    if (!text?.trim()) return;
    certificate = text.trim();
    setText(problem, '');
    drawShell();
  }
  function takeJumpKey(text) {
    if (!text || !text.includes('PRIVATE KEY')) return setText(problem, t('This private key couldn’t be read. Paste the whole key, including its first and last lines. If it has a passphrase, enter that as the password.'));
    jumpKey = text;
    setText(problem, '');
    drawShell();
  }
  function drawShell() {
    if (kind.id !== 'sftp') return;
    const saved = ssh.certificate;
    const certificateRows = [];
    if (certificate) {
      certificateRows.push(h('p', { class: 'line-sub', text: t('Added') }));
    } else if (saved && certificate !== '') {
      const until = saved.validUntil ? t('Valid until %@', date(saved.validUntil)) : t('Valid without end');
      const names = saved.principals?.length ? t('For: %@', saved.principals.join(', ')) : t('For any user name');
      certificateRows.push(h('p', { class: 'line-title', text: saved.identity || names }), h('p', { class: saved.isValid ? 'line-sub' : 'field-problem', text: `${names} · ${until}` }));
    }
    certificateRows.push(h('div', { class: 'tools' },
      button(t('Choose File…'), { icon: 'file', onClick: () => certificateFile.click() }),
      navigator.clipboard?.readText ? button(t('Paste'), { onClick: async () => takeCertificate(await clipboardText()) }) : null,
      certificate || (saved && certificate !== '') ? button(t('Remove'), { onClick: () => { certificate = saved ? '' : null; drawShell(); } }) : null,
      certificateFile));
    const authorityRows = authorities.map((item) => {
      // Every authority's button has the same words, so each says which authority it's for.
      const titleId = uid('authority');
      return h('div', { class: 'line' },
        h('div', { class: 'line-main' }, h('p', { class: 'line-title', id: titleId, text: item.names || t('This server only') }), h('p', { class: 'line-sub mono', text: item.fingerprint ?? '' })),
        button(t('Remove'), { icon: 'trash', quiet: true, attrs: { 'aria-describedby': titleId }, onClick: () => { authorities.splice(authorities.indexOf(item), 1); drawShell(); } }));
    });
    const jumpRows = isThrough ? [
      field(t('Server'), jumpInputs.host), field(t('Port'), jumpInputs.port), field(t('User Name'), jumpInputs.username), field(t('Password'), jumpInputs.password),
      h('div', { class: 'field' }, h('span', { class: 'field-label', text: t('Private Key') }), h('div', { class: 'tools' },
        h('span', { class: 'quiet', text: jumpKey ? t('Added') : ssh.jump?.hasKey ? KEPT : t('Optional') }),
        button(t('Choose File…'), { icon: 'file', onClick: () => jumpKeyFile.click() }),
        navigator.clipboard?.readText ? button(t('Paste'), { onClick: async () => takeJumpKey(await clipboardText()) }) : null, jumpKeyFile)),
    ] : [];
    shellBox.replaceChildren(
      ssh.deviceKey?.isThisDevice ? h('p', { class: 'field-hint', text: t('The server signs in with a key of its own, which stays there: %@', ssh.deviceKey.fingerprint ?? '') }) : null,
      group(t('Certificate'), ...certificateRows),
      group(t('Trusted Authorities'), ...authorityRows, h('div', { class: 'tools' }, authorityInput, button(t('Add'), { onClick: () => {
        const line = authorityInput.value.trim();
        if (!line || authorities.some((item) => item.line === line) || authorities.length >= 16) return;
        authorities.push({ line });
        authorityInput.value = '';
        drawShell();
      } })), h('p', { class: 'field-hint', text: t('Servers whose host certificate one of these signed for their name are trusted without saying yes to their key.') })),
      toggle(t('Connect Through Another Server'), isThrough, (on) => { isThrough = on; drawShell(); }),
      ...jumpRows);
  }

  // The server's key, once it named one: its fingerprint, and a field for the one its owner gave.
  const keyBox = h('div', { class: 'form' });
  const typedKey = h('input', { type: 'text', placeholder: t('Paste or type it to compare'), autocomplete: 'off', spellcheck: false, class: 'mono', on: { input: () => drawQuestion() } });
  const keyResult = h('p', { attrs: { 'aria-live': 'polite' } });
  function drawQuestion() {
    if (!question) return keyBox.replaceChildren();
    const same = sameFingerprint(question.fingerprint, typedKey.value);
    setText(keyResult, same === null ? '' : same ? t('Same fingerprint') : t('Not the same fingerprint'));
    keyResult.className = same === false ? 'field-problem' : 'line-sub';
    if (!keyBox.childElementCount) {
      keyBox.replaceChildren(
        h('p', { class: 'banner', dataset: { kind: 'warning' }, text: question.message.replace(question.fingerprint, '').trim() }),
        h('p', { class: 'mono', text: question.fingerprint, attrs: { 'aria-label': `${t('Fingerprint of the server’s key')}: ${question.fingerprint}` } }),
        field(t('Fingerprint you were given'), typedKey), keyResult);
    }
  }

  const notes = h('div');
  function drawNotes() {
    const security = inputs.security?.value;
    const host = inputs.host?.value.trim().toLowerCase() ?? '';
    let text = '';
    if (kind.id === 'smb' && security === 'guest') text = t('As a guest, nothing is signed or encrypted, so others on the network could read and change your files on the way. Only use this for a shared folder that’s open to everyone, at home.');
    else if ((kind.id === 'ftp' && security === 'none') || (kind.id === 'webdav' && host.startsWith('http://'))) text = t('Without encryption, others on the network can read your password and files. Only use this on a network you trust.');
    else if (!isNew) text = t('Saved credentials stay hidden. To replace one, enter a new one.');
    notes.replaceChildren(text ? h('p', { class: 'field-hint', text }) : '', h('p', { class: 'field-hint', text: t('“%@” keeps the keys of its connections in its own encrypted store. They go there over the encrypted connection, and never come back.', serverName) }));
  }

  /** What's needed and not there, in words, or null. A connection the server has keeps its credentials when they're empty. */
  function missing() {
    const guest = kind.id === 'smb' && inputs.security?.value === 'guest';
    for (const name of kind.fields) {
      if (name === 'privateKey' || name === 'security' || isOptional(kind.id, name)) continue;
      if (guest && name === 'username') continue;
      if (!isNew && CREDENTIALS.has(name)) continue;
      if (!inputs[name]?.value.trim()) return t('Fill in everything that’s needed to connect.');
    }
    if (kind.id === 'sftp' && isNew && !inputs.password.value && !privateKey) return t('Fill in everything that’s needed to connect.');
    if (encrypting) {
      if (!encryptionPassword.value && !savedEncryption) return t('Enter a password for encrypting files.');
      if (encryptionPassword.value !== encryptionRepeat.value) return t('The two passwords aren’t the same.');
    }
    if (kind.id === 'sftp' && isThrough && (!jumpInputs.host.value.trim() || (!jumpInputs.username.value.trim() && !ssh.jump?.hasUsername))) return t('Fill in everything that’s needed to connect.');
    return null;
  }

  /** cloud.connect's arguments, as the bridge reads them. */
  function form() {
    const values = {};
    for (const name of kind.fields) {
      const value = name === 'privateKey' ? privateKey : (inputs[name]?.value ?? '').trim();
      if (!isNew && CREDENTIALS.has(name) && value === '') continue;
      values[name] = value;
    }
    const args = { id, provider: kind.id, name: nameInput.value.trim() || kind.title, values };
    if (question) args.trusts = typedKey.value.trim() || question.fingerprint;
    if (encrypting) {
      args.encryption = { on: true, password: encryptionPassword.value, salt: encryptionSalt.value, names, folderNames, encoding, folder: encryptionFolder.value.trim() };
    } else if (savedEncryption) {
      args.encryption = { on: false };
    }
    if (kind.id === 'sftp') {
      const shell = {};
      if (certificate !== null) shell.certificate = certificate;
      if (authorities.map((item) => item.line).join('\n') !== originalAuthorities) shell.authorities = authorities.map((item) => item.line);
      if (isThrough) {
        shell.jump = { host: jumpInputs.host.value.trim(), port: jumpInputs.port.value.trim(), username: jumpInputs.username.value.trim(), password: jumpInputs.password.value, privateKey: jumpKey };
      } else if (ssh.jump) {
        shell.jump = null;
      }
      if (Object.keys(shell).length) args.ssh = shell;
    }
    return args;
  }

  const save = button(isNew ? t('Connect') : t('Save'), { kind: 'prominent', onClick: () => submit() });
  const view = sheet({
    title: isNew ? t('Add %@', kind.title) : t('Edit %@', account.name),
    wide: true,
    content: [
      isNew ? h('p', { class: 'sheet-message', text: guide(kind.id) }) : null,
      h('form', { class: 'form', on: { submit: (event) => { event.preventDefault(); submit(); } } }, ...rows, h('button', { type: 'submit', hidden: true })),
      group(t('Encryption'), toggle(t('Encrypt files before uploading'), encrypting, (on) => { encrypting = on; drawEncryption(); }), encryptionBox),
      kind.id === 'sftp' ? shellBox : null,
      keyBox, notes, problem, status,
    ],
    actions: [button(t('Cancel'), { onClick: () => view.close() }), save],
  });
  drawEncryption();
  drawShell();
  drawQuestion();
  drawNotes();

  async function submit() {
    if (busy) return;
    const mistake = missing();
    if (mistake) return setText(problem, mistake);
    // The password only goes without encryption once the person said so, for each server.
    const server = `${inputs.host?.value.trim() ?? ''}:${inputs.port?.value.trim() ?? ''}`;
    const wasPlain = !isNew && shown.security === 'none' && `${shown.host ?? ''}:${shown.port ?? ''}` === server;
    if (kind.id === 'ftp' && inputs.security?.value === 'none' && !wasPlain && plainAllowed !== server) {
      const sure = await confirm({ title: t('Send Your Password Without Encryption?'), message: t('Without encryption, others on the network can read your password and files. Only use this on a network you trust.'), yes: t('Connect Without Encryption') });
      if (!sure) return;
      plainAllowed = server;
    }
    busy = true;
    save.disabled = true;
    setText(problem, '');
    setText(status, t('Checking…'));
    try {
      const answer = await app.connection.call('cloud.connect', form(), { changes: true });
      // What was typed isn't needed here any more.
      for (const input of [...Object.values(inputs), encryptionPassword, encryptionRepeat, encryptionSalt, jumpInputs.password]) if (input.type === 'password') input.value = '';
      privateKey = '';
      jumpKey = '';
      if (answer?.canDelete === false) {
        setText(status, t('Connected. These credentials can’t delete files, so Swirl can’t either. A small test file is still in your storage.'));
        const done = button(t('Done'), { kind: 'prominent', onClick: () => view.close() });
        view.fill([...view.body.children], [done]);
        // Save, which had the focus, is gone.
        done.focus();
        return;
      }
      view.close();
      app.toast(isNew ? t('Connected') : t('Saved'), { kind: 'success' });
    } catch (error) {
      setText(status, '');
      const fingerprint = fingerprintIn(error);
      if (fingerprint) {
        // What was typed stays while it's about the same key, so it can be corrected.
        if (question?.fingerprint !== fingerprint) typedKey.value = '';
        question = { message: error.message ?? '', fingerprint };
        keyBox.replaceChildren();
        drawQuestion();
        setText(save.querySelector('.button-label') ?? save, t('Trust This Server'));
        typedKey.focus();
      } else {
        setText(problem, app.errorText(error));
      }
    } finally {
      busy = false;
      save.disabled = false;
    }
  }

  if (question) setText(save.querySelector('.button-label') ?? save, t('Trust This Server'));
  return view;
}

/** Tries a saved connection with what the server has, as saving it unchanged would. A key that changed opens its form. */
export async function testConnection(app, account) {
  try {
    await app.connection.call('cloud.connect', { id: account.id, provider: account.provider, name: account.name }, { changes: true });
    app.toast(t('Connected'), { kind: 'success' });
  } catch (error) {
    const fingerprint = fingerprintIn(error);
    if (fingerprint) return openConnection(app, { account, question: { message: error.message ?? '', fingerprint } });
    app.toast(app.errorText(error), { kind: 'error' });
  }
  return null;
}

/** Removes it there, after asking: its keys go, and its files stay at the service. */
export async function removeConnection(app, account, { done } = {}) {
  const sure = await confirm({ title: t('Remove “%@”?', account.name), message: t('Its keys are deleted from the server. Your files stay in your storage.'), yes: t('Remove'), destructive: true });
  if (!sure) return;
  const result = await app.act('cloud.remove', { id: account.id }, { topic: 'cloud', apply: (state) => ({ ...state, accounts: (state?.accounts ?? []).filter((item) => item.id !== account.id) }) });
  if (result.ok) done?.();
}

/** Asks which service to add, then opens its form. */
export function chooseService(app) {
  const view = sheet({
    title: t('Add Storage'),
    content: group(null, ...PROVIDERS.map((kind) => h('button', { type: 'button', class: 'line menu-item', on: { click: () => { view.close(); openConnection(app, { provider: kind.id }); } } },
      h('span', { class: 'line-main' }, h('span', { class: 'line-title', text: kind.title }))))),
    actions: [button(t('Cancel'), { onClick: () => view.close() })],
  });
  return view;
}

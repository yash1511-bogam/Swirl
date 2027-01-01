// The screens before the page is connected: signing in (a passkey first, or a name, password and code) and setting up this
// browser from an invitation (Docs/REMOTE.md, "Signing in").

import { h, icon, setText } from './dom.js';
import { t, N, duration } from './i18n.js';
import { button, field, toast, announce } from './ui.js';
import { qrElement } from './qr.js';
import {
  acceptInvitation, conditionalPossible, describeBrowser, passkeysPossible, registerPasskey, registerPassword,
  signInWithPasskey, signInWithPassword,
} from './auth.js';

export const RIGHTS = {
  look: { name: N('Look'), about: N('Sees transfers, downloads, feeds, the cloud and the settings.') },
  add: { name: N('Add'), about: N('Also adds torrents, magnet links, feed items and video or audio.') },
  control: { name: N('Control'), about: N('Also pauses, resumes, removes from the list, prioritizes, moves and plays.') },
  manage: { name: N('Manage'), about: N('Also changes settings, feeds and cloud connections, deletes files and manages devices.') },
};

const MIN_PASSWORD = 10;

function problemText(error, signingIn = false) {
  switch (error?.code) {
    case 'wrong':
      return t('The name, password or code isn’t right.');
    case 'wait':
      return t('Too many tries. Try again in %@.', duration(error.retryAfter || 60));
    case 'expired':
      return signingIn ? t('That took too long. Try again.') : t('This has expired. Ask for a new invitation.');
    case 'unreachable':
      return t('Swirl Server can’t be reached. Check the connection and try again.');
    case 'exists':
      return t('This browser has a passkey for this server already.');
    case 'passkey':
      return t('The passkey didn’t work: %@', error.message || t('Something went wrong'));
    case 'invalid':
      return t('Something in it isn’t right.');
    default:
      return error?.message || t('Something went wrong');
  }
}

function card(...children) {
  return h('main', { class: 'welcome', id: 'main' }, h('div', { class: 'welcome-card' }, h('img', { class: 'mark', src: '/icons/icon.svg', alt: '' }), ...children));
}

function problemLine() {
  return h('p', { class: 'field-problem', attrs: { role: 'alert' } });
}

/** Signing in. `done(session)` gets the session; `invited(secret|code)` starts setting up from an invitation. */
export function signInScreen(root, { passkeys: serverOffersPasskeys, done, invited, serverName }) {
  const device = describeBrowser();
  const canPasskey = passkeysPossible() && serverOffersPasskeys !== false;
  const problem = problemLine();
  let conditional = null;
  let renew = null;

  // Only one request for a passkey can be open at a time, so the offer in the name field ends before any other.
  const stopConditional = () => {
    clearTimeout(renew);
    conditional?.abort();
    conditional = null;
  };

  const succeed = (session) => {
    stopConditional();
    announce(t('Signed in.'));
    done(session);
  };

  const fail = (error) => {
    if (error?.code === 'cancelled' || error?.code === 'aborted') return;
    setText(problem, problemText(error, true));
  };

  const passkeyButton = canPasskey
    ? button(t('Sign In with a Passkey'), {
        icon: 'key',
        kind: 'prominent',
        onClick: async () => {
          stopConditional();
          setText(problem, '');
          passkeyButton.disabled = true;
          try {
            succeed(await signInWithPasskey(device));
          } catch (error) {
            fail(error);
          } finally {
            passkeyButton.disabled = false;
          }
        },
      })
    : null;

  const name = h('input', { type: 'text', autocomplete: canPasskey ? 'username webauthn' : 'username', required: true, spellcheck: false, maxLength: 64 });
  const password = h('input', { type: 'password', autocomplete: 'current-password', required: true, maxLength: 1024 });
  const code = h('input', { type: 'text', autocomplete: 'one-time-code', inputMode: 'numeric', required: true, maxLength: 6, attrs: { pattern: '[0-9]{6}', class: 'code-input' } });
  const submit = h('button', { type: 'submit', class: 'button button-prominent', text: t('Sign In') });
  const form = h(
    'form',
    {
      class: 'form',
      attrs: { 'aria-label': t('Sign In with a Password') },
      on: {
        submit: async (event) => {
          event.preventDefault();
          setText(problem, '');
          const digits = code.value.replace(/\D/g, '');
          if (!name.value.trim() || !password.value || digits.length !== 6) {
            setText(problem, t('Fill in the name, the password and the six digits of the code.'));
            return;
          }
          stopConditional();
          submit.disabled = true;
          try {
            succeed(await signInWithPassword(name.value.trim(), password.value, digits, device));
          } catch (error) {
            fail(error);
            code.value = '';
            code.focus();
          } finally {
            submit.disabled = false;
          }
        },
      },
    },
    field(t('Name'), name),
    field(t('Password'), password),
    field(t('Code from the Authenticator App'), code),
    submit,
  );

  const inviteCode = h('input', { type: 'text', autocomplete: 'off', inputMode: 'numeric', maxLength: 9, attrs: { class: 'code-input' } });
  const inviteForm = h(
    'form',
    {
      class: 'form',
      hidden: true,
      on: {
        submit: (event) => {
          event.preventDefault();
          const digits = inviteCode.value.replace(/\D/g, '');
          if (digits.length !== 8) {
            setText(problem, t('The code has eight digits.'));
            return;
          }
          stopConditional();
          invited({ code: digits });
        },
      },
    },
    field(t('Invitation Code'), inviteCode, t('The eight digits that Swirl shows where the invitation was made.')),
    h('button', { type: 'submit', class: 'button button-prominent', text: t('Continue') }),
  );
  inviteForm.id = 'invitation-form';
  const inviteToggle = button(t('I Have an Invitation'), {
    icon: 'link',
    attrs: { 'aria-expanded': 'false', 'aria-controls': inviteForm.id },
    onClick: () => {
      inviteForm.hidden = !inviteForm.hidden;
      inviteToggle.setAttribute('aria-expanded', String(!inviteForm.hidden));
      if (!inviteForm.hidden) inviteCode.focus();
    },
  });

  root.replaceChildren(
    card(
      h('h1', { text: t('Sign In to Swirl') }),
      h('p', { class: 'lead', text: serverName ? t('Control Swirl on “%@” from this browser.', serverName) : t('Control Swirl Server from this browser.') }),
      passkeyButton,
      canPasskey ? h('p', { class: 'divider', text: t('or') }) : h('p', { class: 'field-hint', text: t('Passkeys need the server’s name with a certificate this browser trusts, so here it’s the password and the code.') }),
      form,
      problem,
      inviteToggle,
      inviteForm,
    ),
  );
  (passkeyButton ?? name).focus();

  // Passkeys offered in the name field's suggestions, where the browser can. The server's challenge lasts two minutes, so the
  // offer is made again before it ends, and after one that ended.
  const offer = () => {
    clearTimeout(renew);
    conditional?.abort();
    if (!root.contains(form)) return;
    const controller = new AbortController();
    conditional = controller;
    renew = setTimeout(offer, 100_000);
    signInWithPasskey(device, { mediation: 'conditional', signal: controller.signal }).then(succeed, (error) => {
      if (controller !== conditional) return;
      if (error?.code === 'expired') offer();
      else fail(error);
    });
  };
  conditionalPossible().then((possible) => {
    if (possible) offer();
  });
  return stopConditional;
}

/** Setting up this browser from an invitation: a passkey, or a password with a code. */
export async function invitationScreen(root, { invitation, done, cancel }) {
  const device = describeBrowser();
  const problem = problemLine();
  root.replaceChildren(card(h('h1', { text: t('Set Up This Browser') }), h('p', { class: 'lead', text: t('Checking the invitation…') }), problem));
  let info;
  try {
    info = await acceptInvitation(invitation, device);
  } catch (error) {
    root.replaceChildren(card(h('h1', { text: t('Set Up This Browser') }), h('p', { class: 'lead', text: problemText(error) }), button(t('Back'), { kind: 'prominent', onClick: cancel })));
    return;
  }
  const right = RIGHTS[info.rights] ?? RIGHTS.look;
  const canPasskey = passkeysPossible() && info.passkeys !== false;

  const passkeyButton = canPasskey
    ? button(t('Create a Passkey'), {
        icon: 'key',
        kind: 'prominent',
        onClick: async () => {
          setText(problem, '');
          passkeyButton.disabled = true;
          try {
            const session = await registerPasskey(info.invite);
            toast(t('This browser can now sign in with its passkey.'), { kind: 'success' });
            done(session);
          } catch (error) {
            if (error.code !== 'cancelled') setText(problem, problemText(error));
          } finally {
            passkeyButton.disabled = false;
          }
        },
      })
    : null;

  const name = h('input', { type: 'text', value: info.name ?? info.person ?? '', autocomplete: 'username', spellcheck: false, maxLength: 64 });
  const password = h('input', { type: 'password', autocomplete: 'new-password', minLength: MIN_PASSWORD, maxLength: 1024 });
  const again = h('input', { type: 'password', autocomplete: 'new-password', maxLength: 1024 });
  const code = h('input', { type: 'text', autocomplete: 'one-time-code', inputMode: 'numeric', maxLength: 6, attrs: { class: 'code-input' } });
  const totp = info.totp ?? {};
  // Only the authenticator's own kind of address becomes a link and a code.
  const uri = typeof totp.uri === 'string' && totp.uri.startsWith('otpauth://') ? totp.uri : null;
  const secret = typeof totp.secret === 'string' ? totp.secret : null;
  const qr = uri ? qrElement(uri, t('QR code for the authenticator app')) : null;
  const passwordForm = h(
    'form',
    {
      class: 'form',
      hidden: canPasskey,
      on: {
        submit: async (event) => {
          event.preventDefault();
          setText(problem, '');
          const digits = code.value.replace(/\D/g, '');
          if (!name.value.trim()) return setText(problem, t('The sign-in needs a name.'));
          if (password.value.length < MIN_PASSWORD) return setText(problem, t('The password needs at least %lld characters.', MIN_PASSWORD));
          if (password.value !== again.value) return setText(problem, t('The passwords aren’t the same.'));
          if (digits.length !== 6) return setText(problem, t('Type the six digits the authenticator app shows now.'));
          try {
            done(await registerPassword(info.invite, name.value.trim(), password.value, digits));
          } catch (error) {
            setText(problem, problemText(error));
          }
          return undefined;
        },
      },
    },
    field(t('Name'), name, t('What you’ll type to sign in.')),
    field(t('Password'), password, t('At least %lld characters.', MIN_PASSWORD)),
    field(t('Repeat Password'), again),
    h('div', { class: 'field' },
      h('p', { class: 'field-label', text: t('Authenticator App') }),
      h('p', { class: 'field-hint', text: t('Scan the code with an authenticator app, or type the key into it. Then type the six digits it shows.') }),
      qr,
      secret ? h('p', { class: 'secret', text: secret.replace(/(.{4})/g, '$1 ').trim(), attrs: { 'aria-label': t('Key for the authenticator app') } }) : null,
      uri ? h('a', { href: uri, text: t('Open in the Authenticator App') }) : null,
    ),
    field(t('Code from the Authenticator App'), code),
    h('button', { type: 'submit', class: 'button button-prominent', text: t('Set Up') }),
  );
  passwordForm.id = 'password-setup';
  const other = canPasskey
    ? button(t('Use a Password and a Code Instead'), {
        attrs: { 'aria-expanded': 'false', 'aria-controls': passwordForm.id },
        onClick: () => {
          passwordForm.hidden = !passwordForm.hidden;
          other.setAttribute('aria-expanded', String(!passwordForm.hidden));
          if (!passwordForm.hidden) name.focus();
        },
      })
    : h('p', { class: 'field-hint', text: t('Passkeys need the server’s name with a certificate this browser trusts, so here it’s the password and the code.') });

  root.replaceChildren(
    card(
      h('h1', { text: t('Set Up This Browser') }),
      h('p', { class: 'lead', text: t('For %@, with the right “%@”.', info.person ?? '', t(right.name)) }),
      h('p', { class: 'field-hint' }, icon('info'), ' ', t(right.about)),
      passkeyButton,
      other,
      passwordForm,
      problem,
      button(t('Cancel'), { onClick: cancel }),
    ),
  );
  (passkeyButton ?? name).focus();
}

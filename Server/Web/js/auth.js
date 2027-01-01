// Signing in to the server's web page: passkeys first (WebAuthn), or a password with a code from an authenticator app, and
// invitations that set either of them up. The requests are those of Docs/REMOTE.md, "Signing in".

const TIMEOUT = 20_000;
const MAX_ANSWER = 64 * 1024;

export class SignInError extends Error {
  constructor(code, message = '', retryAfter = 0) {
    super(message || code);
    this.code = code;
    this.retryAfter = retryAfter;
  }
}

async function request(method, path, body) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT);
  let response;
  try {
    response = await fetch(path, {
      method,
      credentials: 'same-origin',
      cache: 'no-store',
      redirect: 'error',
      headers: body === undefined ? { Accept: 'application/json' } : { Accept: 'application/json', 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: controller.signal,
    });
  } catch {
    clearTimeout(timer);
    throw new SignInError('unreachable');
  }
  // The answer has the same time limit as the request, and a size limit before it's read.
  const length = Number(response.headers.get('Content-Length'));
  const text = response.status === 204 || length > MAX_ANSWER ? '' : await response.text().catch(() => '');
  clearTimeout(timer);
  let answer = null;
  if (text && text.length <= MAX_ANSWER) {
    try {
      answer = JSON.parse(text);
    } catch {
      answer = null;
    }
  }
  if (response.ok) return { status: response.status, answer };
  const error = answer && typeof answer.error === 'object' && answer.error ? answer.error : {};
  const wait = Number(error.retryAfter ?? response.headers.get('Retry-After')) || 0;
  const code = typeof error.code === 'string' ? error.code : response.status === 429 ? 'wait' : response.status === 401 ? 'wrong' : 'failed';
  const failure = new SignInError(code, typeof error.message === 'string' ? error.message : '', wait);
  failure.status = response.status;
  failure.answer = answer;
  throw failure;
}

function isSession(answer) {
  return answer && typeof answer === 'object' && answer.device && typeof answer.device.id === 'string';
}

/** The session the cookie stands for: {signedIn: true, session} or {signedIn: false, passkeys}. */
export async function currentSession() {
  try {
    const { answer } = await request('GET', '/api/session');
    if (isSession(answer)) return { signedIn: true, session: answer };
    return { signedIn: false, passkeys: true };
  } catch (error) {
    if (error.status === 401) return { signedIn: false, passkeys: error.answer?.passkeys !== false };
    throw error;
  }
}

export async function signOut(everywhere = false) {
  await request('POST', '/api/sign-out', everywhere ? { everywhere: true } : {});
}

// Base64url without padding, as WebAuthn's JSON forms have it.
export function toBase64url(buffer) {
  const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '');
}

export function fromBase64url(text) {
  if (typeof text !== 'string' || !/^[A-Za-z0-9_-]*$/.test(text)) throw new SignInError('invalid');
  const padded = text.replaceAll('-', '+').replaceAll('_', '/') + '='.repeat((4 - (text.length % 4)) % 4);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes.buffer;
}

function credentials(list) {
  return Array.isArray(list) ? list.map((item) => ({ ...item, id: fromBase64url(item.id) })) : undefined;
}

/** PublicKeyCredentialCreationOptions from the server's JSON. */
export function creationOptions(json) {
  if (typeof PublicKeyCredential !== 'undefined' && typeof PublicKeyCredential.parseCreationOptionsFromJSON === 'function') {
    return PublicKeyCredential.parseCreationOptionsFromJSON(json);
  }
  return { ...json, challenge: fromBase64url(json.challenge), user: { ...json.user, id: fromBase64url(json.user.id) }, excludeCredentials: credentials(json.excludeCredentials) ?? [] };
}

/** PublicKeyCredentialRequestOptions from the server's JSON. */
export function requestOptions(json) {
  if (typeof PublicKeyCredential !== 'undefined' && typeof PublicKeyCredential.parseRequestOptionsFromJSON === 'function') {
    return PublicKeyCredential.parseRequestOptionsFromJSON(json);
  }
  return { ...json, challenge: fromBase64url(json.challenge), allowCredentials: credentials(json.allowCredentials) ?? [] };
}

/** A credential in the JSON form the server takes, as `toJSON()` makes it where the browser has that. */
export function credentialJSON(credential) {
  if (typeof credential.toJSON === 'function') return credential.toJSON();
  const response = credential.response;
  const json = { clientDataJSON: toBase64url(response.clientDataJSON) };
  if (response.attestationObject) json.attestationObject = toBase64url(response.attestationObject);
  if (response.authenticatorData) json.authenticatorData = toBase64url(response.authenticatorData);
  if (response.signature) json.signature = toBase64url(response.signature);
  if (response.userHandle) json.userHandle = toBase64url(response.userHandle);
  if (typeof response.getTransports === 'function') json.transports = response.getTransports();
  if (typeof response.getPublicKey === 'function') {
    const key = response.getPublicKey();
    if (key) json.publicKey = toBase64url(key);
  }
  if (typeof response.getPublicKeyAlgorithm === 'function') json.publicKeyAlgorithm = response.getPublicKeyAlgorithm();
  if (typeof response.getAuthenticatorData === 'function' && !json.authenticatorData) json.authenticatorData = toBase64url(response.getAuthenticatorData());
  return {
    id: credential.id,
    rawId: toBase64url(credential.rawId),
    type: credential.type,
    authenticatorAttachment: credential.authenticatorAttachment ?? undefined,
    clientExtensionResults: credential.getClientExtensionResults?.() ?? {},
    response: json,
  };
}

/** Whether this browser, at this address, can use passkeys: a name with a certificate it trusts, never a bare address. */
export function passkeysPossible() {
  if (typeof window === 'undefined' || !window.isSecureContext || typeof PublicKeyCredential === 'undefined') return false;
  const host = location.hostname;
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host) || host.startsWith('[') || host.includes(':')) return false;
  return true;
}

export async function conditionalPossible() {
  try {
    return passkeysPossible() && typeof PublicKeyCredential.isConditionalMediationAvailable === 'function' && (await PublicKeyCredential.isConditionalMediationAvailable());
  } catch {
    return false;
  }
}

/** Signs in with a passkey. `mediation` "conditional" waits for the person to pick one from the name field's suggestions. */
export async function signInWithPasskey(device, { mediation, signal } = {}) {
  const { answer } = await request('POST', '/api/passkey/options', {});
  if (!answer?.publicKey) throw new SignInError('failed');
  let credential;
  try {
    credential = await navigator.credentials.get({ publicKey: requestOptions(answer.publicKey), mediation, signal });
  } catch (error) {
    throw new SignInError(error?.name === 'AbortError' ? 'aborted' : error?.name === 'NotAllowedError' ? 'cancelled' : 'passkey', error?.message ?? '');
  }
  if (!credential) throw new SignInError('cancelled');
  const { answer: session } = await request('POST', '/api/passkey/sign-in', { credential: credentialJSON(credential), device });
  if (!isSession(session)) throw new SignInError('failed');
  return session;
}

export async function signInWithPassword(name, password, code, device) {
  const { answer } = await request('POST', '/api/password/sign-in', { name, password, code, device });
  if (!isSession(answer)) throw new SignInError('failed');
  return answer;
}

/** Takes an invitation by its secret from the link or the typed code: {invite, person, name, rights, expires, passkeys, totp}. */
export async function acceptInvitation({ secret, code }, device) {
  const { answer } = await request('POST', '/api/invite', secret ? { secret, device } : { code, device });
  if (!answer?.invite) throw new SignInError('failed');
  return answer;
}

export async function registerPasskey(invite) {
  const { answer } = await request('POST', '/api/passkey/register-options', { invite });
  if (!answer?.publicKey) throw new SignInError('failed');
  let credential;
  try {
    credential = await navigator.credentials.create({ publicKey: creationOptions(answer.publicKey) });
  } catch (error) {
    throw new SignInError(error?.name === 'InvalidStateError' ? 'exists' : error?.name === 'NotAllowedError' ? 'cancelled' : 'passkey', error?.message ?? '');
  }
  if (!credential) throw new SignInError('cancelled');
  const { answer: session } = await request('POST', '/api/passkey/register', { invite, credential: credentialJSON(credential) });
  if (!isSession(session)) throw new SignInError('failed');
  return session;
}

export async function registerPassword(invite, name, password, code) {
  const { answer } = await request('POST', '/api/password/register', { invite, name, password, code });
  if (!isSession(answer)) throw new SignInError('failed');
  return answer;
}

/** What this browser is, for the list of devices: "Firefox on Linux". Proper names, so in no language of their own. */
export function describeBrowser() {
  const agent = navigator.userAgent ?? '';
  const data = navigator.userAgentData;
  const brand = data?.brands?.map((item) => item.brand).find((name) => !/not.a.brand|chromium/i.test(name));
  const browser =
    brand ?? (/Firefox\//.test(agent) ? 'Firefox' : /Edg\//.test(agent) ? 'Edge' : /Chrome\//.test(agent) ? 'Chrome' : /Safari\//.test(agent) ? 'Safari' : 'Browser');
  const system =
    data?.platform ||
    (/iPhone/.test(agent) ? 'iPhone' : /iPad/.test(agent) ? 'iPad' : /Android/.test(agent) ? 'Android' : /Mac OS X/.test(agent) ? 'macOS' : /Windows/.test(agent) ? 'Windows' : /CrOS/.test(agent) ? 'ChromeOS' : /Linux/.test(agent) ? 'Linux' : 'Web');
  // No English between them: the name shows in every language.
  return { name: `${browser} · ${system}`.slice(0, 64), system: 'web' };
}

/** The secret of an invitation link (#invite=…), which is taken out of the address at once so it isn't kept in the history;
 *  a fragment that only looks like one goes too. */
export function takeInvitationFromAddress() {
  if (!/(?:^#|&)invite=/.test(location.hash)) return null;
  const match = /(?:^#|&)invite=([A-Za-z0-9_-]{16,64})(?:&|$)/.exec(location.hash);
  history.replaceState(null, '', location.pathname + location.search);
  return match ? match[1] : null;
}

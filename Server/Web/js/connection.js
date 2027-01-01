// The connection to the server: remote control's messages (Docs/REMOTE.md, "Messages"), one JSON object in each text
// message of a WebSocket, as "The web page" there describes. It sends calls, keeps them until they're answered, sends again
// what a lost connection left unanswered (with the same `once` key, so the server doesn't do it twice), and connects again
// after 1, 2, 4 … up to 60 seconds.

export const PROTOCOL = 'swirl-web.1';
const VERSIONS = [1];
const CAPABILITIES = ['patch', 'once'];
const PING_EVERY = 30_000;
// The server ends a connection after 90 seconds without a message; the page gives up a little sooner.
const SILENT_LIMIT = 75_000;
// The server keeps the answers to `once` calls for 10 minutes.
const RESEND_WITHIN = 9 * 60_000;
const MAX_RECEIVED = 32 * 1024 * 1024;
const MAX_SENT = 4 * 1024 * 1024;
// The server allows 16 calls at once on a connection.
const AT_ONCE = 12;
const MAX_WAIT = 60;

/** Reasons of `bye` after which connecting again can't help. */
const FINAL = new Set(['removed', 'expired', 'unknown', 'version']);

export class RemoteError extends Error {
  constructor(code, message = '', detail = undefined) {
    super(message || code);
    this.code = code;
    this.detail = detail;
  }
}

function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export class Connection extends EventTarget {
  #url;
  #device;
  #open;
  #now;
  #uuid;
  #checkSession;
  #timers;
  #socket = null;
  #phase = 'idle';
  #welcome = null;
  #nextId = 1;
  #queue = new Map();
  #sent = new Map();
  #nextKey = 1;
  #wait = 1;
  #retry = null;
  #ping = null;
  #watchdog = null;
  #lastHeard = 0;
  #pings = 0;
  #wanted = new Set();
  #watching = new Set();
  #ended = null;

  /**
   * @param url the socket's address, wss://<host>/api/socket
   * @param device {name, system, app} for `hello`
   * @param checkSession resolves to "signedIn", "signedOut" or "unreachable", asked when a connection couldn't be opened
   */
  constructor({ url, device, checkSession, open, now, uuid, timers }) {
    super();
    this.#url = url;
    this.#device = device;
    this.#checkSession = checkSession ?? (async () => 'unreachable');
    this.#open = open ?? ((address, protocol) => new WebSocket(address, protocol));
    this.#now = now ?? (() => Date.now());
    this.#uuid = uuid ?? (() => crypto.randomUUID());
    this.#timers = timers ?? { set: (f, ms) => setTimeout(f, ms), clear: (id) => clearTimeout(id), every: (f, ms) => setInterval(f, ms), stop: (id) => clearInterval(id) };
  }

  get phase() {
    return this.#phase;
  }

  /** What the server said in `welcome`, kept up to date by `device`: {version, capabilities, server, device, methods, topics, limits}. */
  get welcome() {
    return this.#welcome;
  }

  get ended() {
    return this.#ended;
  }

  /** Whether the server lets this device call a method. */
  can(method) {
    return this.#welcome?.methods.has(method) ?? false;
  }

  start() {
    if (this.#ended || this.#socket) return;
    this.#connect();
  }

  /** Closes the connection for good, such as when the person signs out. Unanswered calls fail. */
  stop(reason = 'leaving') {
    this.#end(reason, false);
  }

  /** Connects at once instead of waiting, such as when the network came back or the page is shown again. */
  wake() {
    if (this.#ended) return;
    if (this.#phase === 'waiting') {
      this.#timers.clear(this.#retry);
      this.#retry = null;
      this.#connect();
    } else if (this.#phase === 'open' && this.#now() - this.#lastHeard > PING_EVERY) {
      this.#send({ type: 'ping', n: ++this.#pings });
    }
  }

  /**
   * Calls a method of the bridge's language. `changes` gives the call a `once` key: it may be sent again after a lost
   * connection, and the server then answers with the first answer instead of doing it twice.
   */
  call(method, args = {}, { changes = false } = {}) {
    if (this.#ended) return Promise.reject(new RemoteError(this.#ended));
    return new Promise((resolve, reject) => {
      const key = this.#nextKey++;
      this.#queue.set(key, { key, method, args, once: changes ? this.#uuid() : undefined, first: this.#now(), wasSent: false, resolve, reject });
      // A change that couldn't be sent for so long isn't sent later by surprise; the screen takes it back instead.
      if (changes) this.#timers.set(() => this.#expire(key), RESEND_WITHIN + 1_000);
      this.#flush();
    });
  }

  #expire(key) {
    const call = this.#queue.get(key);
    if (!call || call.id !== undefined) return;
    this.#queue.delete(key);
    call.reject(new RemoteError(call.wasSent ? 'lost' : 'unsent'));
  }

  /** The topics the page wants; the server sends each whole first, then what changes. */
  watch(topics) {
    this.#wanted = new Set(topics);
    if (this.#phase === 'open') this.#syncWatches();
  }

  /** Asks for a topic whole again, when a change didn't fit the state the page has. */
  resync(topic) {
    if (this.#phase === 'open') this.#send({ type: 'resync', topics: [topic] });
  }

  #setPhase(phase) {
    if (this.#phase === phase) return;
    this.#phase = phase;
    this.dispatchEvent(new CustomEvent('phase', { detail: { phase } }));
  }

  #connect() {
    if (this.#socket) return;
    this.#setPhase('connecting');
    let socket;
    try {
      socket = this.#open(this.#url, PROTOCOL);
    } catch {
      this.#lost(false);
      return;
    }
    this.#socket = socket;
    let greeted = false;
    socket.onopen = () => {
      if (socket !== this.#socket) return;
      this.#lastHeard = this.#now();
      this.#send({ type: 'hello', versions: VERSIONS, capabilities: CAPABILITIES, device: this.#device });
    };
    socket.onmessage = (message) => {
      if (socket !== this.#socket) return;
      if (typeof message.data !== 'string') {
        // Only text messages belong to the language.
        this.#drop();
        return;
      }
      if (this.#receive(message.data) === 'welcome') greeted = true;
    };
    socket.onclose = () => {
      if (socket !== this.#socket) return;
      this.#socket = null;
      this.#lost(greeted);
    };
    socket.onerror = () => {
      // A close follows every error, and that's where it's handled.
    };
  }

  #drop() {
    const socket = this.#socket;
    if (!socket) return;
    try {
      socket.close(4000);
    } catch {
      // Already closing.
    }
  }

  #receive(text) {
    this.#lastHeard = this.#now();
    if (text.length > MAX_RECEIVED) {
      this.#drop();
      return null;
    }
    let message;
    try {
      message = JSON.parse(text);
    } catch {
      this.#drop();
      return null;
    }
    if (!isObject(message) || typeof message.type !== 'string') {
      this.#drop();
      return null;
    }
    switch (message.type) {
      case 'welcome':
        return this.#welcomed(message) ? 'welcome' : null;
      case 'answer':
        this.#answered(message);
        break;
      case 'state':
        if (typeof message.topic === 'string' && Number.isInteger(message.seq)) {
          this.dispatchEvent(new CustomEvent('state', { detail: { topic: message.topic, seq: message.seq, value: message.value } }));
        }
        break;
      case 'change':
        if (typeof message.topic === 'string' && Number.isInteger(message.seq) && Number.isInteger(message.base)) {
          this.dispatchEvent(new CustomEvent('change', { detail: { topic: message.topic, seq: message.seq, base: message.base, patch: message.patch } }));
        }
        break;
      case 'event':
        if (typeof message.topic === 'string') this.dispatchEvent(new CustomEvent('event', { detail: { topic: message.topic, value: message.value } }));
        break;
      case 'device':
        if (this.#welcome && isObject(message.device)) {
          this.#welcome = { ...this.#welcome, device: message.device, methods: new Set(Array.isArray(message.methods) ? message.methods.filter((m) => typeof m === 'string') : this.#welcome.methods) };
          this.dispatchEvent(new CustomEvent('device', { detail: this.#welcome }));
        }
        break;
      case 'ping':
        this.#send({ type: 'pong', n: message.n });
        break;
      case 'bye':
        this.#bye(typeof message.reason === 'string' ? message.reason : 'invalid');
        break;
      default:
      // A later version only adds messages; the ones the page doesn't know are left alone.
    }
    return message.type;
  }

  #welcomed(message) {
    if (message.version !== 1 || !Array.isArray(message.methods) || !Array.isArray(message.topics) || !isObject(message.device)) {
      this.#drop();
      return false;
    }
    this.#welcome = {
      version: message.version,
      capabilities: new Set(Array.isArray(message.capabilities) ? message.capabilities : []),
      server: isObject(message.server) ? message.server : {},
      device: message.device,
      methods: new Set(message.methods.filter((m) => typeof m === 'string')),
      topics: new Set(message.topics.filter((m) => typeof m === 'string')),
      limits: isObject(message.limits) ? message.limits : {},
    };
    this.#wait = 1;
    this.#watching = new Set();
    this.#startTimers();
    this.#setPhase('open');
    this.dispatchEvent(new CustomEvent('welcome', { detail: this.#welcome }));
    this.#syncWatches();
    this.#flush();
    return true;
  }

  #answered(message) {
    if (!Number.isInteger(message.id)) return;
    const key = this.#sent.get(message.id);
    if (key === undefined) return;
    this.#sent.delete(message.id);
    const call = this.#queue.get(key);
    if (!call) return;
    this.#queue.delete(key);
    if (isObject(message.error)) {
      const { code, message: words, detail } = message.error;
      call.reject(new RemoteError(typeof code === 'string' ? code : 'failed', typeof words === 'string' ? words : '', detail));
    } else {
      call.resolve(message.ok ?? null);
    }
    this.#flush();
  }

  #bye(reason) {
    if (FINAL.has(reason)) {
      this.#end(reason, true);
      return;
    }
    // Shutting down, limits and the like: the socket closes next, and the page connects again later.
    if (reason === 'limits' || reason === 'shutdown') this.#wait = Math.max(this.#wait, 4);
  }

  #syncWatches() {
    const topics = this.#welcome?.topics ?? new Set();
    const wanted = [...this.#wanted].filter((topic) => topics.has(topic));
    const added = wanted.filter((topic) => !this.#watching.has(topic));
    const removed = [...this.#watching].filter((topic) => !this.#wanted.has(topic));
    if (added.length) this.#send({ type: 'watch', topics: added });
    if (removed.length) this.#send({ type: 'unwatch', topics: removed });
    this.#watching = new Set(wanted);
  }

  #flush() {
    if (this.#phase !== 'open') return;
    const now = this.#now();
    for (const call of this.#queue.values()) {
      if (call.id !== undefined) continue;
      if (this.#sent.size >= AT_ONCE) break;
      if (call.once && now - call.first > RESEND_WITHIN) {
        // Whether it was done can't be known any more, so it isn't tried again.
        this.#queue.delete(call.key);
        call.reject(new RemoteError(call.wasSent ? 'lost' : 'unsent'));
        continue;
      }
      if (!this.can(call.method)) {
        this.#queue.delete(call.key);
        call.reject(new RemoteError('unknownMethod', '', call.method));
        continue;
      }
      const id = this.#nextId++;
      const message = { type: 'call', id, method: call.method, arguments: call.args ?? {} };
      if (call.once) message.once = call.once;
      const text = JSON.stringify(message);
      // The server counts bytes of UTF-8, which can be three for one character of a name.
      if (text.length * 3 > MAX_SENT && new TextEncoder().encode(text).length > MAX_SENT) {
        this.#queue.delete(call.key);
        call.reject(new RemoteError('tooLarge'));
        continue;
      }
      call.id = id;
      call.wasSent = true;
      this.#sent.set(id, call.key);
      this.#socket.send(text);
    }
  }

  #send(message) {
    const socket = this.#socket;
    if (!socket || socket.readyState !== 1) return;
    socket.send(JSON.stringify(message));
  }

  #startTimers() {
    this.#stopTimers();
    this.#ping = this.#timers.every(() => this.#send({ type: 'ping', n: ++this.#pings }), PING_EVERY);
    this.#watchdog = this.#timers.every(() => {
      if (this.#now() - this.#lastHeard > SILENT_LIMIT) this.#drop();
    }, 5_000);
  }

  #stopTimers() {
    if (this.#ping !== null) this.#timers.stop(this.#ping);
    if (this.#watchdog !== null) this.#timers.stop(this.#watchdog);
    this.#ping = null;
    this.#watchdog = null;
  }

  // The connection ended without a final `bye`: what was sent and not answered goes again on the next one.
  async #lost(wasGreeted) {
    this.#stopTimers();
    const now = this.#now();
    for (const call of this.#queue.values()) {
      if (call.id === undefined) continue;
      this.#sent.delete(call.id);
      call.id = undefined;
      if (!call.once && call.wasSent) {
        // A call that only reads is simply asked again.
        call.wasSent = false;
        call.first = now;
      } else if (call.once && now - call.first > RESEND_WITHIN) {
        // Too late to be sent again, and whether it was done can't be known; the screen takes it back now, not on the next
        // connection, which may be long in coming.
        this.#queue.delete(call.key);
        call.reject(new RemoteError('lost'));
      }
    }
    this.#sent.clear();
    if (this.#ended) return;
    this.#setPhase('waiting');
    if (!wasGreeted) {
      // A browser doesn't tell why a socket couldn't open; a session that ended is the one reason worth knowing.
      const session = await this.#checkSession().catch(() => 'unreachable');
      // Meanwhile the page may have connected again by itself, when the network came back or it was shown again.
      if (this.#ended || this.#phase !== 'waiting' || this.#socket) return;
      if (session === 'signedOut') {
        this.#end('expired', true);
        return;
      }
    }
    const jitter = 0.8 + Math.random() * 0.4;
    const delay = Math.round(this.#wait * 1000 * jitter);
    this.#wait = Math.min(MAX_WAIT, this.#wait * 2);
    this.#retry = this.#timers.set(() => {
      this.#retry = null;
      if (!this.#ended) this.#connect();
    }, delay);
  }

  #end(reason, fromServer) {
    if (this.#ended) return;
    this.#ended = reason;
    this.#stopTimers();
    if (this.#retry !== null) this.#timers.clear(this.#retry);
    this.#retry = null;
    const socket = this.#socket;
    this.#socket = null;
    if (socket) {
      try {
        if (!fromServer && socket.readyState === 1) socket.send(JSON.stringify({ type: 'bye', reason: 'leaving' }));
        socket.close(1000);
      } catch {
        // Already closed.
      }
    }
    for (const call of this.#queue.values()) call.reject(new RemoteError(reason));
    this.#queue.clear();
    this.#sent.clear();
    this.#setPhase('ended');
    this.dispatchEvent(new CustomEvent('ended', { detail: { reason } }));
  }
}

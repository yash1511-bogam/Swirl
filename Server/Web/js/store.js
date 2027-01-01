// What the page knows of the server: each topic's state as it travels, with its sequence number, and what the screens see,
// which is that state in the bridge's form with the person's own changes on top until the server confirms or refuses them.

import { applyPatch, unflatten } from './patch.js';

// After the server confirmed a change, its own state shows it within a second or two (updates come at most once a second).
const CONFIRMED_FOR = 2_500;

// Frames don't come while the page is hidden, and the tab's title still shows the speeds then.
const nextFrame = (f) => (typeof requestAnimationFrame === 'function' && typeof document !== 'undefined' && !document.hidden ? requestAnimationFrame(f) : setTimeout(f, 16));

export class Store extends EventTarget {
  #topics = new Map();
  #overlays = [];
  #listeners = new Map();
  #dirty = new Set();
  #scheduled = false;
  #nextOverlay = 1;
  #now;

  constructor({ now } = {}) {
    super();
    this.#now = now ?? (() => Date.now());
  }

  #entry(topic) {
    let entry = this.#topics.get(topic);
    if (!entry) {
      entry = { seq: null, raw: undefined, plain: undefined, view: undefined, old: false, received: 0 };
      this.#topics.set(topic, entry);
    }
    return entry;
  }

  has(topic) {
    return this.#topics.get(topic)?.raw !== undefined;
  }

  seq(topic) {
    return this.#topics.get(topic)?.seq ?? null;
  }

  /** Whether the state is the last one known rather than the server's current one. */
  isOld(topic) {
    return this.#topics.get(topic)?.old ?? true;
  }

  /** When the state came from the server, in milliseconds since 1970. */
  received(topic) {
    return this.#topics.get(topic)?.received ?? 0;
  }

  /** The state as the screens see it, or undefined before there's one. */
  value(topic) {
    const entry = this.#topics.get(topic);
    if (!entry || entry.raw === undefined) return undefined;
    if (entry.view === undefined) {
      entry.plain ??= unflatten(topic, entry.raw);
      let view = entry.plain;
      for (const overlay of this.#overlays) {
        if (overlay.topic !== topic) continue;
        try {
          view = overlay.apply(view) ?? view;
        } catch {
          // A change that doesn't fit the state any more simply isn't shown.
        }
      }
      entry.view = view;
    }
    return entry.view;
  }

  /** A whole state from the server. `old` is for one the page kept from before. */
  setState(topic, seq, value, { old = false, received } = {}) {
    const entry = this.#entry(topic);
    entry.seq = seq;
    entry.raw = value;
    entry.plain = undefined;
    entry.view = undefined;
    entry.old = old;
    entry.received = received ?? this.#now();
    this.#changed(topic);
  }

  /** A change from the server, which only fits the state `base`. False means the page has to ask for the whole state. */
  change(topic, seq, base, patch) {
    const entry = this.#topics.get(topic);
    if (!entry || entry.raw === undefined || entry.old || entry.seq !== base) return false;
    entry.raw = applyPatch(entry.raw, patch);
    entry.seq = seq;
    entry.plain = undefined;
    entry.view = undefined;
    entry.received = this.#now();
    this.#changed(topic);
    return true;
  }

  /** The connection is gone: everything shown is the last state known from now on. */
  markOld() {
    for (const [topic, entry] of this.#topics) {
      if (entry.raw !== undefined && !entry.old) {
        entry.old = true;
        this.#changed(topic);
      }
    }
  }

  /** Forgets everything, such as after signing out. */
  clear() {
    const topics = [...this.#topics.keys()];
    this.#topics.clear();
    this.#overlays = [];
    for (const topic of topics) this.#changed(topic);
  }

  /** What's worth keeping for the next visit: each topic's state as it travels, with its number. */
  snapshot() {
    const result = [];
    for (const [topic, entry] of this.#topics) {
      if (entry.raw !== undefined) result.push({ topic, seq: entry.seq, raw: entry.raw, received: entry.received });
    }
    return result;
  }

  /**
   * Shows a change of the person's own at once. `apply` takes the state and gives it with the change. The result is
   * settled with the server's answer: confirmed changes stay a moment until the server's own state shows them, refused ones
   * go at once, so the screen takes them back.
   */
  optimistic(topic, apply) {
    const overlay = { key: this.#nextOverlay++, topic, apply };
    this.#overlays.push(overlay);
    this.#invalidate(topic);
    const remove = () => {
      const index = this.#overlays.indexOf(overlay);
      if (index < 0) return;
      this.#overlays.splice(index, 1);
      this.#invalidate(topic);
    };
    return {
      confirm: () => setTimeout(remove, CONFIRMED_FOR),
      revert: remove,
    };
  }

  /** Calls `listener(value, {old})` whenever the topic changes, at most once a frame. Gives back a function that stops it. */
  subscribe(topic, listener) {
    let set = this.#listeners.get(topic);
    if (!set) {
      set = new Set();
      this.#listeners.set(topic, set);
    }
    set.add(listener);
    return () => set.delete(listener);
  }

  #invalidate(topic) {
    const entry = this.#topics.get(topic);
    if (entry) entry.view = undefined;
    this.#changed(topic);
  }

  #changed(topic) {
    this.#dirty.add(topic);
    if (this.#scheduled) return;
    this.#scheduled = true;
    nextFrame(() => {
      this.#scheduled = false;
      const topics = [...this.#dirty];
      this.#dirty.clear();
      for (const changed of topics) {
        const value = this.value(changed);
        const old = this.isOld(changed);
        for (const listener of this.#listeners.get(changed) ?? []) {
          try {
            listener(value, { old });
          } catch (error) {
            // One screen's mistake doesn't stop the others.
            globalThis.reportError?.(error);
          }
        }
      }
      this.dispatchEvent(new CustomEvent('changed', { detail: { topics } }));
    });
  }
}

/** The same list with some of its items changed, for optimistic changes: `items` may be missing. */
export function changeItems(state, member, ids, change) {
  if (!state || !Array.isArray(state[member])) return state;
  const wanted = new Set(ids);
  return { ...state, [member]: state[member].map((item) => (wanted.has(item.id) ? { ...item, ...change(item) } : item)) };
}

export function withoutItems(state, member, ids) {
  if (!state || !Array.isArray(state[member])) return state;
  const unwanted = new Set(ids);
  return { ...state, [member]: state[member].filter((item) => !unwanted.has(item.id)) };
}

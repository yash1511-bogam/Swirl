// What the page keeps in the browser between visits: the last state of each topic in IndexedDB, so it shows at once while
// connecting, and the person's choices in localStorage. Signing out deletes both (Docs/REMOTE.md, "What the page keeps").

const DATABASE = 'swirl';
const STATES = 'states';
const PREFIX = 'swirl.';
// Kept states older than this aren't worth showing.
const KEEP_FOR = 7 * 24 * 3600 * 1000;

function open() {
  return new Promise((resolve, reject) => {
    if (typeof indexedDB === 'undefined') {
      reject(new Error('no IndexedDB'));
      return;
    }
    const request = indexedDB.open(DATABASE, 1);
    request.onupgradeneeded = () => {
      const database = request.result;
      if (!database.objectStoreNames.contains(STATES)) database.createObjectStore(STATES, { keyPath: 'topic' });
    };
    request.onsuccess = () => {
      const database = request.result;
      // Deleting everything after signing out mustn't wait for a connection that's still open.
      database.onversionchange = () => database.close();
      resolve(database);
    };
    request.onerror = () => reject(request.error);
    request.onblocked = () => reject(new Error('blocked'));
  });
}

function finished(transaction) {
  return new Promise((resolve, reject) => {
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error);
    transaction.onabort = () => reject(transaction.error);
  });
}

/** The kept states of one web device on one server: [{topic, seq, raw, received}]. */
export async function loadStates(owner) {
  let database;
  try {
    database = await open();
    const transaction = database.transaction(STATES, 'readonly');
    const request = transaction.objectStore(STATES).getAll();
    const rows = await new Promise((resolve, reject) => {
      request.onsuccess = () => resolve(request.result ?? []);
      request.onerror = () => reject(request.error);
    });
    const now = Date.now();
    return rows.filter((row) => row && row.owner === owner && typeof row.topic === 'string' && now - (row.received ?? 0) < KEEP_FOR);
  } catch {
    return [];
  } finally {
    database?.close();
  }
}

export async function saveStates(owner, states) {
  let database;
  try {
    database = await open();
    const transaction = database.transaction(STATES, 'readwrite');
    const store = transaction.objectStore(STATES);
    store.clear();
    for (const state of states) store.put({ ...state, owner });
    await finished(transaction);
  } catch {
    // Without a place to keep it, the page only shows the state once it's connected.
  } finally {
    database?.close();
  }
}

/** Deletes everything the page kept: states and choices, the language and the look too, as signing out, an ended session
 *  and a removed browser ask (Docs/REMOTE.md, "What the page keeps"); signing out's Clear-Site-Data does the same. */
export async function forgetEverything() {
  try {
    for (const key of Object.keys(localStorage)) if (key.startsWith(PREFIX)) localStorage.removeItem(key);
  } catch {
    // Storage that's off has nothing in it.
  }
  await new Promise((resolve) => {
    if (typeof indexedDB === 'undefined') {
      resolve();
      return;
    }
    // Storage that's turned off may throw rather than fail; signing out goes on either way.
    try {
      const request = indexedDB.deleteDatabase(DATABASE);
      request.onsuccess = request.onerror = request.onblocked = () => resolve();
    } catch {
      resolve();
    }
  });
}

/** A choice of the person's for this page, such as the language. */
export function choice(name, fallback = null) {
  try {
    const value = localStorage.getItem(PREFIX + name);
    return value === null ? fallback : JSON.parse(value);
  } catch {
    return fallback;
  }
}

export function choose(name, value) {
  try {
    if (value === null || value === undefined) localStorage.removeItem(PREFIX + name);
    else localStorage.setItem(PREFIX + name, JSON.stringify(value));
  } catch {
    // Without storage, the choice lasts until the page closes.
  }
}

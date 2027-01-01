// JSON Merge Patch (RFC 7396) and the form in which a topic's lists travel (Docs/REMOTE.md, "States and events"), as
// RemoteKit's MergePatch and TopicShape do them. Whatever a patch doesn't touch keeps its identity, so the screens can tell
// what changed by comparing references instead of contents.

const ITEMS = '@items';
const ORDER = '@order';

export function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

// Names come from strangers too (a feed item's id), so "__proto__" must stay an ordinary member.
function put(object, name, value) {
  if (name === '__proto__') Object.defineProperty(object, name, { value, writable: true, enumerable: true, configurable: true });
  else object[name] = value;
}

function copy(object) {
  const result = {};
  for (const name of Object.keys(object)) put(result, name, object[name]);
  return result;
}

/** The patched value. Members that are in the patch replace those of the target, objects are patched member by member,
 *  and a null removes a member. */
export function applyPatch(target, patch) {
  if (!isObject(patch)) return patch;
  const base = isObject(target) ? target : {};
  let result = isObject(target) ? null : base;
  for (const name of Object.keys(patch)) {
    const change = patch[name];
    if (change === null) {
      if (Object.hasOwn(base, name)) {
        result ??= copy(base);
        delete result[name];
      }
      continue;
    }
    const before = Object.hasOwn(base, name) ? base[name] : undefined;
    const after = applyPatch(before, change);
    if (after !== before || !Object.hasOwn(base, name)) {
      result ??= copy(base);
      put(result, name, after);
    }
  }
  return result ?? target;
}

/** Whether a value is a list in the form that travels: {"@items": {id: item}, "@order": [id]}. */
export function isKeyed(value) {
  if (!isObject(value)) return false;
  const names = Object.keys(value);
  return names.length === 2 && isObject(value[ITEMS]) && Array.isArray(value[ORDER]);
}

// The same keyed object always gives the same list, so a list that didn't change keeps its identity too. Lists are shared:
// nobody may change them.
const lists = new WeakMap();

/** The list a keyed object stands for, in its order. Ids that have no item are left out, as RemoteKit does. */
export function listForm(value) {
  if (!isKeyed(value)) return value;
  let list = lists.get(value);
  if (list) return list;
  const items = value[ITEMS];
  list = [];
  for (const id of value[ORDER]) {
    if (typeof id === 'string' && Object.hasOwn(items, id)) list.push(items[id]);
  }
  lists.set(value, list);
  return list;
}

/** The lists by id of each topic (RemoteTopics.states). "*" stands for every member of an object. */
export const SHAPES = {
  update: [['torrents'], ['labels'], ['trackers']],
  media: [['items']],
  uploads: [['items']],
  feeds: [['feeds'], ['items', '*']],
  feedRules: [['rules'], ['history'], ['waiting']],
  cloud: [['accounts']],
  settings: [],
};

function unflattenAt(value, path, index) {
  if (index === path.length) return listForm(value);
  if (!isObject(value)) return value;
  const name = path[index];
  if (name === '*') {
    let result = null;
    for (const member of Object.keys(value)) {
      const before = value[member];
      const after = unflattenAt(before, path, index + 1);
      if (after !== before) {
        result ??= copy(value);
        put(result, member, after);
      }
    }
    return result ?? value;
  }
  if (!Object.hasOwn(value, name)) return value;
  const before = value[name];
  const after = unflattenAt(before, path, index + 1);
  if (after === before) return value;
  const result = copy(value);
  put(result, name, after);
  return result;
}

// A topic the page doesn't know yet, from a newer server: its keyed lists are turned back wherever they are, a few levels deep.
function unflattenAny(value, depth) {
  if (isKeyed(value)) return listForm(value);
  if (depth === 0 || !isObject(value)) return value;
  let result = null;
  for (const name of Object.keys(value)) {
    const before = value[name];
    const after = unflattenAny(before, depth - 1);
    if (after !== before) {
      result ??= copy(value);
      put(result, name, after);
    }
  }
  return result ?? value;
}

/** The form the bridge's events have (Docs/MOBILE.md), from the form that travels. */
export function unflatten(topic, value) {
  const shape = SHAPES[topic];
  if (!shape) return unflattenAny(value, 3);
  let result = value;
  for (let i = shape.length - 1; i >= 0; i--) result = unflattenAt(result, shape[i], 0);
  return result;
}

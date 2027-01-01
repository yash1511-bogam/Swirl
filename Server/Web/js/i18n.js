// The page's words in the 11 languages of the apps. The key is the English text, as in the apps' catalogs, with %@ for text
// and %lld for whole numbers; Scripts/web-strings.py makes i18n/<language>.json from App/Localizable.xcstrings and
// iOS/App/Localizable.xcstrings for every key that the page's files name as a quoted literal in t() or N(), or in data-t.

export const LANGUAGES = [
  { code: 'en', name: 'English' },
  { code: 'de', name: 'Deutsch' },
  { code: 'es', name: 'Español' },
  { code: 'fr', name: 'Français' },
  { code: 'hi', name: 'हिन्दी' },
  { code: 'it', name: 'Italiano' },
  { code: 'ja', name: '日本語' },
  { code: 'ko', name: '한국어' },
  { code: 'pt-BR', name: 'Português (Brasil)' },
  { code: 'ru', name: 'Русский' },
  { code: 'zh-Hans', name: '简体中文' },
];

const CODES = new Set(LANGUAGES.map((language) => language.code));
// A table of words is small; anything far larger isn't ours.
const MAX_TABLE = 2 * 1024 * 1024;

let table = Object.create(null);
let current = 'en';
let locale = 'en';

/** The language for a list of the browser's languages, such as navigator.languages. */
export function matchLanguage(wanted) {
  for (const tag of wanted ?? []) {
    const lower = String(tag).toLowerCase();
    if (lower.startsWith('zh')) return 'zh-Hans';
    if (lower.startsWith('pt')) return 'pt-BR';
    const base = lower.split('-')[0];
    const code = LANGUAGES.find((language) => language.code.toLowerCase() === base);
    if (code) return code.code;
  }
  return 'en';
}

/** Fills %@, %lld, %d and their numbered forms (%1$@) with the arguments, in order or by number. */
export function format(text, args, numberFormat = (value) => String(value)) {
  if (!args.length) return text.replaceAll('%%', '%');
  let next = 0;
  return text.replace(/%(?:(\d+)\$)?(@|lld|ld|d|%)/g, (match, position, kind) => {
    if (kind === '%') return '%';
    const index = position ? Number(position) - 1 : next++;
    const value = args[index];
    if (value === undefined || value === null) return '';
    return kind === '@' ? String(value) : numberFormat(value);
  });
}

/** A word in the chosen language. */
export function t(key, ...args) {
  const text = table[key] ?? key;
  return format(text, args, (value) => number(value));
}

/** Marks a key for the generator where the word is looked up later with t(). */
export function N(key) {
  return key;
}

export function language() {
  return current;
}

export function localeCode() {
  return locale;
}

/** Loads the words of a language from the page's own files. English needs none. */
export async function useLanguage(code) {
  const chosen = CODES.has(code) ? code : 'en';
  let words = Object.create(null);
  if (chosen !== 'en') {
    try {
      const response = await fetch(`/i18n/${chosen}.json`, { credentials: 'same-origin' });
      const text = response.ok ? await response.text() : '';
      if (text.length <= MAX_TABLE) {
        const parsed = JSON.parse(text);
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
          for (const [key, value] of Object.entries(parsed)) if (typeof value === 'string') words[key] = value;
        }
      }
    } catch {
      // Without its words, the page stays in English rather than not opening.
      words = Object.create(null);
    }
  }
  table = words;
  current = chosen;
  locale = chosen === 'zh-Hans' ? 'zh-Hans-CN' : chosen;
  numberFormats.clear();
  dateFormats.clear();
  if (typeof document !== 'undefined') {
    document.documentElement.lang = chosen;
    document.documentElement.dir = 'ltr';
  }
  return chosen;
}

/** Fills the words of elements that name them: data-t (text), data-t-label (aria-label), data-t-placeholder, data-t-title. */
export function translate(root) {
  for (const element of root.querySelectorAll('[data-t]')) element.textContent = t(element.dataset.t);
  for (const element of root.querySelectorAll('[data-t-label]')) element.setAttribute('aria-label', t(element.dataset.tLabel));
  for (const element of root.querySelectorAll('[data-t-placeholder]')) element.setAttribute('placeholder', t(element.dataset.tPlaceholder));
  for (const element of root.querySelectorAll('[data-t-title]')) element.setAttribute('title', t(element.dataset.tTitle));
}

// Formats are slow to make, so each kind is made once per language.
const numberFormats = new Map();
const dateFormats = new Map();

function numberFormat(key, options) {
  let formatter = numberFormats.get(key);
  if (!formatter) {
    formatter = new Intl.NumberFormat(locale, options);
    numberFormats.set(key, formatter);
  }
  return formatter;
}

export function number(value, digits = 0) {
  return numberFormat(`n${digits}`, { maximumFractionDigits: digits }).format(Number(value) || 0);
}

export function percent(fraction, digits = 0) {
  const value = Math.min(1, Math.max(0, Number(fraction) || 0));
  // What isn't done yet doesn't round up to 100%.
  const shown = value < 1 ? Math.min(value, 1 - 10 ** -(digits + 2)) : 1;
  return numberFormat(`p${digits}`, { style: 'percent', maximumFractionDigits: digits }).format(shown);
}

const UNITS = ['byte', 'kilobyte', 'megabyte', 'gigabyte', 'terabyte', 'petabyte'];

/** Sizes in the units of the apps, which count 1,000 bytes to a kilobyte. */
export function bytes(value) {
  let amount = Math.max(0, Number(value) || 0);
  let unit = 0;
  while (amount >= 1000 && unit < UNITS.length - 1) {
    amount /= 1000;
    unit += 1;
  }
  const digits = unit === 0 ? 0 : amount < 10 ? 2 : amount < 100 ? 1 : 0;
  return numberFormat(`b${unit}${digits}`, { style: 'unit', unit: UNITS[unit], unitDisplay: 'short', maximumFractionDigits: digits }).format(amount);
}

export function speed(value) {
  return t('%@/s', bytes(value));
}

/** A time span such as "2 h 5 min", with the two largest parts. */
export function duration(seconds) {
  const left = Math.max(0, Math.round(Number(seconds) || 0));
  const parts = [
    ['day', Math.floor(left / 86_400)],
    ['hour', Math.floor((left % 86_400) / 3_600)],
    ['minute', Math.floor((left % 3_600) / 60)],
    ['second', left % 60],
  ];
  const first = parts.findIndex(([, count]) => count > 0);
  const shown = first < 0 ? [['second', 0]] : parts.slice(first, first + 2).filter(([, count]) => count > 0);
  return shown
    .map(([unit, count]) => numberFormat(`d${unit}`, { style: 'unit', unit, unitDisplay: 'short' }).format(count))
    .join(' ');
}

function dateFormat(key, options) {
  let formatter = dateFormats.get(key);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(locale, options);
    dateFormats.set(key, formatter);
  }
  return formatter;
}

/** A date from the bridge, which counts seconds since 1970. */
export function date(seconds, withTime = true) {
  if (seconds === undefined || seconds === null) return '';
  const options = withTime ? { dateStyle: 'medium', timeStyle: 'short' } : { dateStyle: 'medium' };
  return dateFormat(withTime ? 'dt' : 'd', options).format(new Date(Number(seconds) * 1000));
}

export function time(seconds) {
  if (seconds === undefined || seconds === null) return '';
  return dateFormat('t', { timeStyle: 'short' }).format(new Date(Number(seconds) * 1000));
}

/** "5 minutes ago" or "in 2 hours". */
export function relative(seconds, now = Date.now() / 1000) {
  if (seconds === undefined || seconds === null) return '';
  const difference = Number(seconds) - now;
  const size = Math.abs(difference);
  const [unit, divisor] =
    size < 60 ? ['second', 1] : size < 3_600 ? ['minute', 60] : size < 86_400 ? ['hour', 3_600] : size < 2_592_000 ? ['day', 86_400] : ['month', 2_592_000];
  let formatter = dateFormats.get('r');
  if (!formatter) {
    formatter = new Intl.RelativeTimeFormat(locale, { numeric: 'auto' });
    dateFormats.set('r', formatter);
  }
  return formatter.format(Math.round(difference / divisor), unit);
}

/** Compares names the way the person's language sorts them. */
export function compareText(a, b) {
  let collator = dateFormats.get('c');
  if (!collator) {
    collator = new Intl.Collator(locale, { numeric: true, sensitivity: 'base' });
    dateFormats.set('c', collator);
  }
  return collator.compare(a ?? '', b ?? '');
}

// A server's statistics: what moves now, this session and all time, port forwarding and whether others can reach it, and
// the history of what moved each day (history.get), which the browser saves as a file itself. Also the diagnostics report,
// which the server makes about itself without addresses and paths (Docs/REMOTE.md, "Rights").

import { h } from '../dom.js';
import { t, N, bytes, speed, number, date, compareText } from '../i18n.js';
import { button, choices, group, row, confirm, segmented, empty } from '../ui.js';
import { pageFrame, live, saveFile, csvCell } from './server-common.js';

const PERIODS = [
  { value: '7', label: N('Last 7 Days'), days: 7 },
  { value: '30', label: N('Last 30 Days'), days: 30 },
  { value: '365', label: N('Last 12 Months'), days: 365 },
];
const GROUPINGS = [
  { value: 'day', label: N('By Day') },
  { value: 'category', label: N('By Category') },
  { value: 'tracker', label: N('By Tracker') },
];

/** The first day of a period as `history.get` takes it, "2026-03-29", counting today. */
export function sinceDay(days, now = new Date()) {
  const start = new Date(now.getFullYear(), now.getMonth(), now.getDate() - (days - 1));
  return `${start.getFullYear()}-${String(start.getMonth() + 1).padStart(2, '0')}-${String(start.getDate()).padStart(2, '0')}`;
}

/** Entries that are what the server says they are: a day, names, and amounts that aren't below nothing. */
export function cleanEntries(entries) {
  const amount = (value) => (Number.isFinite(value) && value > 0 ? Math.floor(value) : 0);
  return (Array.isArray(entries) ? entries : []).slice(0, 100_000).filter((entry) => entry && /^\d{4}-\d{2}-\d{2}$/.test(entry.day ?? '')).map((entry) => ({
    day: entry.day, category: typeof entry.category === 'string' ? entry.category : '', tracker: typeof entry.tracker === 'string' ? entry.tracker : '',
    downloaded: amount(entry.downloaded), uploaded: amount(entry.uploaded), finished: amount(entry.finished),
  }));
}

/** The history added up by day, category or tracker: the newest day first, the others by how much moved. */
export function historyRows(entries, by) {
  const rows = new Map();
  for (const entry of entries) {
    const key = by === 'category' ? entry.category : by === 'tracker' ? entry.tracker : entry.day;
    const sum = rows.get(key) ?? { key, downloaded: 0, uploaded: 0, finished: 0 };
    sum.downloaded += entry.downloaded;
    sum.uploaded += entry.uploaded;
    sum.finished += entry.finished;
    rows.set(key, sum);
  }
  const list = [...rows.values()];
  if (by === 'day') return list.sort((a, b) => (a.key < b.key ? 1 : a.key > b.key ? -1 : 0));
  return list.sort((a, b) => b.downloaded + b.uploaded - (a.downloaded + a.uploaded) || compareText(a.key, b.key));
}

/** The history as a file for a spreadsheet, the same as the server's own (TransferHistory.export). */
export function historyCSV(entries, names = {}) {
  const lines = ['Day,Category,Tracker,Downloaded,Uploaded,Finished'];
  for (const entry of entries) {
    const category = entry.category ? names[entry.category] ?? entry.category : '';
    lines.push([csvCell(entry.day), csvCell(category), csvCell(entry.tracker), String(entry.downloaded), String(entry.uploaded), String(entry.finished)].join(','));
  }
  return `${lines.join('\r\n')}\r\n`;
}

/** The same as JSON, with each category's name beside its ID. */
export function historyJSON(entries, names = {}) {
  const rows = entries.map((entry) => ({
    category: entry.category, categoryName: entry.category ? names[entry.category] ?? '' : '', day: entry.day, downloaded: entry.downloaded, finished: entry.finished,
    tracker: entry.tracker, uploaded: entry.uploaded,
  }));
  return JSON.stringify(rows, null, 2);
}

function ratio(down, up) {
  return down > 0 ? number(up / down, 2) : '—';
}

export function mount(app, container) {
  const body = pageFrame(app, container, t('Statistics'));
  // What moves now is drawn again with every update; the history only when it was read again or shown another way.
  const current = h('div');
  const past = h('div');
  body.replaceChildren(current, past);
  let period = PERIODS[1];
  let by = 'day';
  let history = null;
  let failure = null;

  function askHistory() {
    history = null;
    failure = null;
    const asked = period;
    app.ask('history.get', { since: sinceDay(asked.days) }).then((answer) => {
      if (asked !== period) return;
      history = cleanEntries(answer?.entries);
      pastView.refresh();
    }, (error) => {
      failure = app.errorText(error);
      pastView.refresh();
    });
  }

  function now(statistics) {
    return [
      group(t('Now'),
        row(t('Download speed'), speed(statistics.downloadRate ?? 0)),
        row(t('Upload speed'), speed(statistics.uploadRate ?? 0)),
        row(t('Peers'), String(statistics.connectedPeers ?? 0)),
        row(t('DHT'), `IPv4 ${number(statistics.dhtNodesIPv4 ?? 0)} · IPv6 ${number(statistics.dhtNodesIPv6 ?? 0)}`),
        statistics.listenPort ? row(t('Port'), statistics.isListening ? String(statistics.listenPort) : `${statistics.listenPort} · ${t('Not listening')}`) : null),
      group(t('This Session'),
        row(t('Downloaded'), bytes(statistics.sessionDownloaded ?? 0)),
        row(t('Uploaded'), bytes(statistics.sessionUploaded ?? 0)),
        row(t('Ratio'), ratio(statistics.sessionDownloaded ?? 0, statistics.sessionUploaded ?? 0))),
      group(t('All Time'),
        row(t('Downloaded'), bytes(statistics.allTimeDownloaded ?? 0)),
        row(t('Uploaded'), bytes(statistics.allTimeUploaded ?? 0)),
        row(t('Ratio'), ratio(statistics.allTimeDownloaded ?? 0, statistics.allTimeUploaded ?? 0))),
    ];
  }

  function reach(statistics) {
    const mapping = statistics.portMapping;
    const check = statistics.reachability?.check;
    const lines = (statistics.reachability?.lines ?? []).slice(0, 20).map((line) => h('div', { class: 'line' }, h('div', { class: 'line-main' },
      h('p', { class: 'line-title', text: [line.title, line.verdictName].filter(Boolean).join(': ') }),
      line.value ? h('p', { class: 'line-sub mono', text: line.value }) : null,
      line.reason ? h('p', { class: 'line-sub', text: line.reason }) : null,
      line.nextStep ? h('p', { class: 'line-sub', text: line.nextStep }) : null)));
    return [
      mapping ? group(t('Port Forwarding'),
        row(t('Status'), mapping.summary ?? ''),
        mapping.details ? h('p', { class: 'line-sub', text: mapping.details }) : null,
        mapping.outsideAddress ? row(t('Outside address'), mapping.outsidePort ? `${mapping.outsideAddress}:${mapping.outsidePort}` : mapping.outsideAddress) : null,
        mapping.routerName ? row(t('Router'), mapping.routerName) : null,
        app.can('portMapping.retry') && mapping.phase !== 'off' ? h('div', { class: 'tools' }, button(t('Try Again'), { icon: 'refresh', onClick: () => app.act('portMapping.retry') })) : null) : null,
      statistics.reachability ? group(t('Can Others Reach Swirl?'),
        row(statistics.reachability.verdictName ?? '', statistics.reachability.summary ?? ''),
        ...lines,
        check?.isRunning ? h('p', { class: 'line quiet', attrs: { role: 'status' }, text: t('Checking…') }) : null,
        check?.problem ? h('p', { class: 'line field-problem', text: check.problem }) : null,
        !check?.isAvailable && check?.unavailableReason ? h('p', { class: 'line-sub', text: check.unavailableReason }) : null,
        app.can('reachability.check') && check?.isAvailable ? h('div', { class: 'tools' }, button(t('Check from Outside'), { icon: 'globe', attrs: { 'aria-disabled': check.canRun ? null : 'true' }, onClick: () => {
          if (check.canRun) app.act('reachability.check');
          else app.toast(check.unavailableReason ?? t('The server is busy. Try again in a moment.'));
        } })) : null,
        h('p', { class: 'field-hint', text: t('The check from outside asks Swirl’s service to connect back to the server. It tests only the address that asks and keeps no records.') })) : null,
      statistics.utp?.problem || statistics.holepunch?.problem
        ? group(t('Peer Connections'), ...[statistics.utp?.problem, statistics.holepunch?.problem].filter(Boolean).map((text) => h('p', { class: 'line line-sub', text })))
        : null,
    ];
  }

  function historyPart() {
    const settings = app.store.value('settings');
    const names = Object.fromEntries((settings?.categories?.categories ?? []).map((item) => [item.id, item.name]));
    const periodChoice = choices(PERIODS.map((item) => ({ value: item.value, label: t(item.label) })), period.value, (value) => {
      period = PERIODS.find((item) => item.value === value) ?? PERIODS[1];
      askHistory();
      pastView.redraw();
    }, { label: t('Period') });
    const groupChoice = segmented(t('Show'), GROUPINGS.map((item) => ({ value: item.value, label: t(item.label) })), by, (value) => {
      by = value;
      pastView.redraw();
    });
    let content;
    if (failure) content = h('p', { class: 'line field-problem', text: failure });
    else if (!history) content = h('p', { class: 'line quiet', attrs: { role: 'status' }, text: t('Reading the history…') });
    else if (!history.length) content = empty('chart', t('Nothing moved in this time.'), null);
    else {
      const rows = historyRows(history, by).slice(0, 400);
      const label = (key) => (by === 'category' ? (key ? names[key] ?? t('A category that was removed') : t('No Category')) : by === 'tracker' ? (key === '*' ? t('Everything Else') : key || t('No Tracker')) : date(Date.parse(`${key}T12:00:00`) / 1000, false));
      const total = rows.reduce((sum, item) => ({ downloaded: sum.downloaded + item.downloaded, uploaded: sum.uploaded + item.uploaded, finished: sum.finished + item.finished }), { downloaded: 0, uploaded: 0, finished: 0 });
      content = h('div', { class: 'table-wrap' }, h('table', {},
        h('thead', {}, h('tr', {}, ...[[by === 'day' ? t('Day') : t('Name'), false], [t('Downloaded'), true], [t('Uploaded'), true], [t('Finished downloads'), true]].map(([text, isNumber]) => h('th', { class: isNumber ? 'number' : null, attrs: { scope: 'col' }, text })))),
        h('tbody', {}, ...rows.map((item) => h('tr', {}, h('th', { attrs: { scope: 'row' }, text: label(item.key) }), h('td', { class: 'number', text: bytes(item.downloaded) }), h('td', { class: 'number', text: bytes(item.uploaded) }), h('td', { class: 'number', text: String(item.finished) })))),
        h('tfoot', {}, h('tr', {}, h('th', { attrs: { scope: 'row' }, text: t('All') }), h('td', { class: 'number', text: bytes(total.downloaded) }), h('td', { class: 'number', text: bytes(total.uploaded) }), h('td', { class: 'number', text: String(total.finished) })))));
    }
    const stamp = new Date().toISOString().slice(0, 10);
    return group(t('Over Time'),
      h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Period') }), periodChoice),
      h('div', { class: 'row' }, h('span', { class: 'row-label', text: t('Show') }), groupChoice),
      content,
      h('div', { class: 'tools' },
        history?.length ? button(t('For a Spreadsheet (CSV)…'), { icon: 'download', onClick: () => saveFile(`Swirl History ${stamp}.csv`, 'text/csv', historyCSV(history, names)) }) : null,
        history?.length ? button(t('As JSON…'), { icon: 'download', onClick: () => saveFile(`Swirl History ${stamp}.json`, 'application/json', historyJSON(history, names)) }) : null,
        app.can('history.delete') ? button(t('Delete History…'), { icon: 'trash', onClick: async () => {
          if (!(await confirm({ title: t('Delete the History?'), message: t('What moved each day is deleted from the server. The totals for all time stay.'), yes: t('Delete History'), destructive: true }))) return;
          const result = await app.act('history.delete', {}, { success: t('Done') });
          if (result.ok) askHistory();
        } }) : null),
      h('p', { class: 'field-hint', text: t('Kept on the server for the last 400 days. The file is made in this browser, from what the server sent.') }));
  }

  function draw() {
    const statistics = app.store.value('update')?.statistics;
    if (!statistics) return h('p', { class: 'quiet', text: t('Loading…') });
    return [...now(statistics), ...reach(statistics)];
  }

  const view = live(app, current, ['update'], draw);
  // The categories' names come with the settings.
  const pastView = live(app, past, ['settings'], historyPart);
  askHistory();
  return {
    unmount: () => {
      view.stop();
      pastView.stop();
    },
  };
}

/** The diagnostics report: made on the server when asked, shown whole, and copied or saved only by the person. */
export function mountDiagnostics(app, container) {
  const body = pageFrame(app, container, t('Diagnostics Report'));
  const status = h('p', { class: 'quiet', attrs: { role: 'status' } });
  const report = h('pre', { class: 'report', tabIndex: 0, hidden: true, attrs: { 'aria-label': t('Diagnostics report') } });
  const copy = button(t('Copy'), { icon: 'copy', onClick: () => navigator.clipboard?.writeText(report.textContent).then(() => app.toast(t('Copied')), () => app.toast(t('Something went wrong'), { kind: 'error' })) });
  const save = button(t('Save as File'), { icon: 'download', onClick: () => saveFile(`Swirl Server diagnostics ${new Date().toISOString().slice(0, 10)}.txt`, 'text/plain', report.textContent) });
  copy.hidden = true;
  save.hidden = true;
  const make = button(t('Make Report'), { icon: 'refresh', kind: 'prominent', onClick: async () => {
    make.disabled = true;
    status.textContent = t('Making the report…');
    try {
      const answer = await app.ask('diagnostics.report', {});
      // At most a few megabytes: a report is a few pages.
      report.textContent = String(answer?.text ?? '').slice(0, 4 << 20);
      report.hidden = false;
      copy.hidden = !navigator.clipboard;
      save.hidden = false;
      status.textContent = '';
    } catch (error) {
      status.textContent = app.errorText(error);
    } finally {
      make.disabled = false;
    }
  } });
  body.replaceChildren(
    h('p', { class: 'field-hint', text: t('The server made this report about itself, without addresses and paths. Read it before you share it. It’s in English, so that anyone who helps you can read it.') }),
    h('div', { class: 'tools' }, make, copy, save),
    status,
    report);
  return { unmount() {} };
}

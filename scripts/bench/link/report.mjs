// Prints the link benchmark's numbers: node report.mjs <results folder> [table|faults|app|bytes|waterfall [<profile>__<scenario>-<pane>]]
// Markdown. Every time is in milliseconds: median (lowest to highest) over the runs, then the groups
// and their counts where a moment has more than one usual value.
// `app` prints app.mjs's results: every mark from the scenario's start, or from the process's for a launch.
import fs from 'node:fs';
import { median, groupsText, appMoments, appStart, FAULT, LEAST } from './stats.mjs';
const [dir, what = 'table', only] = process.argv.slice(2);
const runs = fs.readdirSync(dir).filter((f) => /^.+__.+__\d+\.json$/.test(f)).map((f) => JSON.parse(fs.readFileSync(`${dir}/${f}`)));
const groups = new Map();
for (const r of runs) { const k = `${r.profile}__${r.scenario}-${r.pane}`; if (!groups.has(k)) groups.set(k, []); groups.get(k).push(r); }
const show = (a) => { a = a.filter((v) => Number.isFinite(v)); return a.length ? `${Math.round(median(a))} (${Math.round(Math.min(...a))} to ${Math.round(Math.max(...a))})${groupsText(a) && `: ${groupsText(a)}`}` : ''; };
const zero = (r) => (r.app ? appStart(r) : ['switch', 'parked'].includes(r.scenario) ? r.marks.asked : r.marks.start);
const good = (rs) => rs.filter((r) => !r.error && (r.marks || r.app));
// When the screen was there, or the pane was live, from the start: what `middle` sorts by.
const seen = (r) => { if (!r.app) return (r.marks.ready ?? r.marks.typing) - zero(r); const m = appMoments(r); return m.ready ?? m.current ?? m.welcome; };
if (what === 'app') {
  console.log('\n| Link, scenario | runs | moments, in ms |\n| --- | --- | --- |');
  for (const [k, rs] of [...groups].sort(([a], [b]) => a.localeCompare(b))) {
    const g = rs.filter((r) => !r.error), at = new Map();
    for (const r of g) { const o = appMoments(r); for (const [m, v] of Object.entries(o)) { if (!at.has(m)) at.set(m, []); at.get(m).push(v); } }
    const list = [...at].sort((a, b) => median(a[1]) - median(b[1])).map(([m, v]) => `${m} ${show(v)}${v.length < g.length ? ` in ${v.length} runs` : ''}`);
    console.log(`| ${k.replace('__', ', ')} | ${g.length}${g.length < rs.length ? ` of ${rs.length}: ${rs.find((r) => r.error).error}` : ''} | ${list.join('<br>')} |`);
  }
}
if (what === 'faults') {
  // Seconds for times, letters and connections as they are counted; the lowest and the highest where they differ.
  const unit = (n, v) => (v === null ? 'never' : n in LEAST || n.startsWith('a key') ? Math.round(v) : (v / 1000).toFixed(1)), worth = (v) => v ?? Infinity;
  console.log(`\n| Link, cell | runs | ${FAULT.map(([, n]) => (n in LEAST ? n : `${n}, ${n.startsWith('a key') ? 'ms' : 's'}`)).join(' | ')} |\n| --- | --- | ${FAULT.map(() => '---').join(' | ')} |`);
  for (const [k, rs] of [...groups].sort(([a], [b]) => a.localeCompare(b))) {
    const g = rs.filter((r) => r.fault); if (!g.length) continue;
    const cells = FAULT.map(([m, n]) => {
      const v = g.map((r) => r.fault[m]).filter((x) => x !== undefined).sort((a, b) => worth(a) - worth(b)); if (!v.length) return '';
      const [low, mid, high] = [v[0], v[v.length >> 1], v.at(-1)].map((x) => unit(n, x)); return low === high ? mid : `${mid} (${low} to ${high})`;
    });
    console.log(`| ${k.replace('__fault-', ', ')} | ${g.length}${g.length < rs.length ? ` of ${rs.length}` : ''} | ${cells.join(' | ')} |`);
  }
}
const sorted = [...groups].sort(([a], [b]) => a.localeCompare(b));

if (what === 'table') {
  const cols = [['welcome', 'welcome'], ['bootstrap', 'bootstrap'], ['tabs', 'tabs in'], ['ready', 'screen readable'], ['end', 'history in'], ['typing', 'typing goes'], ['metadata', 'all metadata']];
  for (const [title, names] of [['From the start of the process\'s connection', ['launch']], ['From the moment the pane is asked for', ['switch', 'parked']]]) {
    const cs = names[0] === 'launch' ? cols : cols.slice(3, 6);
    console.log(`\n**${title}**\n\n| Link, scenario | runs | ${cs.map((c) => c[1]).join(' | ')} |\n| --- | --- | ${cs.map(() => '---').join(' | ')} |`);
    for (const [k, rs] of sorted) if (names.includes(rs[0].scenario)) {
      const g = good(rs); console.log(`| ${k.replace('__', ', ')} | ${g.length}${g.length < rs.length ? ` of ${rs.length}` : ''} | ${cs.map(([m]) => show(g.map((r) => r.marks[m] - zero(r)))).join(' | ')} |`);
    }
  }
  console.log('\n**A key to its echo**\n\n| Link | runs | while the sync runs | at rest (median of 10 keys a run) |\n| --- | --- | --- | --- |');
  for (const [k, rs] of sorted) if (rs[0].scenario === 'key') { const g = good(rs); console.log(`| ${k.split('__')[0]} | ${g.length} | ${show(g.map((r) => r.marks.keySync))} | ${show(g.map((r) => r.marks.keyIdle))} |`); }
}

/// The run whose readable screen is the median.
const middle = (rs) => { const g = good(rs).sort((a, b) => seen(a) - seen(b)); return g[g.length >> 1]; };
const short = (m) => (m ?? '').replace('com.superlogical.', '');

if (what === 'bytes') {
  console.log('\n| Link, scenario | what | count | up, on the link | down, on the link | down, unpacked |\n| --- | --- | --- | --- | --- | --- |');
  for (const [k, rs] of sorted) {
    if (only && k !== only) continue;
    const r = middle(rs); if (!r) continue;
    const by = new Map();
    for (const e of r.events) if (e.ev === 'message') {
      const name = e.path === '/api/data' ? (e.kind === 'data' && !e.type ? 'terminal stream' : 'data socket: upgrade, HELLO, WELCOME') : e.kind === 'http' || e.type === 'hello' || e.type === 'welcome' ? 'control: upgrade, hello, welcome' : e.type === 'event' ? 'events' : short(e.method) || e.kind;
      const b = by.get(name) ?? { n: 0, up: 0, down: 0, plain: 0 }; by.set(name, b);
      b[e.way] += e.bytes; if (e.way === 'down') b.plain += e.plain ?? e.bytes; if (e.way === 'up' ? e.type === 'request' : !e.method) b.n++;
    }
    for (const [name, b] of [...by].sort((a, b) => b[1].down + b[1].up - a[1].down - a[1].up)) console.log(`| ${k.replace('__', ', ')} | ${name} | ${b.n || ''} | ${b.up} | ${b.down} | ${b.plain} |`);
    console.log(`| ${k.replace('__', ', ')} | **all, with packet headers and acknowledgements** | | ${r.wire.up} | ${r.wire.down} | |`);
  }
}

if (what === 'waterfall') for (const [k, rs] of sorted) {
  if (only ? k !== only : !k.startsWith('3g')) continue;
  const r = middle(rs); if (!r) continue;
  const t0 = zero(r), rows = [], calls = new Map(), add = (name, a, b, bytes = '', note = '') => rows.push({ name, a: a - t0, b: b - t0, bytes, note });
  const conns = new Map();
  for (const e of r.events) {
    const c = conns.get(e.id) ?? {}; conns.set(e.id, c);
    if (e.ev === 'open') c.open = e.t;
    if (e.ev === 'ready') c.ready = e.t;
    if (e.ev !== 'message') continue;
    const s = e.path === '/api/data' ? 'data' : 'control';
    if (e.kind === 'http' && e.way === 'down') { if (c.ready) add(`${s}: TCP, TLS`, c.open, c.ready); add(`${s}: upgrade`, c.ready ?? c.open, e.t); }
    if (e.type === 'hello' || e.type === 'resume') c.hello = e;
    if (e.type === 'welcome') add(`${s}: ${c.hello.type} to welcome`, c.hello.sent, e.t);
    if (e.type === 'request') calls.set(e.call, e);
    if (e.type === 'response') { const q = calls.get(e.call), n = short(e.method), last = rows.find((x) => x.name === n && Math.abs(x.a - (q.sent - t0)) < 30);
      if (last) { last.b = Math.max(last.b, e.t - t0); last.bytes += e.bytes; last.n = (last.n ?? 1) + 1; } else add(n, q.sent, e.t, e.bytes); }
    if (s === 'data' && e.kind === 'data' && e.way === 'down' && !e.type) { c.from ??= e.sent; c.sum = (c.sum ?? 0) + e.bytes;
      if (e.ready) add('snapshot: to READY', c.from, e.t, c.sum); if (e.finish) add('snapshot: to FINISH', c.from, e.t, c.sum); }
  }
  const last = Math.max(...rows.map((x) => x.b)), W = 60;
  const shown = rows.filter((x) => x.b > 0).sort((a, b) => a.a - b.a || a.b - b.b);
  console.log(`\n**${k.replace('__', ', ')}** (the run with the median screen; bytes down on the link)\n\n\`\`\``);
  for (const x of shown) { const a = Math.max(0, Math.round(x.a / last * W)), b = Math.max(a + 1, Math.round(x.b / last * W)); console.log(`${(x.name + (x.n ? ` ×${x.n}` : '')).padEnd(34)} ${String(Math.round(x.a)).padStart(6)} ${String(Math.round(x.b)).padStart(6)} ${String(x.bytes).padStart(8)} |${' '.repeat(a)}${'█'.repeat(b - a)}`); }
  const at = (r.app ? Object.entries(appMoments(r)).map(([m, v]) => [m, v + t0]) : Object.entries(r.marks)).filter(([, v]) => v > 1e12 && v >= t0).sort((a, b) => a[1] - b[1]);
  console.log(`marks: ${at.map(([m, v]) => `${m} ${Math.round(v - t0)}`).join(', ')}\n\`\`\``);
}

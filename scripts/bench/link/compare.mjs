// Prints how two result folders of the link benchmark differ: node compare.mjs <baseline> <new>
// Medians in milliseconds, new less baseline. A difference counts (▲ slower, ▼ faster) when the two
// sides' runs don't overlap and it is 30 ms or more; else it is noise and has no sign. Bytes are both
// ways together on the link, headers included, over the whole run. Ends with 1 when anything on 3g is slower.
import fs from 'node:fs';
const [a, b] = process.argv.slice(2);
if (!a || !b) { console.error('usage: compare.mjs <baseline folder> <new folder>'); process.exit(2); }
const load = (dir) => {
  const g = new Map();
  for (const f of fs.readdirSync(dir).filter((f) => f.endsWith('.json'))) { const r = JSON.parse(fs.readFileSync(`${dir}/${f}`)), k = f.split('__').slice(0, 2).join(', '); if (!g.has(k)) g.set(k, []); g.get(k).push(r); }
  return g;
};
const median = (v) => { const s = [...v].sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
/// The app's marks since the scenario's start; for the harness its own.
const moments = (r) => {
  if (r.error) return {};
  if (r.app) { const o = {}; for (const m of r.app) if (m.t >= r.asked && !(m.m in o) && !['process', 'mount'].includes(m.m)) o[m.m === 'saved' ? `saved ${m.d}` : m.m] = m.t - r.asked;
    if (r.echo?.summary) for (const [k, v] of Object.entries(r.echo.summary)) if (typeof v === 'number') o[`echo ${k}`] = v;
    return o; }
  const from = ['switch', 'parked'].includes(r.scenario) ? r.marks.asked : r.marks.start, o = {};
  for (const [k, n] of [['welcome', 'welcome'], ['tabs', 'tabs in'], ['ready', 'screen readable'], ['end', 'history in'], ['typing', 'typing goes'], ['metadata', 'all metadata']]) if (r.marks[k] >= from) o[n] = r.marks[k] - from;
  if (r.scenario === 'key') return { 'key during the sync': r.marks.keySync, 'key at rest': r.marks.keyIdle };
  return o;
};
const A = load(a), B = load(b);
let slower = 0;
console.log('| Link, scenario | moment | baseline | new | difference |\n| --- | --- | --- | --- | --- |');
for (const [k, news] of [...B].sort(([x], [y]) => x.localeCompare(y))) {
  const olds = A.get(k); if (!olds) { console.log(`| ${k} | not in the baseline | | | |`); continue; }
  const bad = news.filter((r) => r.error); if (bad.length) { console.log(`| ${k} | **${bad.length} of ${news.length} runs failed** | | | ${bad[0].error.slice(0, 80)} |`); slower++; }
  const x = olds.map(moments), y = news.map(moments);
  for (const m of new Set([...x, ...y].flatMap(Object.keys))) {
    const p = x.map((r) => r[m]).filter(Number.isFinite), q = y.map((r) => r[m]).filter(Number.isFinite);
    if (!p.length || !q.length) { console.log(`| ${k} | ${m} | ${p.length ? Math.round(median(p)) : 'none'} | ${q.length ? Math.round(median(q)) : 'none'} | only on one side |`); continue; }
    const d = median(q) - median(p), apart = Math.min(...q) > Math.max(...p) || Math.max(...q) < Math.min(...p);
    const real = apart && Math.abs(d) >= 30; if (real && d > 0 && k.startsWith('3g')) slower++;
    console.log(`| ${k} | ${m} | ${Math.round(median(p))} | ${Math.round(median(q))} | ${real ? (d > 0 ? '▲ ' : '▼ ') : ''}${d > 0 ? '+' : ''}${Math.round(d)} |`);
  }
  const w = (rs) => median(rs.filter((r) => r.wire && !r.error).map((r) => r.wire.up + r.wire.down) ?? [0]);
  if (k.startsWith('3g')) console.log(`| ${k} | bytes on the link | ${w(olds)} | ${w(news)} | ${w(news) - w(olds)} |`);
}
process.exit(slower ? 1 : 0);

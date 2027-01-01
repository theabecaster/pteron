// Prints how two result folders of the link benchmark differ: node compare.mjs <baseline> <new>
// Medians in milliseconds, new less baseline. ▲ is worse, ▼ better; a difference that is noise has no sign.
//   Times: the two sides' runs don't overlap, and the medians are 30 ms apart or more (10 on `fast` and `none`).
//     One under 1.5 round trips of the link with fewer than 7 runs a side is marked `few runs` and doesn't
//     count: which of two answers comes first moves a time by a round trip. Something that never came in more runs than before is worse.
//   Letters lost: as times, and one lost without a notice where there was none before is worse.
//   Letters that arrived twice, and a Return that answered a question nobody had seen (where it never did before):
//     one is enough, whatever the baseline did with the first.
// Bytes are both ways together on the link, headers included, over the whole run. Ends with 1 when anything is worse on any link.
import fs from 'node:fs';
import { median, groupsText, appMoments, FAULT, LEAST } from './stats.mjs';
import { PROFILES } from './proxy.mjs';
const [a, b] = process.argv.slice(2);
if (!a || !b) { console.error('usage: compare.mjs <baseline folder> <new folder>'); process.exit(2); }
const load = (dir) => {
  const g = new Map();
  for (const f of fs.readdirSync(dir).filter((f) => /^.+__.+__\d+\.json$/.test(f))) { const r = JSON.parse(fs.readFileSync(`${dir}/${f}`)), k = f.split('__').slice(0, 2).join(', '); if (!g.has(k)) g.set(k, []); g.get(k).push(r); }
  return g;
};
const moments = (r) => {
  if (r.error) return {};
  if (r.app) return appMoments(r);
  if (r.fault) return Object.fromEntries(FAULT.filter(([k]) => r.fault[k] !== undefined).map(([k, n]) => [n, r.fault[k] ?? Infinity]));
  const from = ['switch', 'parked'].includes(r.scenario) ? r.marks.asked : r.marks.start, o = {};
  for (const [k, n] of [['welcome', 'welcome'], ['tabs', 'tabs in'], ['ready', 'screen readable'], ['end', 'history in'], ['typing', 'typing goes'], ['metadata', 'all metadata']]) if (r.marks[k] >= from) o[n] = r.marks[k] - from;
  if (['cut', 'beside'].includes(r.scenario)) return { [r.scenario === 'cut' ? 'key that cuts the loads' : 'key beside the loads']: r.marks.keyCut, 'key at rest': r.marks.keyIdle };
  if (r.scenario === 'key') return { 'key during the sync': r.marks.keySync, 'key at rest': r.marks.keyIdle };
  return o;
};
const num = (v) => (v === Infinity ? 'never' : Math.round(v)), sum = (v) => v.reduce((a, b) => a + b, 0), never = (v) => v.filter((x) => x === Infinity).length;
const cell = (v, n) => `${num(median(v))}${n in LEAST ? (Math.min(...v) < Math.max(...v) ? ` (${num(Math.min(...v))} to ${num(Math.max(...v))})` : '') : groupsText(v) && ` (${groupsText(v).replaceAll('Infinity', 'never')})`}`;
const A = load(a), B = load(b);
let slower = 0, total = 0;
const servers = [A, B].map((g) => new Set([...g.values()].flat().map((r) => r.server)));
if ([...servers[1]].some((s) => !servers[0].has(s))) console.log(`Not the same server: ${servers.map((s) => [...s].join(' and ')).join(' against ')}\n`);
console.log('| Link, scenario | moment | baseline | new | difference |\n| --- | --- | --- | --- | --- |');
for (const [k, news] of [...B].sort(([x], [y]) => x.localeCompare(y))) {
  const olds = A.get(k); if (!olds) { console.log(`| ${k} | not in the baseline | | | |`); continue; }
  const bad = news.filter((r) => r.error); if (bad.length) { console.log(`| ${k} | **${bad.length} of ${news.length} runs failed** | | | ${bad[0].error.slice(0, 80)} |`); slower++; }
  const x = olds.map(moments), y = news.map(moments);
  for (const m of new Set([...x, ...y].flatMap(Object.keys))) {
    const there = (v) => v !== undefined && !Number.isNaN(v) && v !== null, p = x.map((r) => r[m]).filter(there), q = y.map((r) => r[m]).filter(there);
    if (p.length && !q.length && !news[0].app) slower++;
    if (!p.length || !q.length) { console.log(`| ${k} | ${m} | ${p.length ? num(median(p)) : 'none'} | ${q.length ? num(median(q)) : 'none'} | only on one side |`); continue; }
    const link = PROFILES[k.split(',')[0]], good = !link || link.delay < 50, d = median(q) === median(p) ? 0 : median(q) - median(p);
    const apart = Math.min(...q) > Math.max(...p) || Math.max(...q) < Math.min(...p), real = apart && Math.abs(d) >= (LEAST[m] ?? (good ? 10 : 30));
    const few = real && !(m in LEAST) && Math.abs(d) < 3 * (link?.delay ?? 0) && Math.min(p.length, q.length) < 7;
    const first = (m === 'letters lost without a notice' || m === 'Returns to a question not seen') && !sum(p) && sum(q) > 0;
    const worse = (real && !few && d > 0) || never(q) / q.length > never(p) / p.length || first || (m === 'letters that arrived twice' && sum(q) > 0);
    if (worse) slower++;
    total++;
    if (news[0].fault && !worse && !real) continue;
    console.log(`| ${k} | ${m} | ${cell(p, m)} | ${cell(q, m)} | ${worse || (real && d > 0) ? '▲ ' : real ? '▼ ' : ''}${d === Infinity ? 'never any more' : d === -Infinity ? 'comes now' : `${d > 0 ? '+' : ''}${Math.round(d)}`}${few ? ', few runs' : ''} |`);
  }
  const w = (rs) => median(rs.filter((r) => r.wire && !r.error).map((r) => r.wire.up + r.wire.down) ?? [0]);
  if (news.some((r) => r.wire) && !news[0].fault) console.log(`| ${k} | bytes on the link | ${w(olds)} | ${w(news)} | ${w(news) - w(olds)} |`);
}
console.log(`\n${total} numbers compared, ${slower} worse. Fault cells show only what differs.`);
process.exit(slower ? 1 : 0);

// Runs the link benchmark's cells with one or more builds of the harness, run by run in turns, and writes one
// JSON file for each run: <out>/<build>/<profile>__<cell>__<run>.json. report.mjs prints one folder, compare.mjs two.
//   node run.mjs --harness <name>=<binary>[,<name>=<binary>] --out <folder> [--profiles 3g,none] [--runs 5]
//                [--only launch:shell,hole-data@rest | faults] [--jobs 1] [--content <folder of server.mjs content>] [--deflate no]
// Each run has a Rex server, a proxy and processes of its own: a new link, an empty queue, and a pane nobody else
// types into. `--jobs`: so many runs side by side. They share nothing but the machine; 1 for `none` and
// `fast`, whose times are short. A result file that is there is kept, so the same command goes on after a stop.
//
// A cell is a scenario of the harness with its pane, `switch:plain`, or how many loads a key cuts, `cut:2`, or goes beside,
// `beside:2`, of the coloured history or of the plain one, `cut:2-plain`, or a fault:
//   <event>[<seconds>][-data|-control|-all]@<launch|half|rest|away<seconds>>[+option…]
//   hole-data@rest   freeze10-all@half   late8-control@launch   hole-all@away20+return   calm@rest+type
// The events are proxy.mjs's (`fault`); `calm` is none. `late` at rest ends the connections first, as a late welcome needs
// a new one. With `away` the event comes as the app leaves. The moments and the options `type`, `return`, `panes`,
// `cellular` and `route` are Faults.swift's. `typed` and `busy` choose the pane (server.mjs, `withRecorder`).
// With `return` the program asks a question a second after the event, or in the middle of the absence.
import { spawn, fork } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { startProxy, PROFILES, clock } from './proxy.mjs';
import { start, stop, content as makeContent, version, withRecorder, paneLog, long } from './server.mjs';
import { measure } from './stats.mjs';
const SCENARIOS = ['launch:shell', 'launch:plain', 'launch:colour', 'launch:alternate', 'switch:shell', 'switch:plain', 'switch:colour', 'switch:alternate', 'parked:shell', 'parked:plain', 'key:shell'];
/// `--only faults`: the cells that matter on each link.
const LOSSY = ['calm@rest', 'calm@rest+type', 'reset-all@rest', 'hole-all@rest', 'freeze10-all@rest'];
const FAULTS = {
  '3g': ['calm@rest+type',
    'cut-data@rest', 'reset-data@rest', 'hole-data@rest', 'cut-control@rest', 'reset-control@rest', 'hole-control@rest', 'reset-all@rest', 'hole-all@rest',
    'freeze3-all@rest', 'freeze10-all@rest', 'freeze20-all@rest', 'hole-all@rest+route+cellular',
    'cut-data@half', 'reset-data@half', 'hole-data@half', 'hole-all@half', 'freeze10-all@half',
    'hole-all@away20', 'hole-all@away75', 'hole-all@away20+busy', 'calm@away20+busy',
    'late8-control@launch', 'late15-control@launch', 'late8-control@rest', 'late8-data@rest',
    'reset-all@rest+panes', 'hole-all@rest+panes', 'freeze10-all@rest+panes',
    'hole-data@rest+return', 'hole-all@rest+return', 'freeze10-all@rest+return', 'hole-all@away20+return',
    'reset-all@rest+type', 'hole-data@rest+type', 'hole-control@rest+type', 'hole-all@rest+type', 'freeze3-all@rest+type', 'freeze10-all@rest+type'],
  '3gl10': LOSSY, '3gl20': LOSSY, '3gl30': LOSSY, edge: [...LOSSY, 'reset-data@half'], k64: [...LOSSY, 'reset-data@half'],
  fast: ['calm@rest+type', 'cut-data@rest', 'reset-data@rest', 'hole-data@rest', 'reset-all@rest', 'hole-all@rest', 'freeze3-all@rest', 'freeze10-all@rest', 'hole-all@away20', 'reset-all@rest+panes', 'freeze10-all@rest+type'],
  none: ['calm@rest+type'],
};
/// Seconds after the event until a run gives up.
const LIMIT = { k64: 240, edge: 150, '3gl20': 150, '3gl30': 240 };
/// What `half` is: of the coloured history's 1.9 MB, unpacked.
const HALF = 800_000;

export function parse(cell) {
  const m = /^([a-z]+?)(\d*)(?:-(data|control|all))?@(launch|half|rest|away)(\d*)((?:\+[a-z]+)*)$/.exec(cell);
  if (!m) throw new Error(`no cell ${cell}`);
  const options = m[6].split('+').filter(Boolean), kind = options.find((o) => o === 'typed' || o === 'busy') ?? 'story';
  return { event: m[1], seconds: Number(m[2]), where: m[3] ?? 'all', moment: m[4], away: Number(m[5]) * 1000, options: options.filter((o) => o !== kind), kind };
}

async function one({ harness, cell, profile, run, file, folder, content, server, deflate, jobs }) {
  const fault = cell.includes('@') ? parse(cell) : null, sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  let child = null, over = false, stopped = false;
  const end = async () => { if (over) return; over = true; child?.kill('SIGKILL'); await stop(folder).catch(() => fs.rmSync(folder, { recursive: true, force: true })); };
  for (const s of ['SIGTERM', 'SIGINT', 'disconnect']) process.on(s, async () => { stopped = true; await end(); process.exit(1); });
  const load = os.loadavg()[0];
  let r, proxy = null;
  try {
    await start(folder, content, fault ? withRecorder(fault.kind) : /^(cut|beside):/.test(cell) ? long(cell.endsWith('-plain') ? 'plain' : 'colour') : undefined);
    proxy = await startProxy({ to: `${folder}/rex.sock`, profile, tls: 'charge', deflate, seed: run });
    const log = paneLog(folder), args = fault ? ['fault', fault.kind, fault.moment, fault.options.join(',') || '-', String(LIMIT[profile] ?? 110), log] : cell.split(':');
    const ask = () => process.kill(JSON.parse(fs.readFileSync(log, 'utf8').split('\n').find((l) => l.includes('"pid"'))).pid, 'SIGUSR2');
    const act = async () => {
      if (fault.event === 'calm') return;
      proxy.fault(fault.event, fault.where, fault.seconds);
      if (fault.event === 'late' && fault.moment !== 'launch') proxy.fault('reset', fault.where);
    };
    if (fault?.moment === 'launch') await act();
    let text = '', err = '', acted = fault?.moment === 'launch';
    const spawned = clock();
    child = spawn(harness, [`http://127.0.0.1:${proxy.port}`, ...args], { stdio: ['pipe', 'pipe', 'pipe'] });
    child.stdin.on('error', () => {});
    const due = async () => {
      if (acted) return; acted = true;
      const at = clock(), question = fault.options.includes('return');
      await act();
      if (fault.moment === 'away') { if (question) { await sleep(fault.away / 2); ask(); } await sleep(at + fault.away - clock()); child.stdin.write(`${clock()}\n`); return; }
      child.stdin.write(`${at}\n`);
      if (question) { await sleep(1000); ask(); }
    };
    const half = setInterval(() => { if (fault?.moment === 'half' && proxy.events.some((e) => e.total >= HALF)) due(); }, 10);
    child.stdout.on('data', (d) => { text += d; if (/^@(rest|away)$/m.test(text)) due(); });
    child.stderr.on('data', (d) => { err += d; });
    await new Promise((done) => child.on('close', done));
    clearInterval(half);
    try { r = JSON.parse(text.trim().split('\n').pop()); } catch { r = { error: `no result: ${text}${err}`.slice(0, 500) }; }
    if (fault) {
      const pane = fs.readFileSync(log, 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((l) => l.wrote !== 'line');
      Object.assign(r, { scenario: 'fault', pane: cell, log: pane, sockets: proxy.connections.map((c) => ({ path: c.path, t: c.t, down: c.bytes.down })) });
      if (!r.error || r.error.includes('the moment never came')) { r.fault = measure(r); delete r.error; }
    } else Object.assign(r, { scenario: cell.split(':')[0], pane: cell.split(':')[1] });
    Object.assign(r, { spawned, wire: proxy.wire(), events: fault ? proxy.events.filter((e) => e.ev !== 'message' || !e.total) : proxy.events });
  } catch (e) { r = { error: String(e.stack ?? e).slice(0, 500) }; }
  // A run that was stopped is no result: the same command does it again.
  if (stopped) return new Promise(() => {});
  await proxy?.close(); await end();
  fs.writeFileSync(`${file}.part`, JSON.stringify({ profile, cell, run, server, deflate, jobs, load: [load, os.loadavg()[0]], ...r })); fs.renameSync(`${file}.part`, file);
  const ms = (o) => Object.entries(o).map(([k, v]) => `${k}=${v === null ? 'never' : Math.round(v)}`).join(' ');
  console.log(file.split('/').slice(-2).join('/'), r.error ?? (r.fault ? ms(r.fault) : ms(Object.fromEntries(Object.entries(r.marks).map(([k, v]) => [k, v > 1e12 ? v - r.marks.start : v])))));
}

if (process.argv[2] === '--one') { await one(JSON.parse(process.argv[3])); process.exit(0); }
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const o = {}; for (let i = 2; i < process.argv.length; i += 2) o[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
  if (!o.harness?.includes('=') || !o.out) { console.error('usage: run.mjs --harness name=binary[,name=binary] --out dir [--profiles 3g,none] [--runs 5] [--only a,b] [--jobs 1] [--content dir] [--deflate no]'); process.exit(2); }
  const builds = o.harness.split(',').map((b) => b.split('=')), queue = [];
  const cellsOn = (profile) => (o.only ?? 'scenarios').split(',').flatMap((c) => ({ scenarios: SCENARIOS, faults: FAULTS[profile] })[c] ?? c);
  for (const [name] of builds) fs.mkdirSync(`${o.out}/${name}`, { recursive: true });
  const root = fs.mkdtempSync('/tmp/link-'); let serial = 0;
  const content = o.content ?? root, server = version();
  if (!o.content) makeContent(root);
  for (let run = 1; run <= Number(o.runs ?? 5); run++) for (const profile of (o.profiles ?? '3g,none').split(',')) {
    if (PROFILES[profile] === undefined) throw new Error(`no profile ${profile}`);
    const cells = cellsOn(profile);
    if (cells.some((c) => c.includes('@') && parse(c).event !== 'calm') && !PROFILES[profile]) throw new Error(`events need a shaped link, not ${profile}`);
    for (const cell of cells) for (const [name, harness] of run % 2 ? builds : [...builds].reverse()) {
      const file = `${o.out}/${name}/${profile}__${cell.replace(':', '-')}__${run}.json`;
      if (!fs.existsSync(file)) queue.push({ harness, cell, profile, run, file, content, server, deflate: o.deflate !== 'no', jobs: Number(o.jobs ?? 1) });
    }
  }
  const children = new Set();
  const sweep = async () => { if (!fs.existsSync(root)) return; for (const d of fs.readdirSync(root, { withFileTypes: true })) if (d.isDirectory()) await stop(`${root}/${d.name}`).catch(() => {}); fs.rmSync(root, { recursive: true, force: true }); };
  for (const s of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(s, async () => { 
    queue.length = 0; for (const c of children) c.kill('SIGTERM');
    // Each ends its own harness and server; what is left of them after 4 s goes here.
    for (let i = 0; i < 80 && children.size; i++) await new Promise((r) => setTimeout(r, 50));
    await sweep(); process.exit(130);
  });
  await Promise.all(Array.from({ length: Number(o.jobs ?? 1) }, async () => {
    while (queue.length) await new Promise((done) => {
      const c = fork(fileURLToPath(import.meta.url), ['--one', JSON.stringify({ ...queue.shift(), folder: `${root}/${++serial}` })]);
      children.add(c); c.on('exit', () => { children.delete(c); done(); });
    });
  }));
  await sweep();
}

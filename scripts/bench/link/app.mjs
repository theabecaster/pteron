// The link benchmark with the real app, in a simulator made for it, against server.mjs's server.
//   node app.mjs --sim <id> --app <Pteron.app> --rex <folder of server.mjs> --out <folder>
//                [--against <Pteron.app>] [--socket <path>] [--profiles 3g] [--runs 5] [--only first,saved:plain,…]
// The app is a BENCH build (scripts/bench/run.sh, Release and `BENCH`); its marks are
// `-linkMarks` (LinkMarks.swift), the keys `-echoTest` (EchoProbe). `--socket`: the server's
// socket when it is on another Mac and comes here through `ssh -L <path>:<socket there>`.
//
// With `--against`, the baseline's app and `--app` take turns run by run, so both see the same Mac at the same
// time: the results are in <out>/base and <out>/new, for compare.mjs.
//
//   first          nothing saved, a new install: the tab of zz-link-a
//   saved:<pane>   a cold launch with that tab saved from the launch before (`shell` is the first tab)
//   switch:<pane>  a pane never opened, from another one, by its `rexduo:` link
//   during:<pane>  the same right after the coloured pane showed its screen, while its history still loads
//   back:<pane>    back to it after four other panes, which park it (`mount` says how it came)
//   return:<s>     back from the background after that many seconds
//   visit:<pane>@<s>  the same so many seconds after the first tab became current, which is when others begin to load
//   tour:<s>       the same for the plain, the coloured and an empty pane one after another in one launch, for a start at
//                  which nothing loads any more; each is kept as a `visit` of its own. The empty one is another session's
//   memory         a minute on the first tab, then what the app's memory comes to (with LINK_LAYOUT=long: server.mjs)
//   sample         two cold launches with a saved tab under `sample`, every millisecond for 4 s: the call trees of
//                  the second are in <out>/launch-<run>.txt. Its times are the sampler's too: not for a table
//   keys[:<s>]     twelve keys, 0.8 s apart, from the moment the pane is live, or so many seconds later
//
// Only for a simulator made for this and only for that server: `saved`, `switch`, `back` and
// `return` save it as the app's one computer and let the app open its tabs, as a user's.
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import { startProxy, clock } from './proxy.mjs';
import { first, LAYOUT } from './server.mjs';
const o = {}; for (let i = 2; i < process.argv.length; i += 2) o[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
if (!o.sim || !o.app || !o.rex || !o.out) { console.error('usage: app.mjs --sim id --app Pteron.app --rex dir --out dir [--socket path] [--profiles 3g] [--runs 5] [--only a,b]'); process.exit(2); }
const BUNDLE = 'dev.abrahamgonzalez.rexduo', PORT = 47831, ID = '00000000-0000-4000-8000-0000000000BE';
const socket = o.socket ?? `${o.rex}/rex.sock`;
const sim = (...a) => execFileSync('xcrun', ['simctl', ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const quietly = (...a) => { try { return sim(...a); } catch { return ''; } };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const saved = Buffer.from(JSON.stringify([{ id: ID, name: 'bench', url: `http://127.0.0.1:${PORT}` }])).toString('hex');
const APPS = o.against ? [[o.against, `${o.out}/base`], [o.app, `${o.out}/new`]] : [[o.app, o.out]];
let app = o.app;
for (const [, dir] of APPS) fs.mkdirSync(dir, { recursive: true });

/// The panes, by the content in their tab's name: asked once, past the slow link.
async function panes() {
  const direct = await startProxy({ to: socket, profile: 'none', tls: 'off' }), out = [];
  const ws = new WebSocket(`ws://127.0.0.1:${direct.port}/api/control`, 'rex.control.v1'), waiting = new Map();
  const call = (method, payload) => new Promise((r) => { const id = String(waiting.size + 1); waiting.set(id, r); ws.send(JSON.stringify({ type: 'request', id, method, payload })); });
  await new Promise((r, no) => {
    ws.onopen = () => ws.send(JSON.stringify({ type: 'hello', api_revision: 31, client: { kind: 'other', name: 'link-bench' } })); ws.onerror = no;
    ws.onmessage = (e) => { const m = JSON.parse(e.data); if (m.type === 'welcome') r(); else if (m.type === 'response') waiting.get(m.id)?.(m.payload); };
  });
  for (const s of (await call('session.list', {})).sessions) {
    const { view } = await call('session.attach', { session_id: s.session_id });
    for (const w of view.windows) { const kinds = w.label.split('-').slice(0, -1); w.layers.flatMap((l) => l.blocks).forEach((b, i) => out.push({ session: s.session_id, window: w.id ?? w.window_id, block: b.id ?? b.block_id, kind: kinds[i], label: s.label })); }
  }
  ws.close(); await direct.close();
  if (out.length !== LAYOUT.flatMap(([, tabs]) => tabs.flat()).length || out.some((p) => !p.window || !p.block || !p.label.startsWith('zz-link-'))) throw new Error('not server.mjs\'s server: ' + JSON.stringify(out));
  return out;
}
const PANES = await panes();
// The system asks "Open in Pteron?" for a link from outside. This simulator, made for the run, is told
// yes beforehand, as the button would write it.
sim('spawn', o.sim, 'defaults', 'write', 'com.apple.launchservices.schemeapproval', 'com.apple.CoreSimulator.CoreSimulatorBridge-->rexduo', BUNDLE);
const pane = (kind, n = 0) => PANES.filter((p) => p.kind === kind)[n];
const link = (p) => `rexduo://pane?${new URLSearchParams({ server: ID, session: p.session, window: p.window, block: p.block })}`;

let folder = null, out = null;
/// The pane the scenario is about: the last one asked for.
let block = null;
const file = () => `${folder}/Documents/perf/link.jsonl`;
const marks = () => { try { return fs.readFileSync(file(), 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)); } catch { return []; } };
/// Waits for a mark at or after `from`; throws after `limit` seconds.
async function mark(name, from, detail = '', limit = 60) {
  for (const end = clock() + limit * 1000; clock() < end; await sleep(50)) { const m = marks().find((x) => x.m === name && x.t >= from && x.d.includes(detail)); if (m) return m; }
  throw new Error(`no ${name} ${detail} after ${limit} s`);
}
/// The splash's end, which only newer builds tell of.
const opened = (t) => mark('opened', t, '', 10).catch(() => {});
function fresh(withSaved) {
  quietly('terminate', o.sim, BUNDLE); quietly('uninstall', o.sim, BUNDLE); sim('install', o.sim, app);
  if (withSaved) { sim('spawn', o.sim, 'defaults', 'write', BUNDLE, 'servers', '-data', saved); sim('spawn', o.sim, 'defaults', 'write', BUNDLE, 'onboardingDone', '-bool', 'YES'); }
}
function launch(...args) { const t = clock(); sim('launch', o.sim, BUNDLE, '-linkMarks', 'YES', ...args); folder = sim('get_app_container', o.sim, BUNDLE, 'data'); return t; }
const away = () => sim('launch', o.sim, 'com.apple.Preferences');
async function open(p) { block = p.block; const t = clock(); sim('openurl', o.sim, link(p)); await mark('mount', t, p.block); await mark('current', t, p.block); return t; }
/// A launch on the first tab, with everything read.
async function settled() { block = pane('shell').block; const t = launch(); await mark('current', t, block); await mark('metadata', t); await sleep(1000); }

const SCENARIOS = {
  async first() { fresh(false); block = pane('shell').block; const t = launch('-servers', `<${saved}>`, '-autoOpen', 'zz-link-a'); await mark('current', t, block); await mark('metadata', t); await opened(t); return t; },
  async saved(kind) {
    fresh(true); await settled(); if (kind !== 'shell') await open(pane(kind)); await sleep(2000);
    away(); await sleep(4000); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    const t = launch(); await mark('current', t, pane(kind).block); await mark('metadata', t); await opened(t); return t;
  },
  async switch(kind) { fresh(true); await settled(); return open(pane(kind, kind === 'shell' ? 1 : 0)); },
  async visit(arg) {
    const [kind, seconds] = arg.split('@');
    fresh(true); const t = launch(); await mark('current', t, pane('shell').block); await sleep(Number(seconds) * 1000); return open(pane(kind, kind === 'shell' ? 1 : 0));
  },
  async tour(seconds) {
    fresh(true); const t = launch(); await mark('current', t, pane('shell').block); await sleep(Number(seconds) * 1000);
    const parts = [];
    for (const [kind, n] of [['plain', 0], ['colour', 0], ['shell', 1]]) { parts.push({ pane: `${kind}@${seconds}`, asked: await open(pane(kind, n)), block }); await sleep(2500); }
    return { t, parts };
  },
  async memory() {
    fresh(true); const t = launch(); await mark('current', t, pane('shell').block); await sleep(60000);
    const pid = /^(\d+)\s.*UIKitApplication:dev\.abrahamgonzalez\.rexduo\b/m.exec(sim('spawn', o.sim, 'launchctl', 'list'))[1];
    const [, size, unit] = /phys_footprint: ([\d.]+) (KB|MB|GB)/.exec(execFileSync('/usr/bin/footprint', ['-p', pid], { encoding: 'utf8' }));
    return { t, memory: Number(size) * { KB: 1 / 1024, MB: 1, GB: 1024 }[unit] };
  },
  async during(kind) {
    fresh(true); await settled();
    const left = pane('colour'), t = clock(); sim('openurl', o.sim, link(left)); await mark('mount', t, left.block); await mark('ready', t, left.block);
    return open(pane(kind, kind === 'shell' ? 1 : 0));
  },
  async back(kind) {
    fresh(true); await settled(); if (kind !== 'shell') await open(pane(kind));
    for (const p of [pane('alternate'), pane('shell', 3), pane('shell', 4), pane('shell', 1)]) { await open(p); await sleep(1500); }
    return open(pane(kind));
  },
  async return(seconds) {
    fresh(true); await settled(); away(); await sleep(Number(seconds) * 1000);
    const t = clock(); sim('launch', o.sim, BUNDLE); const on = (await mark('mount', t, 'resumed')).d.split(' ')[1]; await mark('current', t, on); await sleep(5000); return t;
  },
  async sample() {
    fresh(true); await settled(); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    await settled(); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    const s = spawn('/usr/bin/sample', ['Pteron', '4', '1', '-wait', '-mayDie', '-file', `${out}`.replace(/3g__.*__/, 'launch-').replace('.json', '.txt')], { stdio: 'ignore' }), ended = new Promise((r) => s.on('exit', r));
    await sleep(1000); const t = launch(); await mark('metadata', t); await ended; return t;
  },
  async keys(start = 0) {
    fresh(false); block = pane('shell').block; const t = launch('-servers', `<${saved}>`, '-autoOpen', 'zz-link-a', '-echoTest', 'link', '-echoStart', String(Number(start)), '-echoKeys', '12', '-echoEvery', '0.8');
    const f = `${folder}/Documents/perf/link.json`; for (const end = clock() + 60000 + start * 1000; !fs.existsSync(f) && clock() < end;) await sleep(250);
    await sleep(200); return { t, echo: JSON.parse(fs.readFileSync(f, 'utf8')) };
  },
};
// One launch nobody counts: the first after the simulator's start is up to 0.5 s slower than the rest.
{ first(o.rex); const proxy = await startProxy({ to: socket, listen: PORT, profile: 'none', tls: 'off' }); try { await SCENARIOS.first(); } catch (e) { console.log('warm-up:', String(e.message ?? e).slice(0, 200)); } quietly('terminate', o.sim, BUNDLE); await proxy.close(); }
const list = (o.only ?? 'first,saved:shell,saved:plain,saved:colour,switch:shell,switch:plain,switch:colour,switch:alternate,back:plain,back:shell,return:30,return:180,keys').split(',');
for (const profile of (o.profiles ?? '3g').split(',')) for (let run = 1; run <= Number(o.runs ?? 5); run++) for (const one of list)
// Each round begins with the other app than the round before.
for (const [path, dir] of run % 2 ? APPS : [...APPS].reverse()) {
  app = path;
  const [scenario, arg = ''] = one.split(':'); out = `${dir}/${profile}__app-${scenario}${arg && `-${arg.replace('@', '-')}`}__${run}.json`;
  if (fs.existsSync(out)) continue;
  first(o.rex);
  const proxy = await startProxy({ to: socket, listen: PORT, profile, tls: 'charge', deflate: o.deflate !== 'no' });
  const r = { profile, scenario: `app-${scenario}`, pane: arg, run };
  try { const v = await SCENARIOS[scenario](arg); r.asked = v.t ?? v; r.block = block; if (v.echo) r.echo = v.echo; if (v.memory) r.memory = v.memory; r.parts = v.parts; } catch (e) { r.error = String(e.message ?? e).slice(0, 400); }
  quietly('terminate', o.sim, BUNDLE);
  const { parts = [], ...whole } = r, all = marks();
  fs.writeFileSync(out, JSON.stringify({ ...whole, app: all, wire: proxy.wire(), events: proxy.events }));
  parts.forEach((p, i) => fs.writeFileSync(`${dir}/${profile}__app-visit-${p.pane.replace('@', '-')}__${run}.json`,
    JSON.stringify({ profile, scenario: 'app-visit', ...p, run, app: all.filter((m) => m.t < (parts[i + 1]?.asked ?? Infinity)) })));
  console.log(...(o.against ? [dir === `${o.out}/new` ? 'new ' : 'base'] : []), profile, one, run, r.error ?? marks().filter((m) => m.t >= r.asked - 5000 && (m.t >= r.asked || m.m === 'process')).map((m) => `${m.m}${m.m === 'mount' || m.m === 'saved' ? ':' + m.d.split(' ')[0] : ''}=${Math.round(m.t - r.asked)}`).join(' '));
  await proxy.close();
}
process.exit(0);

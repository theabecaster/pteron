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
//   sample         two cold launches with a saved tab under `sample`, every millisecond for 4 s: the call trees of
//                  the second are in <out>/launch-<run>.txt. Its times are the sampler's too: not for a table
//   keys           twelve keys, 0.8 s apart, from the moment the pane is live
//   seven          seven tabs in turn; 42 s after the first was left back to it, and then to the second and the third,
//                  each with a line of output meanwhile. Letters are typed all the time from 0.25 s after the first link
//   echo:<rest|busy>  the same tabs, 20 s of rest (`rest`), then twelve keys in the last one: the six left ones silent,
//                  or the third one left writing 2 KB/s since 3 s
//   memory         the app's footprint with one long tab and with seven, and how each of the six left ones comes back
//
// Only for a simulator made for this and only for that server: `saved`, `switch`, `back` and
// `return` save it as the app's one computer and let the app open its tabs, as a user's.
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import { startProxy, clock } from './proxy.mjs';
import { add, first } from './server.mjs';
const o = {}; for (let i = 2; i < process.argv.length; i += 2) o[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
if (!o.sim || !o.app || !o.rex || !o.out) { console.error('usage: app.mjs --sim id --app Pteron.app --rex dir --out dir [--socket path] [--profiles 3g] [--runs 5] [--only a,b]'); process.exit(2); }
const BUNDLE = 'dev.abrahamgonzalez.rexduo', PORT = 47831, ID = '00000000-0000-4000-8000-0000000000BE';
const socket = o.socket ?? `${o.rex}/rex.sock`;
const sim = (...a) => execFileSync('xcrun', ['simctl', ...a], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const quietly = (...a) => { try { return sim(...a); } catch { return ''; } };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const saved = Buffer.from(JSON.stringify([{ id: ID, name: 'bench', url: `http://127.0.0.1:${PORT}` }])).toString('hex');
const list = (o.only ?? 'first,saved:shell,saved:plain,saved:colour,switch:shell,switch:plain,switch:colour,switch:alternate,back:plain,back:shell,return:30,return:180,keys').split(',');
/// The sessions that only some scenarios need, behind the server's own.
const MORE = [...list.some((l) => /^(seven|echo)/.test(l)) ? [['zz-link-d', [['shell']]]] : [], ...list.includes('memory') ? [['zz-link-m', Array(7).fill(['colour'])]] : []];
for (const [label, tabs] of MORE) add(o.rex, label, tabs);
if (MORE.length) await sleep(3000);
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
  if (out.length !== 10 + MORE.flatMap(([, tabs]) => tabs).length || out.some((p) => !p.window || !p.block || !p.label.startsWith('zz-link-'))) throw new Error('not server.mjs\'s server: ' + JSON.stringify(out));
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
async function settled(...args) { block = pane('shell').block; const t = launch(...args); await mark('current', t, block); await mark('metadata', t); await sleep(1000); }
/// Types into panes past the slow link, as somebody at the computer would.
async function type(some, data) {
  const direct = await startProxy({ to: socket, profile: 'none', tls: 'off' }), ws = new WebSocket(`ws://127.0.0.1:${direct.port}/api/control`, 'rex.control.v1'), waiting = new Map();
  const call = (method, payload) => new Promise((r, no) => { const id = String(waiting.size + 1); waiting.set(id, (m) => (m.error ? no(new Error(JSON.stringify(m.error))) : r())); ws.send(JSON.stringify({ type: 'request', id, method, payload })); });
  await new Promise((r, no) => {
    ws.onopen = () => ws.send(JSON.stringify({ type: 'hello', api_revision: 31, client: { kind: 'other', name: 'link-bench' } })); ws.onerror = no;
    ws.onmessage = (e) => { const m = JSON.parse(e.data); if (m.type === 'welcome') r(); else if (m.type === 'response') waiting.get(m.id)?.(m); };
  });
  for (const p of some) { await call('session.attach', { session_id: p.session }); await call('com.superlogical.terminal.write', { session_id: p.session, block_id: p.block, args: { data } }); }
  ws.close(); await direct.close();
}
const SEVEN = () => [pane('shell'), pane('plain'), pane('colour'), pane('alternate'), pane('shell', 3), pane('shell', 5), pane('shell', 6)];
/// Opens the tabs after the first, and says when each but the last was left.
async function walk(tabs) { const left = []; for (const p of tabs.slice(1)) { await sleep(1500); left.push(clock()); await open(p); } return left; }
/// The app's own keys begin (`-echoWait`).
const keysBegin = () => fs.writeFileSync(`${folder}/Documents/perf/type`, '');
const until = (t) => sleep(Math.max(0, t - clock()));
const visits = [];

const SCENARIOS = {
  async first() { fresh(false); block = pane('shell').block; const t = launch('-servers', `<${saved}>`, '-autoOpen', 'zz-link-a'); await mark('current', t, block); await mark('metadata', t); await opened(t); return t; },
  async saved(kind) {
    fresh(true); await settled(); if (kind !== 'shell') await open(pane(kind)); await sleep(2000);
    away(); await sleep(4000); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    const t = launch(); await mark('current', t, pane(kind).block); await mark('metadata', t); await opened(t); return t;
  },
  async switch(kind) { fresh(true); await settled(); return open(pane(kind, kind === 'shell' ? 1 : 0)); },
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
    const t = clock(); sim('launch', o.sim, BUNDLE); await mark('mount', t, 'resumed'); await mark('current', t); await sleep(5000); return t;
  },
  async sample() {
    fresh(true); await settled(); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    await settled(); quietly('terminate', o.sim, BUNDLE); await sleep(1500);
    const s = spawn('/usr/bin/sample', ['Pteron', '4', '1', '-wait', '-mayDie', '-file', `${out}`.replace(/3g__.*__/, 'launch-').replace('.json', '.txt')], { stdio: 'ignore' }), ended = new Promise((r) => s.on('exit', r));
    await sleep(1000); const t = launch(); await mark('metadata', t); await ended; return t;
  },
  async seven() {
    fresh(true); await settled('-echoTest', 'link', '-echoWait', 'YES', '-echoKeys', '52', '-echoEvery', '0.4');
    const tabs = SEVEN(), left = await walk(tabs), back = tabs.slice(0, 3), from = Math.max(...back.map((_, i) => left[i] + 42000 - i * 7000), clock() + 6000);
    await until(from - 5000);
    // Signs only: EchoProbe looks for the letters it typed.
    await type(back, '\x15: 0000\r'); await until(from);
    for (const [i, p] of back.entries()) {
      const t = clock(); visits.push({ name: ['shell', 'plain', 'colour'][i], t, block: p.block, away: t - left[i] }); block = p.block;
      if (!i) setTimeout(keysBegin, 250);
      sim('openurl', o.sim, link(p)); await mark('mount', t, p.block); await mark('current', t, p.block); await until(t + 7000);
    }
    return visits[0].t;
  },
  async echo(kind) {
    fresh(true); await settled('-echoTest', 'link', '-echoWait', 'YES', '-echoKeys', '12', '-echoEvery', '0.8');
    const tabs = SEVEN(); await walk(tabs); await sleep(3000); const t = clock();
    if (kind === 'busy') { await type([tabs[2]], `while :; do printf '%0200d\\r' 7; sleep 0.1; done\r`); await sleep(3000); } else await sleep(20000);
    const began = clock(); keysBegin();
    const f = `${folder}/Documents/perf/link.json`; for (const end = clock() + 60000; !fs.existsSync(f) && clock() < end;) await sleep(250);
    await sleep(200); if (kind === 'busy') await type([tabs[2]], '\x03');
    return { t, began, echo: JSON.parse(fs.readFileSync(f, 'utf8')) };
  },
  async memory() {
    const footprint = () => { const pid = execFileSync('/usr/bin/pgrep', ['-f', `${o.sim}.*Pteron.app/Pteron`], { encoding: 'utf8' }).trim().split('\n')[0]; return /Footprint: ([\d.]+ \w+)/.exec(execFileSync('/usr/bin/footprint', [pid], { encoding: 'utf8' }))?.[1]; };
    fresh(true); await settled(); const tabs = [1, 2, 3, 4, 5, 6, 7].map((n) => pane('colour', n)), t = clock(), r = { t, footprints: [footprint()] };
    await open(tabs[0]); await sleep(1500); r.footprints.push(footprint()); await walk(tabs); await sleep(3000); r.footprints.push(footprint());
    for (const p of tabs.slice(0, 6)) { const at = clock(); await open(p); visits.push({ name: 'long', t: at, block: p.block }); await sleep(1500); }
    r.footprints.push(footprint()); return r;
  },
  async keys() {
    fresh(false); block = pane('shell').block; const t = launch('-servers', `<${saved}>`, '-autoOpen', 'zz-link-a', '-echoTest', 'link', '-echoStart', '0', '-echoKeys', '12', '-echoEvery', '0.8');
    const f = `${folder}/Documents/perf/link.json`; for (const end = clock() + 60000; !fs.existsSync(f) && clock() < end;) await sleep(250);
    await sleep(200); return { t, echo: JSON.parse(fs.readFileSync(f, 'utf8')) };
  },
};
// One launch nobody counts: the first after the simulator's start is up to 0.5 s slower than the rest.
{ first(o.rex); const proxy = await startProxy({ to: socket, listen: PORT, profile: 'none', tls: 'off' }); try { await SCENARIOS.first(); } catch (e) { console.log('warm-up:', String(e.message ?? e).slice(0, 200)); } quietly('terminate', o.sim, BUNDLE); await proxy.close(); }
for (const profile of (o.profiles ?? '3g').split(',')) for (let run = 1; run <= Number(o.runs ?? 5); run++) for (const one of list)
// Each round begins with the other app than the round before.
for (const [path, dir] of run % 2 ? APPS : [...APPS].reverse()) {
  app = path; visits.length = 0;
  const [scenario, arg = ''] = one.split(':'); out = `${dir}/${profile}__app-${scenario}${arg && `-${arg}`}__${run}.json`;
  if (fs.existsSync(out)) continue;
  first(o.rex);
  const proxy = await startProxy({ to: socket, listen: PORT, profile, tls: 'charge', deflate: o.deflate !== 'no' });
  const r = { profile, scenario: `app-${scenario}`, pane: arg, run };
  try { const v = await SCENARIOS[scenario](arg); r.asked = v.t ?? v; r.block = block; for (const k of ['echo', 'began', 'footprints']) if (v[k]) r[k] = v[k]; if (visits.length) r.visits = [...visits]; } catch (e) { r.error = String(e.message ?? e).slice(0, 400); }
  quietly('terminate', o.sim, BUNDLE);
  fs.writeFileSync(out, JSON.stringify({ ...r, app: marks(), wire: proxy.wire(), events: proxy.events }));
  console.log(...(o.against ? [dir === `${o.out}/new` ? 'new ' : 'base'] : []), profile, one, run, r.error ?? marks().filter((m) => m.t >= r.asked - 5000 && (m.t >= r.asked || m.m === 'process')).map((m) => `${m.m}${m.m === 'mount' || m.m === 'saved' ? ':' + m.d.split(' ')[0] : ''}=${Math.round(m.t - r.asked)}`).join(' '));
  await proxy.close();
}
process.exit(0);

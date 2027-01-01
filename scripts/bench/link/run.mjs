// Runs the link benchmark's scenarios with the harness and writes one JSON file for each run.
//   node run.mjs --rex <folder of server.mjs> --harness <binary> --out <folder>
//                [--profiles 3g,none] [--runs 5] [--only launch:shell,switch:plain] [--deflate no]
// Each run has a proxy of its own (a new link, an empty queue). A result file that is there is kept,
// so the same command goes on after a stop. report.mjs prints the table and the waterfalls.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import { startProxy } from './proxy.mjs';
const o = {}; for (let i = 2; i < process.argv.length; i += 2) o[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
if (!o.rex || !o.harness || !o.out) { console.error('usage: run.mjs --rex dir --harness binary --out dir [--profiles 3g,none] [--runs 5] [--only a:b,…]'); process.exit(2); }
export const SCENARIOS = ['launch:shell', 'launch:plain', 'launch:colour', 'launch:alternate', 'switch:shell', 'switch:plain', 'switch:colour', 'switch:alternate', 'parked:shell', 'parked:plain', 'key:shell'];
const list = o.only ? o.only.split(',') : SCENARIOS;
fs.mkdirSync(o.out, { recursive: true });
for (const profile of (o.profiles ?? '3g,none').split(',')) for (let run = 1; run <= Number(o.runs ?? 5); run++) for (const one of list) {
  const [scenario, pane] = one.split(':'), file = `${o.out}/${profile}__${scenario}-${pane}__${run}.json`;
  if (fs.existsSync(file)) continue;
  const proxy = await startProxy({ to: `${o.rex}/rex.sock`, profile, tls: 'charge', deflate: o.deflate !== 'no' });
  let text = '', err = '';
  const spawned = performance.timeOrigin + performance.now();
  await new Promise((done) => {
    const c = spawn(o.harness, [`http://127.0.0.1:${proxy.port}`, scenario, pane], { stdio: ['ignore', 'pipe', 'pipe'] });
    c.stdout.on('data', (d) => { text += d; }); c.stderr.on('data', (d) => { err += d; }); c.on('close', done);
  });
  let r; try { r = JSON.parse(text.trim().split('\n').pop()); } catch { r = { error: `no result: ${text}${err}`.slice(0, 500) }; }
  fs.writeFileSync(file, JSON.stringify({ profile, deflate: o.deflate !== 'no', scenario, pane, run, spawned, ...r, wire: proxy.wire(), events: proxy.events }));
  console.log(`${profile} ${one} ${run}`, r.error ?? Object.entries(r.marks).filter(([, v]) => v > 1e12).map(([k, v]) => `${k}=${Math.round(v - r.marks.start)}`).join(' '), r.marks?.keySync ? `keySync=${r.marks.keySync.toFixed(0)} keyIdle=${r.marks.keyIdle?.toFixed(0)}` : '');
  await proxy.close();
}

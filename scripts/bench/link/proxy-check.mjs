// Checks proxy.mjs against its own profiles: round trips, both rates, sharing, the standing queue and
// loss; then every event. `node proxy-check.mjs` prints the numbers and ends with 1 when one is off.
// About 4 minutes.
import net from 'node:net';
import { startProxy, PROFILES, clock } from './proxy.mjs';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const SHARE = 1200 / 1312;  // what is left of the rate after the headers
/// The time TLS's flights take on the line: 517 and 80 bytes up, 2,900 down, with headers.
const flights = (p) => (517 + 112 + 80 + 112) / (p.up / 8) + (2900 + 3 * 112) / (p.down / 8);
let failed = 0;
const check = (name, got, want, by, unit) => {
  const ok = got !== null && Math.abs(got - want) <= by; if (!ok) failed++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}: ${got?.toFixed(0)} ${unit}, wanted ${want.toFixed(0)} ± ${by.toFixed(0)}`);
};
// "p": answered with one byte. "d<n>\n": n bytes come back. Anything else is counted as an upload.
const server = net.createServer((s) => {
  s.on('error', () => {});
  let n = 0;
  s.on('data', (c) => {
    if (c[0] === 112) return s.write('q');
    if (c[0] === 100) return s.write(Buffer.alloc(Number(c.subarray(1))));
    n += c.length; if (c[c.length - 1] === 1) s.write(`${n}`);
  });
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const connect = (port) => new Promise((r) => { const s = net.connect(port, '127.0.0.1', () => { s.setNoDelay(true); r(s); }); });
const bytes = (s, want) => new Promise((r) => { let n = 0; const f = (c) => { n += c.length; if (n >= want) { s.off('data', f); r(clock()); } }; s.on('data', f); });
const ping = async (s) => { const t = clock(), a = bytes(s, 1); s.write('p'); return await a - t; };
const upload = async (s, body) => { const t = clock(), a = bytes(s, 1); s.write(body); return await a - t; };
const download = async (s, n) => { const t = clock(), a = bytes(s, n); s.write(`d${n}`); return await a - t; };

for (const [profile, tls] of [['3g', 'off'], ['3g', 'charge'], ['3greal', 'off'], ['edge', 'off'], ['k64', 'off'], ['fast', 'off']]) {
  const p = PROFILES[profile], rtt = 2 * p.delay, proxy = await startProxy({ to: server.address().port, tls, profile });
  console.log(`-- ${profile}, TLS ${tls}`);
  /// What the line carries in so many seconds.
  const down = (sec) => Math.round(p.down * SHARE / 8 * 1000 * sec), up = (sec) => Math.round(p.up * SHARE / 8 * 1000 * sec);
  const t0 = clock(), s = await connect(proxy.port);
  /// A round trip of one byte, with its packets on the line. An acknowledgement may be in front of it.
  const turn = rtt + 113 / (p.up / 8) + 113 / (p.down / 8);
  s.write('p'); await bytes(s, 1);
  // A connection's own round trip, TLS's one, and the first byte's.
  check('first answer on a new connection', clock() - t0, (tls === 'off' ? 2 * turn : 2 * turn + rtt + flights(p)), 25 + turn - rtt, 'ms');
  check('round trip', await ping(s), turn, 10 + turn - rtt, 'ms');
  if (tls === 'off') {
    await download(s, down(3));                            // past slow start
    check('download', down(6) * 8 / (await download(s, down(6)) - rtt), p.down * SHARE, p.down * 0.02, 'kbit/s');
    const body = Buffer.alloc(up(5)); body[body.length - 1] = 1;
    await upload(s, body);
    check('upload', body.length * 8 / (await upload(s, body) - rtt), p.up * SHARE, p.up * 0.04, 'kbit/s');
    const s2 = await connect(proxy.port); await ping(s2);
    await download(s2, down(1.5));
    const both = clock(); await Promise.all([download(s, down(3)), download(s2, down(3))]);
    check('two downloads at once, together', 2 * down(3) * 8 / (clock() - both - rtt), p.down * SHARE, p.down * 0.03, 'kbit/s');
    const long = download(s, down(6) + p.buffer); await sleep(3000);
    check('round trip behind a full buffer', await ping(s2), rtt + p.buffer / (p.down / 8), 0.1 * (rtt + p.buffer / (p.down / 8)), 'ms');
    await long;
    const s3 = await connect(proxy.port); await ping(s3);
    // 60,000 bytes: 12,000 at once, then the window doubles: 2 more round trips' waits at most.
    console.log(`     60,000 bytes on a new connection: ${(await download(s3, 60000)).toFixed(0)} ms (line time ${(60000 / (p.down * SHARE / 8) + rtt).toFixed(0)})`);
  }
  await proxy.close();
}
// Side by side, each on a link of its own.
console.log('-- loss');
await Promise.all(['3gl10', '3gl20', '3gl30'].map(async (profile) => {
  const p = PROFILES[profile], runs = await Promise.all([1, 1, 2, 3].map(async (seed) => {
    const proxy = await startProxy({ to: server.address().port, tls: 'off', profile, seed }), s = await connect(proxy.port), before = proxy.wire().down;
    const took = await download(s, 300_000), sent = (proxy.wire().down - before) / (250 * 1312); await proxy.close();
    return { took, sent };
  }));
  console.log(`     ${profile}: 300 KB in ${runs.map((r) => (r.took / 1000).toFixed(1)).join(', ')} s (seeds 1, 1, 2, 3); ${(3e5 * 8 / (p.down * SHARE) / 1000).toFixed(1)} without loss`);
  check(`${profile}, copies sent for 100 packets`, 100 * runs.reduce((n, r) => n + r.sent, 0) / 4, 100 / (1 - p.loss), 8, '');
}));

// Events. This server takes an upgrade's head, says 101 and answers each frame with one message of 400 bytes;
// the first on /api/data begins as a WELCOME does.
const heard = { closed: 0 };
const upgrade = net.createServer((s) => {
  let head = false; s.on('error', () => {}); s.on('close', () => { heard.closed++; });
  s.on('data', () => {
    if (!head) { head = true; return s.write('HTTP/1.1 101 ok\r\n\r\n'); }
    const m = Buffer.alloc(404, 7); m[0] = 0x82; m[1] = 126; m.writeUInt16BE(400, 2); m[4] = 0x81; s.write(m);
  });
});
await new Promise((r) => upgrade.listen(0, '127.0.0.1', r));
const RTT = 2 * PROFILES['3g'].delay;
const open = async (port, path) => {
  const s = await connect(port), c = { s, got: 0, end: null, error: null };
  s.on('data', (d) => { c.got += d.length; c.at = clock(); }); s.on('end', () => { c.end = clock(); }); s.on('error', (e) => { c.error = e.code; });
  s.on('close', () => { c.end ??= clock(); });
  s.write(`GET ${path} HTTP/1.1\r\n\r\n`);
  while (!c.got) await sleep(5);
  c.got = 0;
  /// Asks for a message and gives the time to its last byte, or null.
  c.ask = async (limit) => { c.got = 0; const t = clock(); s.write(Buffer.from([0x81, 1, 65])); while (c.got < 404 && clock() - t < limit) await sleep(2); return c.got < 404 ? null : c.at - t; };
  return c;
};
const yes = (name, ok, more = '') => { if (!ok) failed++; console.log(`${ok ? 'ok  ' : 'FAIL'} ${name} ${more}`); };
/// A link of its own for each event, with a data and a control connection that work.
const event = async (title, what) => {
  const proxy = await startProxy({ to: upgrade.address().port, tls: 'off' });
  const data = await open(proxy.port, '/api/data'), control = await open(proxy.port, '/api/control');
  await data.ask(1000); await control.ask(1000);
  console.log(`-- ${title}`); heard.closed = 0;
  await what(proxy, data, control); await proxy.close();
};
await event('cut, data', async (proxy, data, control) => {
  proxy.fault('cut', 'data'); await sleep(1000);
  yes('nothing happens before the next message', !data.end);
  const ms = await data.ask(1000);
  yes('it ends inside the message, in order', ms === null && data.got === 403 && data.end && !data.error, `${data.got} of 404 bytes`);
  yes('the control connection goes on', await control.ask(1000) !== null);
});
await event('reset, data', async (proxy, data, control) => {
  const t = clock(); proxy.fault('reset', 'data'); await sleep(50);
  yes('it is told at once', data.error === 'ECONNRESET', `${data.error} after ${(data.end - t).toFixed(0)} ms`);
  yes('the control connection goes on', await control.ask(1000) !== null);
  yes('the server hears of it', heard.closed === 1);
});
await event('hole, all', async (proxy, data, control) => {
  proxy.fault('hole', 'all');
  const [a, b] = await Promise.all([data.ask(3000), control.ask(3000)]);
  yes('nothing comes and nobody is told', a === null && b === null && !data.got && !data.end && !control.end && !heard.closed);
  data.s.destroy(); await sleep(500); yes('not even of the client\'s close', !heard.closed);
  check('a new connection answers', await (await open(proxy.port, '/api/data')).ask(1000), RTT, 30, 'ms');
});
await event('freeze 5 s, all', async (proxy, data, control) => {
  const over = proxy.fault('freeze', 'all', 5), t = clock(), fresh = open(proxy.port, '/api/data').then(() => clock() - t);
  const [a, b] = await Promise.all([data.ask(9000), control.ask(9000)]);
  // Asked at once, so the tries are at 1, 3 and 7 s.
  check('data, by TCP\'s next try', a, 7000 + RTT, 40, 'ms'); check('control', b, 7000 + RTT, 40, 'ms'); await over;
  check('a connection begun in it, with its two round trips', await fresh, 7000 + 2 * RTT, 40, 'ms');
  check('afterwards', await data.ask(1000), RTT, 20, 'ms');
});
await event('freeze 2 s, data', async (proxy, data, control) => {
  proxy.fault('freeze', 'data', 2); const asked = data.ask(5000);
  check('control, meanwhile', await control.ask(1000), RTT, 20, 'ms');
  data.s.end(); await sleep(1200); yes('the server hears nothing in it', !heard.closed);
  check('data', await asked, 3000 + RTT, 40, 'ms'); await sleep(500); yes('and then that it was closed', heard.closed === 1);
});
await event('late 2 s, data', async (proxy, data, control) => {
  proxy.fault('late', 'data', 2);
  const late = await open(proxy.port, '/api/data');
  check('the next welcome', await late.ask(4000), 2000 + RTT, 40, 'ms'); check('the message after it', await late.ask(1000), RTT, 20, 'ms');
  check('the welcome after that', await (await open(proxy.port, '/api/data')).ask(4000), RTT, 20, 'ms');
});
upgrade.close();
const free = await startProxy({ to: server.address().port, tls: 'off', profile: 'none' });
const s = await connect(free.port); await ping(s);
console.log(`     profile none: round trip ${(await ping(s)).toFixed(2)} ms, 50 MB at ${(50e6 * 8 / 1e6 / (await download(s, 50e6)) ).toFixed(1)} Gbit/s`);
await free.close(); server.close();
process.exit(failed ? 1 : 0);

// Checks proxy.mjs against its own profile: round trips, both rates, sharing, and the standing
// queue. `node proxy-check.mjs` prints the numbers and ends with 1 when one is off. About 40 s.
import net from 'node:net';
import { startProxy, PROFILES, clock } from './proxy.mjs';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const SHARE = 1200 / 1312;  // what is left of the rate after the headers
/// The time TLS's flights take on the line: 517 and 80 bytes up, 2,900 down, with headers.
const FLIGHTS = (517 + 112 + 80 + 112) / (330 / 8) + (2900 + 3 * 112) / (780 / 8);
let failed = 0;
const check = (name, got, want, by, unit) => {
  const ok = Math.abs(got - want) <= by; if (!ok) failed++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}: ${got.toFixed(0)} ${unit}, wanted ${want.toFixed(0)} ± ${by}`);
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
const p = PROFILES['3g'], rtt = 2 * p.delay;
const connect = (port) => new Promise((r) => { const s = net.connect(port, '127.0.0.1', () => { s.setNoDelay(true); r(s); }); });
const bytes = (s, want) => new Promise((r) => { let n = 0; const f = (c) => { n += c.length; if (n >= want) { s.off('data', f); r(clock()); } }; s.on('data', f); });
const ping = async (s) => { const t = clock(), a = bytes(s, 1); s.write('p'); return await a - t; };
const download = async (s, n) => { const t = clock(), a = bytes(s, n); s.write(`d${n}`); return await a - t; };

for (const tls of ['off', 'charge']) {
  const proxy = await startProxy({ to: server.address().port, tls });
  const s = await connect(proxy.port);
  check(`tls ${tls}: a new connection's first answer`, await ping(s), rtt * (tls === 'charge' ? 3 : 2) + (tls === 'charge' ? FLIGHTS : 0), 30, 'ms');
  const pings = []; for (let i = 0; i < 10; i++) pings.push(await ping(s));
  check(`tls ${tls}: round trip, median of 10`, pings.sort((a, b) => a - b)[5], rtt, 12, 'ms');
  if (tls === 'off') {
    await download(s, 200000);                             // past slow start
    const n = 600000, took = await download(s, n) - rtt;
    check('download', n * 8 / took, p.down * SHARE, 15, 'kbit/s');
    const up = Buffer.alloc(200000); up[199999] = 1;
    const t = clock(), a = bytes(s, 6); s.write(up);
    check('upload', 200000 * 8 / (await a - t - rtt), p.up * SHARE, 15, 'kbit/s');
    const s2 = await connect(proxy.port); await ping(s2);
    await download(s2, 100000);
    const both = clock(); await Promise.all([download(s, 300000), download(s2, 300000)]);
    check('two downloads at once, together', 600000 * 8 / (clock() - both - rtt), p.down * SHARE, 20, 'kbit/s');
    const long = download(s, 600000); await sleep(3000);
    check('round trip behind a full buffer', await ping(s2), rtt + p.buffer / (p.down / 8), 80, 'ms');
    await long;
    const s3 = await connect(proxy.port); await ping(s3);
    // 60,000 bytes: 12,000 at once, then the window doubles: 2 more round trips' waits at most.
    console.log(`     60,000 bytes on a new connection: ${(await download(s3, 60000)).toFixed(0)} ms (line time ${(60000 / (p.down * SHARE / 8) + rtt).toFixed(0)})`);
  }
  await proxy.close();
}
const free = await startProxy({ to: server.address().port, tls: 'off', profile: 'none' });
const s = await connect(free.port); await ping(s);
console.log(`     profile none: round trip ${(await ping(s)).toFixed(2)} ms, 50 MB at ${(50e6 * 8 / 1e6 / (await download(s, 50e6)) ).toFixed(1)} Gbit/s`);
await free.close(); server.close();
process.exit(failed ? 1 : 0);

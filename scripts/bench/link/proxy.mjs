// A TCP proxy that behaves like one slow link: every connection through it shares the same
// rate, delay and buffer, as every connection of a phone shares its radio. Node only, no pf,
// no dnctl, no Network Link Conditioner: nothing outside the connections made to it changes.
//
//   node proxy.mjs --to unix:/path/rex.sock [--listen 8765] [--profile 3g|none]
//                  [--tls charge|real|off --key k.pem --cert chain.pem] [--log out.jsonl] [--deflate no]
//
// Upgrade headers pass untouched, and what is counted is what crosses the link; a compressed
// message's size after unpacking is logged beside it (`plain`). `--deflate no` is the one exception:
// it renames the client's Sec-WebSocket-Extensions header, byte for byte as long, so that the server
// sends everything uncompressed: what a client that offers no compression would get.
//
// What it models, for each direction of the link:
//   - bytes leave in packets of at most 1,200 (Tailscale's MTU of 1,280 less headers), one after
//     the other for all connections, at the profile's rate, which counts the headers: 112 bytes a
//     packet (IP 20, TCP 32, and Tailscale's WireGuard, UDP and IP: 60);
//   - each packet arrives the one-way delay after it left, in order, and none is lost;
//   - one buffer for the whole direction. What finds it full waits in its own connection (the
//     sender is held back) and enters in turns, one packet for each connection;
//   - TCP's slow start: a connection has 10 packets on their way at first, and one more for each
//     packet acknowledged. An acknowledgement for every second packet takes room the other way.
//
// What loopback leaves out and this charges:
//   - the TCP handshake: nothing a client sends leaves before one round trip has passed;
//   - TLS 1.3: `--tls real` ends real TLS behind the link, so its flights cross it as they are.
//     `--tls charge` is for plain http: one more round trip with flights of the usual size
//     (ClientHello 517, the server's flight 2,900 as with a Let's Encrypt chain, Finished 80).
//     TLS's own bytes for each record (22) are not charged there.
// Not modelled: loss, retransmission, jitter, radio wake-up, DNS, the WireGuard handshake and
// Tailscale's own path finding. The size of a real network's buffer is not known; 64 KB is a choice.
//
// It logs one JSON object a line, times in epoch milliseconds: `open`, `first` (byte, each way),
// `close` with the bytes, and with plain http or `charge` also every WebSocket message with the time
// it entered the link and the time its last byte arrived, and where a terminal's snapshot had its
// screen (READY) and its end (FINISH). No message content is logged, only method names and sizes.
import net from 'node:net';
import tls from 'node:tls';
import fs from 'node:fs';
import zlib from 'node:zlib';
import { pathToFileURL } from 'node:url';

export const PROFILES = {
  // Apple's Network Link Conditioner, "3G": kilobits a second, milliseconds one way.
  '3g': { down: 780, up: 330, delay: 100, buffer: 65536 },
  none: null,
};
const PACKET = 1200, HEADERS = 112, INITIAL_WINDOW = 10 * PACKET, LARGEST_WINDOW = 1 << 20;
export const clock = () => performance.timeOrigin + performance.now();

const withoutOffer = (c) => Buffer.from(c.toString('latin1').replace(/^Sec-WebSocket-Extensions:/im, 'Not-WebSocket-Extensions:'), 'latin1');

/// Runs what is due, in order of time. One timer for all.
class Schedule {
  constructor() { this.heap = []; this.serial = 0; this.timer = null; this.due = Infinity; }
  at(time, run) {
    const h = this.heap, e = { time, n: this.serial++, run };
    let i = h.push(e) - 1;
    while (i > 0) { const p = (i - 1) >> 1; if (!this.before(h[i], h[p])) break; [h[i], h[p]] = [h[p], h[i]]; i = p; }
    this.arm();
  }
  before(a, b) { return a.time < b.time || (a.time === b.time && a.n < b.n); }
  pop() {
    const h = this.heap, top = h[0], last = h.pop();
    if (h.length) {
      h[0] = last;
      for (let i = 0; ;) {
        let c = 2 * i + 1; if (c >= h.length) break;
        if (c + 1 < h.length && this.before(h[c + 1], h[c])) c++;
        if (!this.before(h[c], h[i])) break;
        [h[i], h[c]] = [h[c], h[i]]; i = c;
      }
    }
    return top;
  }
  arm() {
    if (!this.heap.length || this.heap[0].time >= this.due) return;
    clearTimeout(this.timer);
    this.due = this.heap[0].time;
    this.timer = setTimeout(() => this.run(), Math.max(0, Math.ceil(this.due - clock())));
  }
  run() {
    this.due = Infinity;
    while (this.heap.length && this.heap[0].time <= clock() + 0.2) { const e = this.pop(); e.run(e.time); }
    this.arm();
  }
  clear() { clearTimeout(this.timer); this.heap = []; }
}

/// One direction of the link.
class Direction {
  constructor(schedule, kbits, delay, buffer) {
    Object.assign(this, { schedule, rate: kbits / 8, delay, buffer });  // bytes a millisecond
    this.waiting = []; this.queued = 0; this.free = 0; this.wire = 0; this.other = null;
  }
  /// `flow`: one connection's bytes this way, with its window.
  flow(deliver) { return { items: [], bytes: 0, window: INITIAL_WINDOW, flying: 0, turn: false, unacked: 0, deliver }; }
  /// The connection is gone: what had not left yet never does.
  forget(flow) { flow.items = []; flow.bytes = 0; }
  /// `size` bytes that count as sent; `data` is what the other side gets of them, `done` runs then.
  send(flow, size, data, done) {
    flow.items.push({ size, data, done }); flow.bytes += size;
    if (!flow.turn) { flow.turn = true; this.waiting.push(flow); }
    this.pump();
  }
  pump() {
    let idle = 0;
    while (this.waiting.length && idle < this.waiting.length && this.queued < this.buffer) {
      const flow = this.waiting.shift(), item = flow.items[0];
      if (!item) { flow.turn = false; continue; }
      const size = Math.min(item.size, PACKET);
      if (flow.flying && flow.flying + size > flow.window) { this.waiting.push(flow); idle++; continue; }
      idle = 0;
      let data = null;
      if (item.data) { data = item.data.subarray(0, size); item.data = item.data.subarray(size); }
      item.size -= size; flow.bytes -= size;
      const done = item.size === 0 ? item.done : null;
      if (item.size === 0) flow.items.shift();
      if (flow.items.length) this.waiting.push(flow); else flow.turn = false;
      this.packet(flow, size, data, done);
    }
  }
  packet(flow, size, data, done) {
    const now = clock(), wire = size + HEADERS;
    this.queued += wire; this.wire += wire; flow.flying += size;
    this.free = Math.max(now, this.free) + wire / this.rate;
    this.schedule.at(this.free, () => { this.queued -= wire; this.pump(); });
    this.schedule.at(this.free + this.delay, (time) => {
      flow.deliver(data, size, time);
      if (done) done(time);
      if (++flow.unacked % 2 === 0) this.other.acknowledge();
      this.schedule.at(time + this.delay, () => {
        flow.flying -= size; flow.window = Math.min(flow.window + size, LARGEST_WINDOW); this.pump();
      });
    });
  }
  /// The room an acknowledgement takes. It delays what comes after it and is not waited for.
  acknowledge() { this.wire += HEADERS; this.free = Math.max(clock(), this.free) + HEADERS / this.rate; }
}

/// Finds the messages in one direction of a WebSocket, by the position of their last byte.
class Messages {
  constructor(found) { this.found = found; this.at = 0; this.rest = Buffer.alloc(0); this.http = true; this.parts = []; this.wire = 0; }
  take(chunk, time) {
    this.rest = this.rest.length ? Buffer.concat([this.rest, chunk]) : chunk;
    if (this.http) {
      const end = this.rest.indexOf('\r\n\r\n');
      if (end < 0) return;
      const head = this.rest.subarray(0, end).toString('latin1');
      this.at += end + 4; this.rest = this.rest.subarray(end + 4); this.http = false;
      this.found({ kind: 'http', line: head.split('\r\n')[0], bytes: end + 4, end: this.at, time });
    }
    for (;;) {
      const b = this.rest;
      if (b.length < 2) return;
      let n = b[1] & 127, o = 2;
      if (n === 126) { if (b.length < 4) return; n = b.readUInt16BE(2); o = 4; }
      else if (n === 127) { if (b.length < 10) return; n = Number(b.readBigUInt64BE(2)); o = 10; }
      const mask = b[1] & 128 ? b.subarray(o, o + 4) : null;
      if (mask) o += 4;
      if (b.length < o + n) return;
      const op = b[0] & 15, last = (b[0] & 128) !== 0;
      let body = Buffer.from(b.subarray(o, o + n));
      if (mask) for (let i = 0; i < n; i++) body[i] ^= mask[i & 3];
      this.at += o + n; this.rest = b.subarray(o + n);
      if (op >= 8) { this.found({ kind: { 8: 'close', 9: 'ping', 10: 'pong' }[op], bytes: o + n, end: this.at, time }); continue; }
      if (op) { this.op = op; this.packed = (b[0] & 64) !== 0; }
      this.parts.push(body); this.wire += o + n;
      if (!last) continue;
      body = Buffer.concat(this.parts); const bytes = this.wire; this.parts = []; this.wire = 0;
      if (this.packed) try { body = zlib.inflateRawSync(Buffer.concat([body, Buffer.from([0, 0, 255, 255])]), { finishFlush: zlib.constants.Z_SYNC_FLUSH }); } catch { body = null; }
      this.found({ kind: this.op === 1 ? 'text' : 'data', body, bytes, plain: body?.length, end: this.at, time });
    }
  }
}

/// Walks the records of a Ghostty snapshot at the start of a terminal's stream.
class Snapshot {
  constructor() { this.at = 0; this.next = 10; this.head = Buffer.alloc(0); this.over = false; }
  /// Returns `ready` and `finish` with the snapshot's length up to each, when this chunk ends them.
  take(chunk) {
    const out = {};
    for (let i = 0; i < chunk.length && !this.over;) {
      const pos = this.at + i;
      if (pos < this.next) { i += Math.min(this.next - pos, chunk.length - i); if (this.at + i < this.next) break; if (this.mark) { out[this.mark] = this.next; this.over = this.mark === 'finish'; this.mark = null; } continue; }
      const need = 10 - this.head.length, got = chunk.subarray(i, i + need);
      this.head = Buffer.concat([this.head, got]); i += got.length;
      this.next = this.at + i;
      if (this.head.length < 10) break;
      const tag = this.head.readUInt16LE(0), length = this.head.readUInt32LE(2);
      this.head = Buffer.alloc(0); this.next = this.at + i + length;
      this.mark = tag === 5 ? 'ready' : tag === 6 ? 'finish' : null;
      if (!length && this.mark) { out[this.mark] = this.next; this.over = this.mark === 'finish'; this.mark = null; }
    }
    this.at += chunk.length;
    return out;
  }
}

/// Starts the proxy. `to`: a path or a port. Returns { port, events, profile(name), close() }.
export async function startProxy({ to, listen = 0, profile = '3g', tls: mode = 'charge', key, cert, log, deflate = true }) {
  const events = [], file = log ? fs.openSync(log, 'a') : null;
  const say = (ev) => { events.push(ev); if (file !== null) fs.writeSync(file, JSON.stringify(ev) + '\n'); };
  const schedule = new Schedule();
  const p = PROFILES[profile];
  if (p === undefined) throw new Error(`no profile ${profile}`);
  let up, down;
  if (p) {
    up = new Direction(schedule, p.up, p.delay, p.buffer); down = new Direction(schedule, p.down, p.delay, p.buffer);
    up.other = down; down.other = up;
  }
  const target = typeof to === 'string' ? { path: to } : { host: '127.0.0.1', port: to };
  // Real TLS ends in here, behind the link; the shaped side then carries its records untouched.
  let inner = null;
  const sockets = new Set();
  const keep = (s) => { sockets.add(s); s.on('close', () => sockets.delete(s)); s.on('error', () => {}); s.setNoDelay?.(true); return s; };
  if (mode === 'real') {
    const server = tls.createServer({ key: fs.readFileSync(key), cert: fs.readFileSync(cert), minVersion: 'TLSv1.3', ALPNProtocols: ['http/1.1'] }, (s) => {
      keep(s); const t = keep(net.connect(target));
      if (deflate) s.pipe(t); else s.once('data', (c) => { t.write(withoutOffer(c)); s.pipe(t); });
      t.pipe(s); s.on('close', () => t.destroy()); t.on('close', () => s.destroy());
    });
    server.on('tlsClientError', (e) => say({ ev: 'tls-error', t: clock(), code: e.code }));
    await new Promise((r) => server.listen(0, '127.0.0.1', r));
    inner = server;
  }
  let serial = 0;
  const server = net.createServer({ allowHalfOpen: true }, (client) => {
    const id = ++serial, t0 = clock();
    keep(client);
    say({ ev: 'open', id, t: t0 });
    let asked = deflate || mode === 'real';
    /// A client's first bytes are its whole request: nothing sends more before the answer.
    const request = (way, c) => { if (way === 'down' || asked) return c; asked = true; return withoutOffer(c); };
    const remote = keep(net.connect({ ...(inner ? { host: '127.0.0.1', port: inner.address().port } : target), allowHalfOpen: true }));
    const bytes = { up: 0, down: 0 }, first = {}, calls = new Map(), late = { up: [], down: [] };
    let path = null, answered = false, stream = null, streamed = 0, closed = false;
    const over = (why) => {
      if (closed) return; closed = true;
      say({ ev: 'close', id, t: clock(), path, up: bytes.up, down: bytes.down, why });
    };
    const arrived = (way, size, time) => {
      if (!first[way]) { first[way] = true; say({ ev: 'first', id, way, t: time }); }
      bytes[way] += size;
      const l = late[way];
      while (l.length && l[0].end <= bytes[way]) { const { end, ...m } = l.shift(); say({ ev: 'message', id, path, way, ...m, t: time }); }
    };
    // A message is named as it enters the link and logged when its last byte has arrived.
    const messages = (way) => new Messages((m) => {
      const e = { end: m.end, kind: m.kind, bytes: m.bytes, sent: m.time };
      if (m.plain !== undefined && m.plain !== m.bytes) e.plain = m.plain;
      if (m.kind === 'http') { if (way === 'up') path = m.line.split(' ')[1]; else e.status = Number(m.line.split(' ')[1]); }
      if (m.kind === 'text' && m.body) {
        let j = {}; try { j = JSON.parse(m.body); } catch {}
        e.type = j.type;
        if (j.type === 'request') { calls.set(j.id, j.method); e.method = j.method; e.call = j.id; }
        if (j.type === 'response') { e.method = calls.get(j.id); e.call = j.id; if (j.error) e.error = j.error.code; calls.delete(j.id); }
        if (j.type === 'event') e.method = j.payload?.type;
      }
      if (m.kind === 'data' && path === '/api/data' && m.body) {
        if (way === 'up') e.type = m.body[0] === 1 ? 'hello' : 'resume';
        else if (!answered) { answered = true; e.type = m.body[0] === 0x81 ? 'welcome' : 'reject'; stream = resumed ? null : new Snapshot(); }
        else { streamed += m.body.length; e.total = streamed; if (stream) Object.assign(e, stream.take(m.body)); }
        if (e.type === 'resume') resumed = true;
      }
      late[way].push(e);
    });
    let resumed = false;
    const watch = mode === 'real' ? null : { up: messages('up'), down: messages('down') };
    const side = (way, from, onto, dir) => {
      if (!dir) {
        from.on('data', (c) => { c = request(way, c); watch?.[way].take(c, clock()); arrived(way, c.length, clock()); if (!onto.write(c)) { from.pause(); onto.once('drain', () => from.resume()); } });
        from.on('end', () => onto.end());
        return { release() {} };
      }
      const flow = dir.flow((data, size, time) => { if (!data) return; arrived(way, size, time); if (!onto.destroyed) onto.write(data); if (from.isPaused() && open && flow.bytes < 65536) from.resume(); });
      let open = way === 'down';
      const held = [];
      const put = (c) => { watch?.[way].take(c, clock()); dir.send(flow, c.length, c); if (flow.bytes >= 65536) from.pause(); };
      from.on('data', (c) => { c = request(way, c); if (open) put(c); else held.push(c); });
      const end = () => dir.send(flow, 1, null, () => { if (!onto.destroyed) onto.end(); });
      let ended = false;
      from.on('end', () => { if (open) end(); else ended = true; });
      return { flow, release() { open = true; for (const c of held.splice(0)) put(c); if (ended) end(); } };
    };
    const a = side('up', client, remote, up), b = side('down', remote, client, down);
    if (p) {
      // SYN, SYN-ACK, then TLS's flights when they are only charged.
      const flights = [[up, a, 1], [down, b, 1]];
      if (mode === 'charge') flights.push([up, a, 517], [down, b, 2900], [up, a, 80]);
      const next = (i) => {
        if (client.destroyed) return;
        // The Finished goes with the first request: nobody waits for it.
        if (i === flights.length || i === 4) { if (i === 4) flights[4][0].send(flights[4][1].flow, flights[4][2], null); say({ ev: 'ready', id, t: clock() }); a.release(); return; }
        flights[i][0].send(flights[i][1].flow, flights[i][2], null, () => next(i + 1));
      };
      next(0);
    }
    const drop = (s, why) => s.on('close', () => { over(why); if (p) { if (s === client) up.forget(a.flow); else down.forget(b.flow); } const o = s === client ? remote : client; if (p) schedule.at(clock() + p.delay, () => o.destroy()); else o.destroy(); });
    client.on('error', () => client.destroy()); remote.on('error', () => remote.destroy());
    drop(client, 'client'); drop(remote, 'server');
  });
  await new Promise((r, no) => { server.on('error', no); server.listen(listen, '127.0.0.1', r); });
  return {
    port: server.address().port, events, say,
    wire: () => ({ up: up?.wire ?? 0, down: down?.wire ?? 0 }),
    async close() { server.close(); inner?.close(); for (const s of sockets) s.destroy(); schedule.clear(); if (file !== null) fs.closeSync(file); },
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const o = {}; for (let i = 2; i < process.argv.length; i += 2) o[process.argv[i].replace(/^--/, '')] = process.argv[i + 1];
  if (!o.to) { console.error('usage: proxy.mjs --to unix:/path|<port> [--listen port] [--profile 3g|none] [--tls charge|real|off] [--key f --cert f] [--log f]'); process.exit(2); }
  const proxy = await startProxy({ ...o, deflate: o.deflate !== 'no', to: o.to.startsWith('unix:') ? o.to.slice(5) : Number(o.to), listen: Number(o.listen ?? 0) });
  console.log(proxy.port);
  for (const s of ['SIGINT', 'SIGTERM']) process.on(s, async () => { await proxy.close(); process.exit(0); });
}

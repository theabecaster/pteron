// An isolated Rex server with invented content for the link benchmark.
//   node server.mjs start <folder> [<content folder>]   starts it, fills it and prints its socket
//   node server.mjs content <folder>                    makes the content only, for another Mac
//   node server.mjs facts <folder> <out>                saves what this server says of itself: its API
//                                                       page, and its welcome to revision 31 and to its own
//   node server.mjs stop  <folder>   stops it and deletes the folder
// It listens on a Unix socket in <folder> only, with its own state, an empty configuration and an
// environment without REX_*: no Beacon, Rex app or default server knows of it, and every command
// here names its address. Its programs are `cat` and `zsh -f`, which read none of the user's files.
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const REX = [process.env.REX_BIN, `${os.homedir()}/.local/bin/rex`,
  `${os.homedir()}/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex`].find((p) => p && fs.existsSync(p));
/// The server's release, as it says it.
export const version = () => execFileSync(REX, ['version'], { encoding: 'utf8' }).split('\n')[0];
/// One session with six long tabs beside its first: what loading them costs, in memory and to a key.
export const long = (kind) => [['zz-link-a', [['shell'], ...Array.from({ length: 6 }, () => [kind])]]];
/// Three sessions, eight tabs, ten panes. The kinds: `shell` is empty, the others end in a shell too, but `alternate`.
/// LINK_LAYOUT=long: `long` in its place.
export const LAYOUT = process.env.LINK_LAYOUT === 'long' ? long('colour') : [
  ['zz-link-a', [['shell'], ['plain'], ['colour']]],
  ['zz-link-b', [['alternate'], ['shell', 'shell'], ['shell']]],
  ['zz-link-c', [['shell', 'plain'], ['shell']]],
];
/// The same with a pane of a fault run in the coloured one's place: `story` is the coloured history with
/// recorder.mjs behind it, `busy` that with a program that writes all the time, `typed` the program alone.
export const withRecorder = (kind) => LAYOUT.map(([label, tabs]) => [label, tabs.map((t) => t.map((k) => (k === 'colour' ? kind : k)))]);
/// Where the program in that pane writes down what it got.
export const paneLog = (folder) => `${path.resolve(folder)}/pane.log`;
const clean = (folder) => ({ HOME: `${folder}/home`, PATH: '/usr/bin:/bin:/usr/sbin:/sbin', USER: os.userInfo().username, LOGNAME: os.userInfo().username, SHELL: '/bin/zsh', LANG: 'en_US.UTF-8', TMPDIR: `${folder}/tmp` });
/// Where the user's own server listens. Nothing here may ever name it.
const DEFAULTS = [`${os.homedir()}/Library/Application Support/rex/server.sock`, process.env.REX_SERVER?.replace(/^unix:\/\//, '')].filter(Boolean).map((p) => decodeURIComponent(p));
const own = (folder) => {
  const socket = path.resolve(folder, 'rex.sock'), real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
  if (DEFAULTS.some((d) => real(d) === real(socket) || path.dirname(real(d)) === real(path.dirname(socket)))) throw new Error('that is the default Rex server\'s place: refused');
  return socket;
};
export const rex = (folder, ...args) => {
  const socket = own(folder);
  return execFileSync(REX, ['-S', `unix://${socket}`, '--autostart=false', ...args], { env: clean(folder), encoding: 'utf8' });
};

const KINDS = [['plain', 10000], ['colour', 10000], ['alternate', 3000]];
export function content(folder) {
  for (const [kind, rows] of KINDS) fs.writeFileSync(`${folder}/${kind}.txt`, execFileSync(process.execPath, [`${here}/content.mjs`, kind, String(rows)], { maxBuffer: 1 << 26 }));
}

/// Every session shows its first tab again, zz-link-a's last: the app opens the tab a session shows, and
/// a run before may have left another.
export function first(folder, layout = LAYOUT) {
  const all = JSON.parse(rex(folder, 'ls', '--json')), list = Array.isArray(all) ? all : all.sessions;
  for (const [label] of [...layout].reverse()) rex(folder, 'window', 'focus', '-s', list.find((s) => s.label === label).session_id, '1');
}

export async function start(folder, made, layout = LAYOUT) {
  folder = path.resolve(folder);
  const socket = own(folder);
  if (Buffer.byteLength(socket) > 100) throw new Error('the folder\'s path is too long for a socket');
  fs.mkdirSync(folder); for (const d of ['home', 'tmp', 'state']) fs.mkdirSync(`${folder}/${d}`, { mode: 0o700 });
  fs.writeFileSync(`${folder}/init.lua`, '');
  const out = fs.openSync(`${folder}/server.log`, 'a');
  const child = spawn(REX, ['server', 'run', '--listen', `unix://${socket}`, '--state-dir', `${folder}/state`, '--config', `${folder}/init.lua`, '--restore=false'],
    { env: clean(folder), cwd: folder, detached: true, stdio: ['ignore', out, out] });
  fs.writeFileSync(`${folder}/pid`, String(child.pid)); child.unref();
  for (let i = 0; !fs.existsSync(socket); i++) { if (i > 100) throw new Error('the server did not start: ' + fs.readFileSync(`${folder}/server.log`)); await new Promise((r) => setTimeout(r, 100)); }
  if (made) for (const [kind] of KINDS) fs.copyFileSync(`${made}/${kind}.txt`, `${folder}/${kind}.txt`); else content(folder);
  const recorder = `exec ${process.execPath} ${here}/recorder.mjs ${paneLog(folder)}`;
  const program = (kind) => ['--shell=none', '--', '/bin/sh', '-c', {
    typed: recorder, story: `cat ${folder}/colour.txt; ${recorder}`, busy: `cat ${folder}/colour.txt; ${recorder} busy`,
    shell: `PS1='%% ' exec /bin/zsh -f`,
    alternate: `cat ${folder}/alternate.txt; exec sleep 1000000`,
  }[kind] ?? `cat ${folder}/${kind}.txt; PS1='%% ' exec /bin/zsh -f`];
  for (const [label, tabs] of layout) {
    let session = null;
    for (const [i, panes] of tabs.entries()) {
      const name = `${panes.join('-')}-${i}`;
      if (!session) session = JSON.parse(rex(folder, 'new', label, '--window', name, '--cwd', folder, '--json', ...program(panes[0]))).session_id;
      else rex(folder, 'window', 'new', '-s', session, name, '--cwd', folder, ...program(panes[0]));
      for (const kind of panes.slice(1)) rex(folder, 'run', '-s', session, '--split=right', '--cwd', folder, ...program(kind));
    }
  }
  first(folder, layout);
  await new Promise((r) => setTimeout(r, 2000));
  return socket;
}

export async function facts(folder, out) {
  const ask = (headers, path) => new Promise((done, no) => {
    const q = http.request({ socketPath: own(folder), path, headers: { Host: 'localhost', ...headers } });
    q.on('error', no); q.on('response', (r) => { let b = ''; r.setEncoding('utf8'); r.on('data', (x) => { b += x; }); r.on('end', () => done({ status: r.statusCode, body: b })); });
    q.on('upgrade', (r, socket) => done({ r, socket })); q.end();
  });
  const page = await ask({}, '/llms.txt');
  if (page.status !== 200) throw new Error(`llms.txt: ${page.status}`);
  fs.writeFileSync(`${out}/llms.txt`, page.body);
  // One text frame each way is all a hello needs: masked up, plain down (no extension is asked for).
  const welcome = async (revision) => {
    const { r, socket } = await ask({ Connection: 'Upgrade', Upgrade: 'websocket', 'Sec-WebSocket-Version': '13', 'Sec-WebSocket-Key': 'AAAAAAAAAAAAAAAAAAAAAA==', 'Sec-WebSocket-Protocol': 'rex.control.v1' }, '/api/control');
    const body = Buffer.from(JSON.stringify({ type: 'hello', api_revision: revision, client: { kind: 'other', name: 'link-bench' } }));
    socket.write(Buffer.concat([Buffer.from([0x81, 0x80 | body.length, 0, 0, 0, 0]), body]));
    const b = await new Promise((done, no) => { let all = Buffer.alloc(0); setTimeout(() => no(new Error('no welcome')), 5000).unref(); socket.on('data', (x) => { all = Buffer.concat([all, x]); const n = all[1] === 126 ? all.readUInt16BE(2) + 4 : all[1] + 2; if (all.length >= n) done(all.subarray(all[1] === 126 ? 4 : 2, n)); }); });
    socket.destroy();
    const m = JSON.parse(b); if (m.client?.reconnect_token) m.client.reconnect_token = '(left out)';
    return { headers: r.headers, welcome: m };
  };
  const old = await welcome(31), now = await welcome(old.welcome.api_server_revision ?? 31);
  fs.writeFileSync(`${out}/welcome.json`, JSON.stringify({ hello31: old, helloNewest: now }, null, 1));
}

export async function stop(folder) {
  folder = path.resolve(folder); own(folder);
  const pid = Number(fs.readFileSync(`${folder}/pid`, 'utf8'));
  const command = (() => { try { return execFileSync('/bin/ps', ['-o', 'command=', '-p', String(pid)], { encoding: 'utf8' }); } catch { return ''; } })();
  // Only the server this folder started, by its own address.
  if (command.includes(`unix://${folder}/rex.sock`)) {
    process.kill(pid, 'SIGTERM');
    for (let i = 0; i < 100; i++) { try { process.kill(pid, 0); } catch { break; } await new Promise((r) => setTimeout(r, 100)); }
  }
  fs.rmSync(folder, { recursive: true, force: true });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const [what, folder, made] = process.argv.slice(2);
  if (what === 'start' && folder) console.log(await start(folder, made));
  else if (what === 'content' && folder) { fs.mkdirSync(folder, { recursive: true }); content(folder); }
  else if (what === 'facts' && folder && made) await facts(folder, made);
  else if (what === 'stop' && folder) await stop(folder);
  else { console.error('usage: server.mjs start|stop|content|facts <folder>'); process.exit(2); }
}

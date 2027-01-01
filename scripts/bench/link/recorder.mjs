// The program in the pane of a fault run (run.mjs): it echoes what it is sent and writes down exactly
// what came and when, so that what is lost or doubled is counted here and not on a screen.
//
//   node recorder.mjs <log file> [busy]
//
// One JSON object a line, times in epoch milliseconds: {"pid"}, {"t","got"} for what was read, {"t","wrote"}
// for what it wrote without being asked. `busy`: a line redrawn ten times a second, as a working agent's.
// SIGUSR2: it asks a question, as an agent does that wants a permission.
import fs from 'node:fs';
import { StringDecoder } from 'node:string_decoder';
const [file, busy] = process.argv.slice(2), log = fs.openSync(file, 'a'), text = new StringDecoder('utf8');
const note = (o) => fs.writeSync(log, JSON.stringify(o) + '\n');
const write = (s, name) => { note({ t: Date.now(), wrote: name }); process.stdout.write(s); };
process.stdin.setRawMode(true);
process.stdin.on('data', (d) => { const got = text.write(d); if (got) { note({ t: Date.now(), got }); process.stdout.write(got.replaceAll('\r', '\r\n')); } });
process.on('SIGUSR2', () => write('\r\nQuestion: go on? ', 'question'));
if (busy) { let n = 0; setInterval(() => write(`\r\x1b[2K* Thinking ${++n} `, 'line'), 100); }
note({ pid: process.pid });

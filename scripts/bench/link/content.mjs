// Terminal content for the link benchmark: `node content.mjs plain|colour|alternate <rows> > file`.
// The text is this public repository's own at one fixed commit, so that it compresses as real text
// does (invented words from a short list went to a thirteenth) and is the same on every branch.
// No session text. Needs the repository; server.mjs takes the files made here to another Mac.
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const COMMIT = 'f0cc845e';
const [kind, rows = '10000'] = process.argv.slice(2), n = Number(rows), ESC = '\x1b';
const show = (file) => execFileSync('git', ['show', `${COMMIT}:${file}`], { cwd: path.dirname(fileURLToPath(import.meta.url)), encoding: 'utf8', maxBuffer: 1 << 26 });
let seed = 7;
const rnd = (k) => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return (seed >> 8) % k; };
/// Endless words of the documents, and endless lines of the sources.
const prose = ['terminal', 'architecture', 'notifications', 'glance'].map((d) => show(`docs/${d}.md`)).join(' ').replace(/[^\x20-\x7e]+/g, ' ').split(/\s+/).filter(Boolean);
const code = ['State/ServerConnection.swift', 'State/AppModel.swift', 'Features/Terminal/TerminalHost.swift'].flatMap((f) => show(`Pteron/${f}`).split('\n')).filter((l) => l.trim() && /^[\x20-\x7e]*$/.test(l));
let w = 0, c = 0;
const words = (k) => Array.from({ length: k }, () => prose[w++ % prose.length]).join(' ');
const line = () => code[c++ % code.length];
const rgb = (r, g, b) => `${ESC}[38;2;${r};${g};${b}m`, back = (r, g, b) => `${ESC}[48;2;${r};${g};${b}m`;
const out = [];
if (kind === 'plain') {
  for (let i = 1; i <= n; i++) out.push(`${String(i).padStart(5)}  ${words(12)}`.slice(0, 76));
} else if (kind === 'colour') {
  // As a coding agent's transcript: a said line, a tool's head, its dim output, a diff.
  while (out.length < n) {
    const said = words(20 + rnd(30)).match(/.{1,72}(\s|$)/g);
    said.forEach((l, i) => out.push(i ? `  ${l.trim()}` : `${rgb(215, 119, 87)}●${ESC}[39m ${l.trim()}`));
    out.push('', `${rgb(78, 186, 101)}●${ESC}[39m ${ESC}[1mUpdate${ESC}[22m(src/part${rnd(90)}/file${rnd(900)}.swift)`);
    out.push(`  ${ESC}[2m⎿  Changed ${1 + rnd(30)} lines in ${1 + rnd(4)} places${ESC}[22m`);
    const from = 1 + rnd(800);
    for (let i = 0, k = 6 + rnd(14); i < k; i++) {
      const t = rnd(4), text = line().padEnd(62).slice(0, 62);
      const num = String(from + i).padStart(6);
      out.push(t === 0 ? `${back(34, 92, 43)}${rgb(248, 248, 242)}${num} +${rgb(102, 217, 239)}${text.slice(0, 4)}${rgb(248, 248, 242)}${text.slice(4)}${ESC}[0m`
        : t === 1 ? `${back(122, 41, 54)}${rgb(248, 248, 242)}${num} -${rgb(102, 217, 239)}${text.slice(0, 4)}${rgb(248, 248, 242)}${text.slice(4)}${ESC}[0m`
          : `${ESC}[2m${num}${ESC}[22m  ${rgb(102, 217, 239)}${text.slice(0, 4)}${ESC}[39m${text.slice(4).trimEnd()}`);
    }
    out.push('');
  }
  out.length = n;
} else if (kind === 'alternate') {
  // A few thousand plain lines behind it, then a full-screen program's screen, 24 rows.
  for (let i = 1; i <= n; i++) out.push(`${String(i).padStart(5)}  ${words(12)}`.slice(0, 76));
  let s = `${ESC}[?1049h${ESC}[?25l${ESC}[H${ESC}[7m  PID COMMAND          %CPU  MEM   TIME      ${ESC}[27m`;
  for (let r = 2; r <= 23; r++) s += `${ESC}[${r};1H${rgb(90 + r * 5, 180, 120)}${String(1000 + rnd(9000))}${ESC}[39m ${prose[r * 7].slice(0, 16).padEnd(16)} ${(rnd(999) / 10).toFixed(1).padStart(5)} ${String(rnd(900)).padStart(4)}M  ${rnd(60)}:${String(rnd(60)).padStart(2, '0')}`;
  out.push(s);
} else { console.error('usage: content.mjs plain|colour|alternate <rows>'); process.exit(2); }
// Nothing after the full-screen program's last cell.
process.stdout.write(out.join('\n') + (kind === 'alternate' ? '' : '\n'));

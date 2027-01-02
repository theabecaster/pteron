// What the link benchmark's tables say of a list of runs.
export const median = (v) => { const s = [...v].sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
/// The groups a moment falls into when it has more than one usual value: `tabs` comes at about 1,390
/// or 1,680 ms on 3g, by which answer is first. Split where two neighbours are 150 ms or more apart.
export const clusters = (v) => { const s = [...v].sort((x, y) => x - y), g = [[s[0]]]; for (const x of s.slice(1)) { if (x - g.at(-1).at(-1) >= 150) g.push([]); g.at(-1).push(x); } return g; };
/// `1390 ×2, 1680 ×5`, or nothing for one group.
export const groupsText = (v) => { const g = v.length ? clusters(v) : []; return g.length > 1 ? g.map((c) => `${Math.round(median(c))} ×${c.length}`).join(', ') : ''; };
/// Where an app result's times begin: the process's start for a launch, else what the scenario did.
export const appStart = (r) => (/app-(first|saved|keys)/.test(r.scenario) && r.app.findLast((m) => m.m === 'process')?.t) || r.asked;
/// The marks that end in the pane they are of.
const OF_A_PANE = ['mount', 'frame', 'ready', 'picture', 'restored', 'seen', 'current', 'shown'];
/// The first of each mark in one of app.mjs's results, from its start; of a pane's, those of the one the scenario is about:
/// others load and come up beside it.
/// The saved text's mark names its state, a pane's mount its kind.
export function appMoments(r) {
  if (r.error) return {};
  const begin = appStart(r), o = {};
  for (const m of r.app) if (m.t >= begin && m.m !== 'process' && !(r.block && OF_A_PANE.includes(m.m) && m.d.split(' ').at(-1) !== r.block)) { const n = ['saved', 'mount'].includes(m.m) ? `${m.m} ${m.d.split(' ')[0]}` : m.m; o[n] ??= m.t - begin; }
  // What the user can read that is not from before: a frame of the live screen that was on the display. The early picture
  // has its own number (`picture`), and the tab's saved text (`saved on`) is older than the scenario.
  const now = [o.seen, o.shown].filter(Number.isFinite); if (now.length) o['CURRENT SCREEN SEEN'] = Math.min(...now);
  // A launch: the live screen on the display with nothing over it, neither the splash nor the tab's saved text. Not
  // known where nobody was told of it: `current` comes before the display has it, by how much nothing says.
  if (Number.isFinite(o.opened) && Number.isFinite(o.shown)) o['LIVE SCREEN IN FULL VIEW'] = Math.max(o.opened, o.shown, o['saved off'] ?? 0);
  if (r.memory) o['memory, MB'] = r.memory;
  const keys = (r.echo?.keys ?? []).filter((k) => Number.isFinite(k.firstVisibleMs));
  for (const [n, some] of [['key to screen, fence up', keys.filter((k) => k.fenced)], ['key to screen', keys.filter((k) => !k.fenced)]]) if (some.length) o[n] = median(some.map((k) => k.firstVisibleMs));
  return o;
}

/// A fault run's numbers by name, and the least that counts as a difference of those that are no times.
export const FAULT = [['live', 'live screen'], ['echo', 'first echo'], ['opens', 'launch to typing'], ['key', 'a key to its echo, afterwards'], ['others', 'other panes live'], ['unseen', 'longest a letter was in the program unseen'], ['againKB', 'KB loaded again'],
  ['untold', 'letters lost without a notice'], ['told', 'letters lost with a notice'], ['doubled', 'letters that arrived twice'], ['blindReturn', 'Returns to a question not seen'], ['dials', 'connections opened']];
export const LEAST = { 'KB loaded again': 20, 'letters lost without a notice': 1, 'letters lost with a notice': 2, 'letters that arrived twice': 1, 'Returns to a question not seen': 1, 'connections opened': 1 };
/// What a fault run comes to, from the harness's report, the pane's own log and the proxy's connections. Times are in
/// milliseconds after the event; null is never, within the run.
export function measure(r) {
  // Typing never went, so the event never came either.
  if (r.error) return { opens: null };
  const { event, over, saw, return: pressed } = r.marks, since = (t) => (t == null ? null : t - event);
  const got = new Map(); for (const l of r.log) for (const c of l.got ?? '') { if (!got.has(c)) got.set(c, []); got.get(c).push(l.t); }
  const question = r.log.find((l) => l.wrote === 'question')?.t;
  const keys = r.keys.map(([text, typed, shown, echoed]) => ({ text, typed, echoed, shown: shown || null, arrived: got.get(text) ?? [] }));
  const letters = keys.filter((k) => k.text !== '\r');
  // Typing goes again with the first of so many letters in a row that showed: one alone may come before the end of a connection is felt.
  const typed = letters.filter((k) => k.typed >= event), row = r.pane.includes('+type') ? 10 : 5;
  const came = typed.find((k, i) => i + row <= typed.length && typed.slice(i, i + row).every((x) => x.echoed))?.shown ?? null;
  // Letters that didn't arrive, in rows: a row is told when a notice came before the next letter that did arrive, and not before its
  // first letter, or not before the fence that was up then: RexKit tells once for each fence and drops what follows.
  let told = 0, untold = 0;
  for (let i = 0; i < keys.length; i++) {
    if (keys[i].arrived.length) continue;
    let j = i; while (j < keys.length && !keys[j].arrived.length) j++;
    const end = keys[j]?.arrived[0] ?? over;
    const fence = r.fences[0].findLast(([t]) => t <= keys[i].typed), from = fence?.[1] ? fence[0] - 50 : keys[i].typed;
    if (r.notices.some(([t]) => t >= from && t <= end)) told += j - i; else untold += j - i;
    i = j;
  }
  /// When a pane's fence was down for good, or null. Undefined: it never went up.
  const settled = (fences, until) => { const f = fences.filter(([t]) => t >= event && t <= until); return f.length ? (f.at(-1)[1] ? null : f.at(-1)[0]) : undefined; };
  const others = r.fences.slice(1).map((f) => settled(f, over)).filter((t) => t !== undefined);
  const again = r.sockets.filter((s) => s.t > event), unseen = letters.filter((k) => k.arrived.length).map((k) => (k.shown ?? over) - k.arrived[0]);
  const after = letters.filter((k) => came && k.echoed && k.typed >= came);
  const out = {
    // The fence is down and what is typed shows, and goes on to. Where it never went up, the first echo is the only proof.
    live: came && since(settled(r.fences[0], came) ?? came), echo: since(came),
    againKB: again.filter((s) => s.path === '/api/data').reduce((n, s) => n + s.down, 0) / 1000,
    untold, told, doubled: keys.reduce((n, k) => n + Math.max(0, k.arrived.length - 1), 0),
    // The longest time a letter was in the program and not on the phone.
    unseen: Math.max(0, ...unseen), dials: again.length, typed: keys.length,
    // Afterwards, a key to its echo.
    key: after.length ? median(after.map((k) => k.shown - k.typed)) : undefined,
  };
  // How long the launch took until typing went, where the event came after that. With `calm` at rest nothing is to come back.
  if (r.marks.typing) out.opens = r.marks.typing - r.marks.start;
  if (r.pane.startsWith('calm@rest')) { delete out.live; delete out.echo; }
  if (r.fences.length > 1) out.others = others.length ? (others.includes(null) ? null : since(Math.max(...others))) : 0;
  // A Return that reached the program after its question, pressed before the phone showed it.
  if (pressed) out.blindReturn = question && got.get('\r')?.some((t) => t > question) && !(saw && saw < pressed) ? 1 : 0;
  return out;
}

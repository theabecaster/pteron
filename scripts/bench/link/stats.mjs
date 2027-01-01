// What the link benchmark's tables say of a list of runs.
export const median = (v) => { const s = [...v].sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
/// The groups a moment falls into when it has more than one usual value: `tabs` comes at about 1,390
/// or 1,680 ms on 3g, by which answer is first. Split where two neighbours are 150 ms or more apart.
export const clusters = (v) => { const s = [...v].sort((x, y) => x - y), g = [[s[0]]]; for (const x of s.slice(1)) { if (x - g.at(-1).at(-1) >= 150) g.push([]); g.at(-1).push(x); } return g; };
/// `1390 ×2, 1680 ×5`, or nothing for one group.
export const groupsText = (v) => { const g = v.length ? clusters(v) : []; return g.length > 1 ? g.map((c) => `${Math.round(median(c))} ×${c.length}`).join(', ') : ''; };
/// Where an app result's times begin: the process's start for a launch, else what the scenario did.
export const appStart = (r) => (/app-(first|saved|keys)/.test(r.scenario) && r.app.findLast((m) => m.m === 'process')?.t) || r.asked;
/// The first of each mark in one of app.mjs's results, from its start.
/// The saved text's mark names its state, a pane's mount its kind.
export function appMoments(r) {
  if (r.error) return {};
  const begin = appStart(r), o = {};
  for (const m of r.app) if (m.t >= begin && m.m !== 'process') { const n = ['saved', 'mount'].includes(m.m) ? `${m.m} ${m.d.split(' ')[0]}` : m.m; o[n] ??= m.t - begin; }
  // What the user can read that is not from before: the early picture, or the live screen under none.
  // The tab's saved text (`saved on`) is older than the scenario, so it doesn't count.
  const now = [o.picture, o.restored].filter(Number.isFinite); if (now.length) o['CURRENT SCREEN SEEN'] = Math.min(...now);
  const keys = (r.echo?.keys ?? []).filter((k) => Number.isFinite(k.firstVisibleMs));
  for (const [n, some] of [['key to screen, fence up', keys.filter((k) => k.fenced)], ['key to screen', keys.filter((k) => !k.fenced)]]) if (some.length) o[n] = median(some.map((k) => k.firstVisibleMs));
  return o;
}

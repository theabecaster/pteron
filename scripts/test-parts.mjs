#!/usr/bin/env node
// Splits the app's tests into parts for CI, and checks that a part ran all of its tests.
//
//   test-parts.mjs split <tests.json> <parts> <part>    prints the classes of one part, a line each
//   test-parts.mjs ran <tests.json> <parts> <part> <results.json>
//                                    exits 1 unless each test of that part ran, once, and no other did
//
// <tests.json> is xcodebuild's own list of the built tests (-enumerate-tests, flat style), so a new
// class is in a part without anyone naming it. Every part works its share out from the same list and
// gets the same answer. <results.json> is `xcresulttool get test-results tests`.
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

// Classes that take far longer than their number of tests says, in seconds on GitHub's runner. It
// only balances the parts: a class that is not here, or here and gone, still runs where it belongs.
const slow = {
  ServerEventsTests: 112, AlertEventsTests: 99, GoToModelTests: 85, LastAnswerShotsTests: 65, KeyBarRoomTests: 48,
  KeyboardFocusHostTests: 48, PreviewBrowserTests: 45, BrowserKeyboardTests: 42, FindHostTests: 36, ShareScreenTests: 35,
  RunActionModelTests: 30, GlanceRenderTests: 25, TapClickHostTests: 25, PaneParkTests: 21, SettingsTests: 21,
  ChangesModelTests: 17, CatchUpFitHostTests: 16, KeyBarSetupTests: 15, KeyboardHandoverHostTests: 15, PopoverRowsTests: 15,
  EchoRaceTests: 14, PortsShotsTests: 14, ProgramFocusHostTests: 14, ComposeTests: 13, GhosttyPerfTests: 13,
  NotificationReplyTests: 13, PanesServerTests: 13, KeyBarCommandTests: 12, PaneCoverTests: 12,
};
const secondsPerTest = 0.1;

/** What -only-testing takes for `Target/Class/test`: the class, or the test itself outside of one. */
export const classOf = id => id.split('/').slice(0, 2).join('/');

/** The identifiers of all tests in xcodebuild's list. */
export function listed(json) {
  if (json.errors?.length) throw new Error(`the list of tests has errors: ${JSON.stringify(json.errors)}`);
  const ids = (json.values ?? []).flatMap(plan => plan.enabledTests.map(t => t.identifier));
  if (!ids.length) throw new Error('the list of tests is empty');
  if (new Set(ids).size !== ids.length) throw new Error('a test is listed twice');
  return ids;
}

/** The classes of each part: the longest first, each to the part with the least to do. */
export function split(ids, parts, weights = slow) {
  if (!(Number.isInteger(parts) && parts > 0)) throw new Error('how many parts?');
  const count = new Map();
  for (const id of ids) count.set(classOf(id), (count.get(classOf(id)) ?? 0) + 1);
  const weight = c => weights[c.split('/')[1]] ?? count.get(c) * secondsPerTest;
  const all = [...count.keys()].sort((a, b) => weight(b) - weight(a) || (a < b ? -1 : 1));
  const out = Array.from({ length: parts }, () => ({ classes: [], seconds: 0 }));
  for (const c of all) {
    const least = out.reduce((a, b) => (b.seconds < a.seconds ? b : a));
    least.classes.push(c);
    least.seconds += weight(c);
  }
  // The rule this script is for, checked on its own answer: every class in one part.
  const placed = out.flatMap(p => p.classes);
  if (placed.length !== count.size || new Set(placed).size !== count.size) throw new Error('a test class is in no part, or in two');
  if (out.some(p => !p.classes.length)) throw new Error('a part has no tests');
  return out.map(p => p.classes.sort());
}

// The list says `test()` and the results `test()` or `test`, by the framework and its version.
const bare = id => id.replace(/\(\)$/, '');

/** The tests in the results, as `Class/test`. */
export function results(json) {
  const out = [];
  const walk = n => {
    if (n.nodeType === 'Test Case') out.push(bare(n.nodeIdentifier));
    else for (const c of n.children ?? []) walk(c);
  };
  for (const n of json.testNodes ?? []) walk(n);
  return out;
}

/** What is wrong with a part's results, a line each. */
export function faults(ids, classes, ran) {
  const mine = new Set(classes), counts = new Map(), out = [];
  for (const id of ran) counts.set(id, (counts.get(id) ?? 0) + 1);
  for (const id of ids.filter(id => mine.has(classOf(id)))) {
    const name = bare(id.slice(id.indexOf('/') + 1)), n = counts.get(name) ?? 0;
    if (n !== 1) out.push(n ? `ran ${n} times: ${name}` : `did not run: ${name}`);
    counts.delete(name);
  }
  for (const name of counts.keys()) out.push(`not of this part: ${name}`);
  return out;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [verb, list, parts, part, found] = process.argv.slice(2);
  const read = f => JSON.parse(readFileSync(f, 'utf8'));
  const ids = listed(read(list)), classes = split(ids, Number(parts))[Number(part) - 1];
  if (!classes) throw new Error(`no part ${part} of ${parts}`);
  if (verb === 'split') console.log(classes.join('\n'));
  else if (verb === 'ran') {
    const ran = results(read(found)), wrong = faults(ids, classes, ran);
    console.log(`part ${part} of ${parts}: ${ran.length} tests ran, of ${ids.length} in all`);
    for (const line of wrong) console.log(line);
    process.exit(wrong.length ? 1 : 0);
  } else throw new Error(`split or ran, not ${verb}`);
}

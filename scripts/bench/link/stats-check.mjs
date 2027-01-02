// Checks what stats.mjs reads from an app result's marks: `node stats-check.mjs` ends with 1 when one is off.
import { appMoments } from './stats.mjs';
const FULL = 'LIVE SCREEN IN FULL VIEW';
const launch = (...marks) => appMoments({ scenario: 'app-saved', block: 'b2', asked: 0, app: [['process', 0], ...marks].map(([m, t, d = '']) => ({ m, t, d })) });
let off = 0;
const check = (what, is, want) => { if (is !== want) { off = 1; console.log(`${what}: ${is}, not ${want}`); } };
check('seen after the splash', launch(['opened', 900], ['current', 1000, 'b2'], ['shown', 1020, 'b2'])[FULL], 1020);
check('seen under it', launch(['current', 500, 'b2'], ['shown', 520, 'b2'], ['opened', 900])[FULL], 900);
check('nobody told when it was seen', launch(['opened', 900], ['current', 1000, 'b2'])[FULL], undefined);
const two = launch(['mount', 300, 'cold b1'], ['current', 400, 'b1'], ['shown', 420, 'b1'], ['mount', 500, 'cold b2'], ['current', 950, 'b2'], ['opened', 900], ['shown', 990, 'b2']);
check('another pane first', two[FULL], 990);
check('the mount of the pane asked for', two['mount cold'], 500);
const split = launch(['seen', 300, 'b1'], ['picture', 400, 'b2'], ['restored', 690, 'b2'], ['seen', 700, 'b2'], ['current', 710, 'b2']);
check('the screen of another pane of the tab first, and a picture', split['CURRENT SCREEN SEEN'], 700);
check('restored, and nobody told when it was seen', launch(['restored', 690, 'b2'])['CURRENT SCREEN SEEN'], undefined);
check('a result from before panes were written down', appMoments({ scenario: 'app-saved', asked: 0, app: [{ m: 'current', t: 5, d: 'b1' }] }).current, 5);
if (!off) console.log('stats-check.mjs: passed');
process.exit(off);

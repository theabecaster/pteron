#!/usr/bin/env node
// The checks of test-parts.mjs: no simulator, no build.
import assert from 'node:assert/strict';
import { classOf, faults, listed, results, split } from './test-parts.mjs';

const list = names => ({ errors: [], values: [{ testPlan: 'P', disabledTests: [], enabledTests: names.map(identifier => ({ identifier })) }] });
const names = ['T/A/one', 'T/A/two()', 'T/B/one()', 'T/B/Inner/deep()', 'T/loose()', 'T/C/x(of:)', 'T/D/y'];
const ids = listed(list(names));

// A nested suite goes with the one around it, which -only-testing takes whole.
assert.equal(classOf('T/B/Inner/deep()'), 'T/B');
assert.equal(classOf('T/loose()'), 'T/loose()');

// Every class is in one part, whatever their number, and the answer doesn't hang on the list's order.
for (const n of [1, 2, 3, 5]) {
  const parts = split(ids, n);
  assert.equal(parts.length, n);
  assert.deepEqual(parts.flat().sort(), ['T/A', 'T/B', 'T/C', 'T/D', 'T/loose()']);
  assert.deepEqual(split([...ids].reverse(), n), parts);
}
// A slow class gets a part to itself; one that is gone changes nothing.
assert.deepEqual(split(ids, 2, { D: 100, Gone: 500 }), [['T/D'], ['T/A', 'T/B', 'T/C', 'T/loose()']]);

assert.throws(() => split(ids, 6), /a part has no tests/);
assert.throws(() => listed(list([])), /empty/);
assert.throws(() => listed(list(['T/A/one', 'T/A/one'])), /twice/);
assert.throws(() => listed({ errors: ['x'], values: [] }), /errors/);

// A test with arguments has a node for each below it, which are not tests of their own.
const tree = found => ({ testNodes: [{ nodeType: 'Test Plan', children: [{ nodeType: 'Unit test bundle', children:
  found.map(nodeIdentifier => ({ nodeType: 'Test Case', nodeIdentifier, children: [{ nodeType: 'Arguments', name: '1' }] })) }] }] });
const mine = ['T/A', 'T/B', 'T/loose()'];
const ran = found => faults(ids, mine, results(tree(found)));
const all = ['A/one()', 'A/two()', 'B/one()', 'B/Inner/deep()', 'loose()'];
assert.deepEqual(ran(all), []);
assert.deepEqual(ran(all.slice(1)), ['did not run: A/one']);
assert.deepEqual(ran([...all, 'A/one()']), ['ran 2 times: A/one']);
assert.deepEqual(ran([...all, 'D/y']), ['not of this part: D/y']);
console.log('test-parts-test.mjs: passed');

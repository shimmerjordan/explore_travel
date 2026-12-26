'use strict';

// Cross-language contract test: the fixture was produced by the app's own
// Dart model + signing code (tool/gen_lb_vector.dart). If these pass, the
// server's canonical bytes / verification are byte-compatible with real
// clients.

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const { sortedJson, canonicalOf, verifyEntry } = require('../server/lib/canonical');

const vec = JSON.parse(
  fs.readFileSync(path.join(__dirname, 'fixtures', 'lb_vector.json'), 'utf8'),
);

for (const [which, { entry, canonical, tampered }] of Object.entries(vec)) {
  test(`${which}: canonical JSON matches Dart byte-for-byte`, () => {
    assert.strictEqual(sortedJson(canonicalOf(entry)), canonical);
  });

  test(`${which}: Dart-signed entry verifies, inflated score does not`, () => {
    assert.strictEqual(verifyEntry(entry), true);
    assert.strictEqual(verifyEntry(tampered), false);
  });
}

test('sortedJson number normalisation mirrors Dart', () => {
  // whole double → int form; fractional → shortest repr
  assert.strictEqual(sortedJson({ a: 3.0, b: 3.5, c: 0 }), '{"a":3,"b":3.5,"c":0}');
  assert.strictEqual(sortedJson([true, false, null, 'x']), '[true,false,null,"x"]');
});

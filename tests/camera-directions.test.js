'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const D = require('../public/camera-directions');

const varint = n => { const result = []; do { const byte = n % 128; n = Math.floor(n / 128); result.push(byte + (n ? 128 : 0)); } while (n); return result; };
const field = (number, bytes) => [...varint(number * 8 + 2), ...varint(bytes.length), ...bytes];
const string = text => [...Buffer.from(text)];
function fixture() {
  const keys = ['osmId', 'directions', 'direction', 'directionCardinal'];
  const values = [field(1, string('123')), field(1, string('[0,90]')), [40, 0], field(1, string('NW')), field(1, string('unknown'))];
  const point = tags => field(2, [...field(2, tags), 24, 1, ...field(4, [9, ...varint(4096), ...varint(4096)])]);
  return Buffer.from(field(3, [
    ...field(1, string('cameras')), ...point([0, 0, 1, 1]), ...point([2, 2]), ...point([3, 3]), ...point([1, 4]),
    ...keys.flatMap(k => field(3, string(k))), ...values.flatMap(v => field(4, v)), 40, ...varint(4096), 120, 2,
  ]));
}

test('camera headings preserve north, multiple aims and cardinal directions without guessing unknowns', () => {
  assert.deepEqual(D.headings(0), [0]);
  assert.deepEqual(D.headings('360°'), [0]);
  assert.deepEqual(D.headings('[0,90,0]'), [0, 90]);
  assert.deepEqual(D.headings('N;NW|180, W'), [0, 180, 270, 315]);
  for (const unknown of [null, '', 'unknown', 'yes', -1, 361, NaN, Infinity, '[bad]']) assert.deepEqual(D.headings(unknown), []);
});

test('direction tiles decode point geometry, numeric zero and multiple headings; unknown directions remain absent', () => {
  const aims = D.parseTile(fixture(), 12, 1066, 1658, 'us');
  assert.equal(aims.length, 3);
  assert.equal(aims[0].id, 'us:node/123');
  assert.deepEqual(aims.map(a => a.directions), [[0, 90], [0], [315]]);
  assert.equal(aims[0].lon, -86.2646484375);
  assert.ok(aims[0].lat > 32 && aims[0].lat < 33);
  assert.throws(() => D.parseTile(fixture().subarray(0, 10), 12, 1066, 1658), /Incomplete/);
  assert.throws(() => D.parseTile([15], 12, 1, 1), /Unsupported/);
});

test('cones face the recorded bearing and span 50 degrees at 150 feet', () => {
  const origin = { lat: 32.36, lon: -86.3 }, north = D.cone(origin, 0), east = D.cone(origin, 90);
  assert.equal(north.length, 11);
  assert.deepEqual(north[0], north.at(-1));
  assert.ok(north[5][0] > origin.lat);
  assert.ok(Math.abs(north[5][1] - origin.lon) < 1e-10);
  assert.ok(east[5][1] > origin.lon);
  const bearing = p => Math.atan2((p[1] - origin.lon) * Math.cos(origin.lat * Math.PI / 180), p[0] - origin.lat) * 180 / Math.PI;
  assert.ok(Math.abs(bearing(north[1]) + 25) < 0.001);
  assert.ok(Math.abs(bearing(north[9]) - 25) < 0.001);
  for (const p of north.slice(1, -1)) {
    const distance = Math.hypot((p[0] - origin.lat) * Math.PI / 180, (p[1] - origin.lon) * Math.PI / 180 * Math.cos(origin.lat * Math.PI / 180)) * 6371000;
    assert.ok(Math.abs(distance - 45.72) < 0.001);
  }
});

test('detail requests stay bounded to nearby US/Canada tiles', () => {
  const montgomery = D.tiles({ south: 32.35, north: 32.39, west: -86.33, east: -86.27 });
  assert.equal(montgomery.length, 2);
  assert.ok(montgomery.every(t => t.country === 'us' && t.z === 12));
  assert.deepEqual(new Set(D.tiles({ south: 43, north: 43.01, west: -79, east: -78.99 }).map(t => t.country)), new Set(['us', 'ca']));
  for (const b of [{ south: 15, north: 84, west: -180, east: -50 }, { south: 32, north: 33, west: 0, east: 1 }, { south: NaN }]) assert.deepEqual(D.tiles(b), []);
});


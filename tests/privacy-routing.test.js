'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const R = require('../public/privacy-routing');

function encode(points) {
  let lat = 0, lon = 0, text = '';
  const component = value => { let v = value < 0 ? ~(value << 1) : value << 1, s = ''; while (v >= 32) { s += String.fromCharCode((32 | (v & 31)) + 63); v >>= 5; } return s + String.fromCharCode(v + 63); };
  for (const p of points) { const a = Math.round(p.lat * 1e6), b = Math.round(p.lon * 1e6); text += component(a - lat) + component(b - lon); lat = a; lon = b; }
  return text;
}
const trip = shape => ({ status: 0, summary: { length: 2.5, time: 600 }, legs: [{ shape: encode(shape), maneuvers: [{ instruction: 'Turn left.' }] }] });
const ok = body => ({ ok: true, json: async () => body });
const options = { avoidCameras: true, avoidTolls: true, avoidDirt: true };
function cameraIndex(lat = 45.5, lon = -73.5) {
  const buffer = new ArrayBuffer(25), view = new DataView(buffer);
  new Uint8Array(buffer, 0, 4).set([70, 72, 73, 88]); view.setUint32(4, 1, true); view.setUint32(8, 1, true);
  view.setInt32(16, lat * 1e6, true); view.setInt32(20, lon * 1e6, true); view.setUint8(24, 1);
  return buffer;
}

test('camera parser accepts nodes/centers, deduplicates IDs, preserves unknown brands, rejects partial responses', () => {
  const data = { elements: [
    { id: 1, type: 'node', lat: 41, lon: -87, tags: { brand: 'Flock Safety' } },
    { id: 1, type: 'node', lat: 41, lon: -87 },
    { id: 2, type: 'way', center: { lat: 42, lon: -88 } },
    { id: 3, type: 'node', lat: 200, lon: -87 },
  ] };
  const result = R.parseCameras(data);
  assert.equal(result.length, 2); assert.equal(result[0].brand, 'Flock Safety'); assert.equal(result[1].brand, 'ALPR (brand unknown)');
  assert.throws(() => R.parseCameras({ ...data, remark: 'query timed out' }), /incomplete/);
});

test('route geometry decodes at precision six and rejects truncated polylines', () => {
  const points = [{ lat: 41.881912, lon: -87.627812 }, { lat: 41.892411, lon: -87.624512 }];
  assert.deepEqual(R.decodePolyline(encode(points)), points);
  assert.throws(() => R.decodePolyline('_'), /geometry/);
});

test('avoidance payload has real toll/unpaved exclusions and closed longitude-first camera polygons', () => {
  const points = [{ lat: 41, lon: -87 }, { lat: 41.01, lon: -87.01 }];
  const body = R.routeRequest(points, options, [{ lat: 41.005, lon: -87.005 }]);
  assert.deepEqual(body.costing_options.auto, { exclude_tolls: true, exclude_unpaved: true });
  const ring = body.exclude_polygons[0]; assert.equal(ring.length, 5); assert.deepEqual(ring[0], ring[4]);
  assert.ok(ring[0][0] < -87 && ring[0][1] > 40);
  assert.equal(R.routeRequest(points, { ...options, avoidCameras: false }, []).exclude_polygons.length, 0);
  const viaRequest = R.routeRequest([points[0], { lat: 41.005, lon: -87.003 }, points[1]], options, []);
  assert.deepEqual(viaRequest.locations.map(p => p.type), ['break', 'break', 'break']);
  assert.equal(viaRequest.locations[1].search_cutoff, 30);
  assert.equal(viaRequest.locations[1].radius, 0);
  assert.equal(viaRequest.locations[0].search_cutoff, undefined);
  assert.throws(() => R.routeRequest(points, options, Array(15).fill(points[0])), /camera-avoidance limit/);
  assert.throws(() => R.bounds([{ lat: 41, lon: -87 }, { lat: 48, lon: -110 }], 8000), /shorter trip/);
});

test('crossing check catches a camera buffer between distant route vertices', () => {
  const camera = { lat: 41, lon: -87 };
  assert.equal(R.touchesCamera([{ lat: 41, lon: -87.01 }, { lat: 41, lon: -86.99 }], camera), true);
  assert.equal(R.touchesCamera([{ lat: 41.01, lon: -87.01 }, { lat: 41.01, lon: -86.99 }], camera), false);
});

test('a via must be reached by both adjacent legs, in order, within 30 metres', () => {
  const a = { lat: 41, lon: -87 }, b = { lat: 41.01, lon: -87.01 }, v = { lat: 41.005, lon: -87.003, isDragged: true };
  const route = shapes => ({ legs: shapes.map(shape => ({ shape })) });
  assert.equal(R.reachesAnchors(route([[a, v], [v, b]]), [a, v, b]), true);
  assert.equal(R.reachesAnchors(route([[a, b]]), [a, v, b]), false);
  assert.equal(R.reachesAnchors(route([[a, v], [a, b]]), [a, v, b]), false);
  assert.equal(R.reachesAnchors(route([[a, b], [b, v]]), [a, v, b]), false);
  assert.equal(R.reachesAnchors(route([[a, b]]), [v, b]), false);
  const near = { lat: v.lat + 0.0001, lon: v.lon }, far = { lat: v.lat + 0.001, lon: v.lon };
  assert.equal(R.reachesAnchors(route([[a, near], [near, b]]), [a, v, b]), true);
  assert.equal(R.reachesAnchors(route([[a, far], [far, b]]), [a, v, b]), false);
  assert.equal(R.reachesAnchors(route([[], [v, b]]), [a, v, b]), false);
  assert.equal(R.routeRequest([v, b], options, []).locations[0].search_cutoff, 30);
});

test('router results that miss the drop are rejected even when camera avoidance is disabled', async () => {
  const a = { lat: 41, lon: -87 }, v = { lat: 41.005, lon: -87.003 }, b = { lat: 41.01, lon: -87.01 };
  await assert.rejects(R.plan([a, v, b], { ...options, avoidCameras: false }, undefined, async () => ok({ trip: trip([a, b]) })), /dropped point within 30 m/);
  const matching = { ...trip([a, v]), legs: [...trip([a, v]).legs, ...trip([v, b]).legs] };
  const result = await R.plan([a, v, b], { ...options, avoidCameras: false }, undefined, async () => ok({ trip: trip([a, b]), alternates: [{ trip: matching }] }));
  assert.equal(result.trips.length, 1);
  assert.equal(result.trips[0].legs.length, 2);
});

test('routing never proceeds after an incomplete camera lookup', async () => {
  let routeCalls = 0;
  const fetcher = async url => { if (url.includes('/route')) routeCalls++; return ok({ elements: [], remark: 'Timeout' }); };
  await assert.rejects(R.plan([{ lat: 30, lon: -90 }, { lat: 30.01, lon: -90.01 }], options, undefined, fetcher), /incomplete/);
  assert.equal(routeCalls, 0);
});

test('a detour outside queried coverage triggers expanded camera lookup before acceptance', async () => {
  const points = [{ lat: 35, lon: -100 }, { lat: 35.01, lon: -100 }];
  const shape = [points[0], { lat: 35.15, lon: -99.9 }, points[1]];
  const queries = [], payloads = [];
  const fetcher = async (url, request) => {
    if (url.includes('/interpreter')) { queries.push(request.body.get('data')); return ok({ elements: [] }); }
    payloads.push(JSON.parse(request.body)); return ok({ trip: trip(shape) });
  };
  const result = await R.plan(points, options, undefined, fetcher);
  assert.equal(queries.length, 2); assert.notEqual(queries[0], queries[1]); assert.equal(payloads.length, 2);
  assert.deepEqual(result.trips[0].instructions, ['Turn left.']);
});

test('camera-crossing routes returned by a provider are rejected, while safe alternates remain', async () => {
  const points = [{ lat: 38, lon: -95.01 }, { lat: 38, lon: -94.99 }];
  const safe = [points[0], { lat: 38.01, lon: -95 }, points[1]];
  const fetcher = async url => url.includes('/interpreter') ? ok({ elements: [{ type: 'node', id: 77, lat: 38, lon: -95 }] })
    : ok({ trip: trip(points), alternates: [{ trip: trip(safe) }] });
  const result = await R.plan(points, options, undefined, fetcher);
  assert.equal(result.trips.length, 1); assert.deepEqual(result.trips[0].shape, safe);
  const unsafe = async url => url.includes('/interpreter') ? ok({ elements: [] }) : ok({ trip: trip(points) });
  // Cached successful camera coverage must still block an unsafe provider response.
  await assert.rejects(R.plan(points, options, undefined, unsafe), /No route avoids/);
});

test('disabling camera avoidance skips camera network requests and still applies road exclusions', async () => {
  const points = [{ lat: 39, lon: -96 }, { lat: 39.01, lon: -96 }];
  const fetcher = async (url, request) => {
    assert.match(url, /\/route$/); const body = JSON.parse(request.body); assert.equal(body.costing_options.auto.exclude_unpaved, true);
    return ok({ trip: trip(points) });
  };
  const result = await R.plan(points, { ...options, avoidCameras: false }, undefined, fetcher);
  assert.equal(result.trips.length, 1);
});

test('encountered cameras are excluded on a second request and all route geometry is rechecked', async () => {
  const points = [{ lat: 33, lon: -97.01 }, { lat: 33, lon: -96.99 }];
  const safe = [points[0], { lat: 33.01, lon: -97 }, points[1]];
  const payloads = [];
  const fetcher = async (url, request) => {
    if (url.includes('/interpreter')) return ok({ elements: [{ type: 'node', id: 88, lat: 33, lon: -97 }] });
    const body = JSON.parse(request.body); payloads.push(body);
    return ok({ trip: trip(body.exclude_polygons.length ? safe : points) });
  };
  const result = await R.plan(points, options, undefined, fetcher);
  assert.equal(payloads.length, 2); assert.equal(payloads[0].exclude_polygons.length, 0); assert.equal(payloads[1].exclude_polygons.length, 1);
  assert.deepEqual(result.trips[0].shape, safe);
});

test('Overpass failure falls back to both US and Canada snapshots with source labeling', async () => {
  const box = R.bounds([{ lat: 45.5, lon: -73.5 }], 1000), urls = [];
  const fetcher = async url => {
    urls.push(url);
    if (url.includes('/interpreter')) return { ok: false, status: 502 };
    if (url.includes('.json')) return ok({ version: 1, count: 1, build: 'test', brands: ['unknown', 'Flock Safety'] });
    return { ok: true, arrayBuffer: async () => cameraIndex() };
  };
  const cameras = await R.cameras(box, undefined, fetcher);
  assert.equal(cameras.length, 2); assert.match(cameras.source, /US\/Canada hourly index/);
  assert.equal(urls.filter(url => url.includes('.bin')).length, 2);
});

test('binary camera index validates length, count, version and brand data before use', () => {
  const metadata = { version: 1, count: 1, brands: ['unknown', 'Flock Safety'] };
  const result = R.parseIndex(cameraIndex(), metadata, 'ca');
  assert.equal(result[0].lat, 45.5); assert.equal(result[0].lon, -73.5); assert.equal(result[0].brand, 'Flock Safety');
  assert.throws(() => R.parseIndex(cameraIndex().slice(0, 24), metadata, 'ca'), /incomplete/);
  assert.throws(() => R.parseIndex(cameraIndex(), { ...metadata, count: 2 }, 'ca'), /incomplete/);
  assert.throws(() => R.parseIndex(cameraIndex(), { ...metadata, brands: [] }, 'ca'), /Invalid/);
});

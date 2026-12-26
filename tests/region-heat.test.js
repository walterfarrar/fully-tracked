'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const RegionHeat = require('../public/region-heat');
const boundaries = require('../public/us-boundaries.json');
const cellDegrees = require('../public/location-policy').CELL_DEGREES / 2;
const index = RegionHeat.createIndex(boundaries, cellDegrees);
const montgomery = [32.37, -86.3];
const huntsville = [34.73, -86.58];
const part = (layer, code) => layer.parts.find(p => p.id === code + '-0');

test('county and state colors scale independently to the current maximum', () => {
  const result = index.summarize([...Array(40).fill(montgomery), huntsville, huntsville, [33.75, -84.39]]);
  assert.equal(result.county.maximum, 40);
  assert.equal(result.state.maximum, 42);
  assert.equal(part(result.county, '01101').count, 40);
  assert.equal(part(result.county, '01101').mix, 1);
  assert.equal(part(result.county, '01089').count, 2);
  assert.equal(part(result.state, '01').count, 42);
  assert.equal(part(result.state, '01').mix, 1);
  assert.equal(part(result.state, '13').count, 1);
  assert.equal(part(result.state, '13').mix, 0);
  assert.ok(!part(result.state, '12'));
  const more = index.summarize([...Array(1000).fill(montgomery), huntsville, huntsville]);
  assert.equal(part(more.state, '01').mix, 1);
  assert.equal(part(more.state, '01').count, 1002);
  assert.ok(part(more.county, '01089').mix < part(result.county, '01089').mix);
  assert.equal(part(more.county, '01089').mix, Math.log(2) / Math.log(1000));
  const reduced = index.summarize([montgomery, huntsville, huntsville]);
  assert.equal(reduced.county.maximum, 2);
  assert.equal(reduced.state.maximum, 3);
});

test('the land-area caps freeze shading while every check-in still counts', () => {
  const atCounty = index.summarize([...Array(8794).fill(montgomery), huntsville, huntsville]);
  assert.equal(atCounty.county.cap, 8794);
  assert.equal(atCounty.county.maximum, 8794);
  assert.equal(atCounty.state.maximum, 8796);
  const over = index.summarize([...Array(56000).fill(montgomery), huntsville, huntsville,
    [33.75, -84.39], [33.75, -84.39]]);
  assert.equal(over.county.maximum, 8794);
  assert.equal(over.state.cap, 55293);
  assert.equal(over.state.maximum, 55293);
  assert.equal(part(over.county, '01101').count, 56000);
  assert.equal(part(over.state, '01').count, 56002);
  assert.equal(part(over.state, '01').mix, 1);
  assert.equal(part(over.county, '01101').mix, 1);
  assert.equal(part(over.county, '01089').mix, part(atCounty.county, '01089').mix);
  assert.equal(part(over.state, '13').mix, Math.log(2) / Math.log(55293));
});

test('independent cities, holes, islands, cross-border coordinates and uncovered areas', () => {
  const result = index.summarize([[38.03,-78.48], [38.1,-78.48], [21.31,-157.85],
    [32.46,-85.0], [32.46,-84.98], [51.5,-0.12]]);
  assert.equal(part(result.county, '51540').count, 1);
  assert.equal(part(result.county, '51003').rings.length, 2);
  assert.equal(part(result.state, '51').count, 2);
  assert.equal(part(result.state, '15').count, 1);
  assert.ok(result.state.parts.filter(p => p.id.startsWith('15-')).length > 1);
  assert.equal(part(result.county, '01113').count, 1);
  assert.equal(part(result.county, '13215').count, 1);
  assert.deepEqual(result.dots, [[51.5, -0.12]]);
  assert.deepEqual(index.summarize([]).state.parts, []);
});

test('bundled script returns both map layers through the native JSON interface', () => {
  const sandbox = vm.createContext({});
  vm.runInContext(fs.readFileSync(path.join(__dirname, '../public/region-heat.js'), 'utf8'), sandbox);
  sandbox.RegionHeat.loadJSON(JSON.stringify(boundaries), cellDegrees);
  const heat = JSON.parse(sandbox.RegionHeat.summarizeJSON([montgomery]));
  assert.equal(part(heat.county, '01101').count, 1);
  assert.equal(part(heat.state, '01').count, 1);
  assert.equal(heat.state.maximum, 1);
  assert.equal(part(heat.state, '01').mix, 1);
  assert.equal(part(heat.county, '01101').mix, 1);
  assert.ok(heat.county.parts[0].rings[0].length > 3);
});

test('zoom swaps layers, keeps deletion at cell level and ignores obsolete boundary loads', async () => {
  const elements = new Map();
  function element(id) {
    if (!elements.has(id)) elements.set(id, {});
    return elements.get(id);
  }
  let zoom = 10, onZoom;
  const shapes = [];
  const shape = type => () => ({
    addTo() { shapes.push(type); },
    bindPopup() { assert.equal(type, 'cell'); return this; },
  });
  const map = {
    getZoom: () => zoom, setView() { return this; }, createPane: () => ({ style: {} }),
    on(event, callback) { if (event === 'zoomend') onZoom = callback; },
  };
  const L = {
    map: () => map, tileLayer: () => ({ addTo() {} }),
    layerGroup: () => ({ addTo: () => ({ clearLayers() { shapes.length = 0; } }) }),
    rectangle: shape('cell'), polygon: shape('region'), circleMarker: shape('dot'),
  };
  const pending = Promise.withResolvers();
  const sandbox = vm.createContext({
    L, RegionHeat, LocationCheckIns: require('../public/location-policy'),
    window: { L, setTimeout() {} }, document: { getElementById: element },
    fetch: url => { assert.equal(url, 'us-boundaries.json?v=2'); return pending.promise; },
  });
  const source = fs.readFileSync(path.join(__dirname, '../public/app.js'), 'utf8');
  vm.runInContext(source.replace(/boot\(\);\s*$/, ''), sandbox);
  const entries = [montgomery, huntsville].map(([latitude, longitude]) => ({ type: 'location', latitude, longitude }));
  sandbox.renderMap([...entries, { type: 'meal', latitude: 1, longitude: 2 }]);
  assert.deepEqual(shapes, ['cell', 'cell']);
  zoom = 9; onZoom();
  assert.equal(element('map-clear-hint').hidden, true);
  zoom = 10; onZoom();
  pending.resolve({ ok: true, json: async () => boundaries });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(shapes, ['cell', 'cell']);
  zoom = 6; onZoom();
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(shapes, ['region', 'region']);
  assert.equal(element('region-scale').hidden, true);
  assert.equal(element('region-label').textContent, '1 check-in per visited county');
  zoom = 5; onZoom();
  map.setView = () => assert.fail('An automatic update must preserve the regional view');
  sandbox.showDeviceOnMap(...montgomery);
  assert.equal(element('region-scale').hidden, false);
  assert.equal(element('region-cap').textContent, '2');
  assert.equal(element('map-count').textContent, '2 check-ins');
  assert.ok(shapes.every(type => type === 'region'));
  zoom = 7; onZoom();
  sandbox.renderMap(Array(8795).fill(entries[0]));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(element('region-cap').textContent, (8794).toLocaleString() + '+');
  sandbox.renderMap(entries);
  zoom = 16; onZoom();
  assert.equal(element('map-clear-hint').hidden, false);
  assert.deepEqual(shapes, ['cell', 'cell']);
  sandbox.renderMap([]);
  assert.equal(shapes.length, 0);
  assert.equal(element('region-legend').hidden, true);
});

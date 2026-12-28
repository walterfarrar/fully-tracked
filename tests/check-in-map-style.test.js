'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const style = require('../FullyTracked/Resources/check-in-map-style.json');

test('the iPhone map draws check-ins between the ground and roads, buildings and labels', () => {
  const layers = new Map(style.layers.map((layer, index) => [layer.id, index]));
  const fills = layers.get('check-in-fill');
  assert.ok(layers.get('land') < fills && layers.get('water') < fills);

  for (const [index, layer] of style.layers.entries()) {
    if (layer.source === 'openmaptiles' &&
        (layer.type === 'symbol' || ['transportation', 'building', 'aeroway'].includes(layer['source-layer']))) {
      assert.ok(index > fills, layer.id);
    }
  }
  const buildings = style.layers[layers.get('buildings-3d')];
  assert.equal(buildings.type, 'fill-extrusion');
  assert.ok(buildings.minzoom <= 14, 'show 3D buildings as soon as detailed tiles are available');
  assert.ok(JSON.stringify(buildings.paint['fill-extrusion-height']).includes('render_height'));
  assert.ok(layers.get('route') > layers.get('highways'));
  assert.ok(layers.get('predicted-cell') > fills);
});

function luminance(hex) {
  const [r, g, b] = hex.match(/[0-9a-f]{2}/gi).map(pair => {
    const c = parseInt(pair, 16) / 255;
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

test('roads stand out on dark land and their outlines stay visible over check-ins', () => {
  const paint = id => style.layers.find(layer => layer.id === id).paint;
  const land = luminance(paint('land')['background-color']);
  assert.ok(land < 0.05);
  for (const [road, casing] of [
    ['streets', 'street-casing'], ['arterials', 'arterial-casing'], ['highways', 'highway-casing']
  ]) {
    const line = luminance(paint(road)['line-color']);
    const edge = luminance(paint(casing)['line-color']);
    assert.ok((line + 0.05) / (Math.max(land, edge) + 0.05) >= 4.5, road);
  }
  for (const { id, paint } of style.layers.filter(layer => layer.type === 'symbol')) {
    const text = luminance(paint['text-color']);
    const halo = luminance(paint['text-halo-color']);
    assert.ok((text + 0.05) / (halo + 0.05) >= 4.5, id);
  }
});

test('the iPhone style contains empty local sources for journal and route geometry', () => {
  for (const name of ['check-ins', 'check-in-centers', 'check-in-counties', 'check-in-states', 'check-in-dots', 'camera-cones', 'route', 'predicted-cell']) {
    assert.equal(style.sources[name].type, 'geojson');
    assert.deepEqual(style.sources[name].data, { type: 'FeatureCollection', features: [] });
    assert.ok(style.layers.some(layer => layer.source === name), name);
  }
  assert.equal(style.layers.find(layer => layer.id === 'check-in-fill').paint['fill-antialias'], false);
});

test('overview cells cover roads and buildings but keep labels, navigation and alerts readable', () => {
  const overview = style.layers.findIndex(layer => layer.id === 'check-in-overview');
  assert.equal(style.layers[overview].source, 'check-ins');
  assert.equal(style.layers[overview].paint['fill-antialias'], false);
  for (const [i, layer] of style.layers.entries()) {
    if (['building', 'transportation', 'aeroway'].includes(layer['source-layer'])) assert.ok(i < overview, layer.id);
    if (layer.type === 'symbol' || ['camera-cones', 'route', 'predicted-cell'].includes(layer.source)) {
      assert.ok(i > overview, layer.id);
    }
  }
});

test('iPhone heat layers overlap over a full zoom step, including the outlines and fallback dots', () => {
  const ramp = (id, property = 'fill-opacity') => {
    const expression = style.layers.find(layer => layer.id === id).paint[property];
    assert.deepEqual(expression.slice(0, 3), ['interpolate', ['linear'], ['zoom']]);
    return expression.slice(3);
  };
  const under = ramp('check-in-fill');
  assert.deepEqual(under, [12, ['number', ['get', 'driveOpacity'], 0], 13, ['number', ['get', 'opacity'], 0.65]]);
  const opacity = ['number', ['get', 'overviewOpacity'], 0];
  assert.deepEqual(ramp('check-in-overview'), [11, 0, 12, opacity, 13, 0]);
  assert.deepEqual(ramp('check-in-centers', 'circle-opacity'), [8, 0, 9, 0.96, 11, 0.96, 12, 0.75, 12.5, 0]);
  assert.deepEqual(ramp('county-heat'), [4, 0, 5, 0.65, 8, 0.65, 9, 0]);
  assert.deepEqual(ramp('state-heat'), [4, 0.65, 5, 0]);
  for (const level of ['county', 'state']) {
    assert.deepEqual(ramp(level + '-boundaries', 'line-opacity'), ramp(level + '-heat'));
  }
  for (const key of ['circle-opacity', 'circle-stroke-opacity']) {
    assert.deepEqual(ramp('check-in-dots', key), [8, 1, 9, 0]);
  }
});

test('tiny cells get a solid four-point mark above roads and below navigation', () => {
  const index = id => style.layers.findIndex(layer => layer.id === id);
  const marks = style.layers[index('check-in-centers')];
  assert.ok(index('check-in-overview') < index(marks.id) && index(marks.id) < index('camera-cones'));
  assert.equal(marks.type, 'circle');
  assert.equal(marks.paint['circle-radius'], 2);
  assert.equal(marks.paint['circle-pitch-scale'], 'viewport');
  assert.deepEqual(marks.paint['circle-color'], ['to-color', ['get', 'color']]);
  assert.equal(marks.paint['circle-stroke-width'] ?? 0, 0);
  assert.equal(marks.paint['circle-blur'] ?? 0, 0);
});

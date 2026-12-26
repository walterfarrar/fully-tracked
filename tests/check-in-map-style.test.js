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
  for (const name of ['check-ins', 'check-in-dots', 'camera-cones', 'route', 'predicted-cell']) {
    assert.equal(style.sources[name].type, 'geojson');
    assert.deepEqual(style.sources[name].data, { type: 'FeatureCollection', features: [] });
    assert.ok(style.layers.some(layer => layer.source === name), name);
  }
  assert.equal(style.layers.find(layer => layer.id === 'check-in-fill').paint['fill-antialias'], false);
});

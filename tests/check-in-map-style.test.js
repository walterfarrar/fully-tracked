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
  assert.ok(JSON.stringify(buildings.paint['fill-extrusion-height']).includes('render_height'));
  assert.ok(layers.get('route') > layers.get('highways'));
  assert.ok(layers.get('predicted-cell') > fills);
});

test('the iPhone style contains empty local sources for journal and route geometry', () => {
  for (const name of ['check-ins', 'check-in-dots', 'camera-cones', 'route', 'predicted-cell']) {
    assert.equal(style.sources[name].type, 'geojson');
    assert.deepEqual(style.sources[name].data, { type: 'FeatureCollection', features: [] });
    assert.ok(style.layers.some(layer => layer.source === name), name);
  }
  assert.equal(style.layers.find(layer => layer.id === 'check-in-fill').paint['fill-antialias'], false);
});

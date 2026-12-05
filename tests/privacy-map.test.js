'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

test('GPS moves within the same direction tiles keep the pending download and hide cancels it', async () => {
  const elements = new Map(), requests = [], rendered = [];
  const element = id => {
    if (!elements.has(id)) elements.set(id, { checked: true, value: '5', textContent: '', addEventListener() {}, replaceChildren() {} });
    return elements.get(id);
  };
  let move, finish;
  const layer = () => ({ addTo() { return this; }, clearLayers() { rendered.length = 0; } });
  const map = { on(name, action) { if (name === 'moveend') move = action; }, getZoom: () => 16,
    getBounds: () => ({ getSouth: () => 32.36, getWest: () => -86.3, getNorth: () => 32.37, getEast: () => -86.29 }) };
  const sandbox = vm.createContext({
    window: { PrivacyRouting: {}, CameraDirections: {
      tiles: () => [{ key: 'us/12/1066/1658', country: 'us', z: 12, x: 1066, y: 1658 }],
      parseTile: () => [{ id: 'known', lat: 32.365, lon: -86.295, directions: [0, 90] }], cone: () => [],
    } }, document: { getElementById: element }, AbortController, AbortSignal, Date, ArrayBuffer,
    L: { layerGroup: layer, polygon: () => ({ addTo() { rendered.push('cone'); } }) },
    fetch: (url, options) => { requests.push(options.signal); return new Promise(resolve => { finish = resolve; }); },
  });
  vm.runInContext(fs.readFileSync(require.resolve('../public/privacy-map'), 'utf8'), sandbox);
  sandbox.window.attachPrivacyMap(map, () => null, () => {});
  move(); move(); move();
  assert.equal(requests.length, 1);
  assert.equal(requests[0].aborted, false);
  finish({ status: 200, arrayBuffer: async () => new ArrayBuffer(0) });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(rendered.length, 2, 'each recorded heading gets a cone');
  move();
  assert.equal(requests.length, 1, 'loaded tiles are reused');
  element('show-camera-aim').checked = false;
  element('show-camera-aim').onchange();
  assert.equal(rendered.length, 0);
  assert.equal(element('camera-aim-status').textContent, '');
  element('show-camera-aim').checked = true;
  element('show-camera-aim').onchange();
  assert.equal(rendered.length, 2);
  element('camera-refresh').onclick();
  assert.equal(requests.length, 2, 'explicit refresh reloads direction details');
  element('show-camera-aim').checked = false;
  element('show-camera-aim').onchange();
  assert.equal(requests[1].aborted, true, 'hiding cones cancels pending direction requests');
  finish({ status: 200, arrayBuffer: async () => new ArrayBuffer(0) });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(rendered.length, 0, 'late responses must not restore hidden cones');
});

test('continuous GPS updates cannot starve or repeatedly abort a nearby camera lookup', async () => {
  const elements = new Map(), timers = [], requests = [];
  const element = id => {
    if (!elements.has(id)) elements.set(id, { checked: true, value: id === 'camera-radius' ? '5' : '', textContent: '', addEventListener() {}, replaceChildren() {} });
    return elements.get(id);
  };
  const layer = () => ({ addTo() { return this; }, clearLayers() {} });
  let finish;
  const sandbox = vm.createContext({
    window: { PrivacyRouting: { METERS_PER_MILE: 1609.344, bounds: () => ({}),
      cameras: (box, signal) => { requests.push(signal); return new Promise(resolve => { finish = resolve; }); }, distance: () => 0 } },
    document: { getElementById: element }, L: { layerGroup: layer },
    AbortController, AbortSignal, Date,
    setTimeout: callback => { timers.push(callback); return timers.length; }, clearTimeout() {},
  });
  vm.runInContext(fs.readFileSync(require.resolve('../public/privacy-map'), 'utf8'), sandbox);
  const controller = sandbox.window.attachPrivacyMap({}, () => ({ lat: 41, lon: -87 }), () => {});
  controller.locationChanged(); controller.locationChanged(); controller.locationChanged();
  assert.equal(timers.length, 1, 'frequent fixes must retain the first scheduled refresh');
  timers[0](); assert.equal(requests.length, 1);
  controller.locationChanged(); timers[1]();
  assert.equal(requests.length, 1, 'pending camera requests must complete before another automatic refresh');
  assert.equal(requests[0].aborted, false);
  finish([]);
  await new Promise(resolve => setImmediate(resolve));
  assert.match(element('camera-status').textContent, /0 mapped ALPR cameras/);
});

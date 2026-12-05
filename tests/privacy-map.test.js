'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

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

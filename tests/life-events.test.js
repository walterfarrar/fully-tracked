'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { Readable } = require('node:stream');
const { createApp, openDatabase } = require('../server');

function request(handler, method, url, body) {
  return new Promise((resolve) => {
    const req = Readable.from([Buffer.from(body == null ? '' : JSON.stringify(body))]);
    req.url = url;
    req.method = method;
    req.headers = { 'content-type': 'application/json' };
    const res = {
      headersSent: false,
      writeHead(status) { this.status = status; this.headersSent = true; },
      end(data) { resolve({ status: this.status, body: data ? JSON.parse(data) : null }); },
    };
    handler(req, res);
  });
}

async function serverFixture(t) {
  const db = openDatabase(':memory:');
  const handler = createApp(db);
  t.after(() => db.close());
  const call = (method, url, body) => request(handler, method, url, body);
  return { db, call };
}

test('a life event can be edited without changing the others', async (t) => {
  const { call } = await serverFixture(t);
  const created = await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-01T15:00:00.000Z', title: 'Birthday', description: 'Cake',
  });
  const other = await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-02T15:00:00.000Z', title: 'Family trip', description: '',
  });
  assert.equal(created.status, 201);
  assert.equal(other.status, 201);
  assert.equal(other.body.entry.description, undefined);

  const edited = await call('PATCH', `/api/entries/${created.body.entry.id}`, {
    type: 'life_event', occurredAt: '2026-11-03T18:30:00.000Z', title: 'Birthday', description: 'Dinner',
  });
  assert.equal(edited.status, 200);
  assert.equal(edited.body.entry.id, created.body.entry.id);
  assert.equal(edited.body.entry.title, 'Birthday');
  assert.equal(edited.body.entry.description, 'Dinner');
  assert.equal(edited.body.entry.occurredAt, '2026-11-03T18:30:00.000Z');

  const listed = await call('GET', '/api/entries');
  const titles = listed.body.entries.map((entry) => entry.title).sort();
  assert.deepEqual(titles, ['Birthday', 'Family trip']);
  assert.equal(listed.body.entries.find((entry) => entry.title === 'Family trip').description, undefined);
});

test('renaming a type updates every life event tagged with it', async (t) => {
  const { db, call } = await serverFixture(t);
  assert.equal((await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-01T15:00:00.000Z', title: 'Birthday', description: 'Cake',
  })).status, 201);
  assert.equal((await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-02T15:00:00.000Z', title: 'birthday', description: 'Card',
  })).status, 201);
  assert.equal((await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-04T15:00:00.000Z', title: 'Family trip', description: 'Airport',
  })).status, 201);
  db.prepare(`INSERT INTO entries (
    id, type, occurred_at, saved_at, description, title
  ) VALUES ('meal-1', 'meal', '2026-11-01T12:00:00.000Z', '2026-11-01T12:00:00.000Z', 'Lunch', 'Birthday')`).run();

  const renamed = await call('POST', '/api/event-types/rename', { from: 'Birthday', to: 'Anniversary' });
  assert.equal(renamed.status, 200);
  assert.equal(renamed.body.name, 'Anniversary');
  assert.equal(renamed.body.updated, 2);

  const rows = db.prepare(`SELECT type, title FROM entries ORDER BY type, title`).all()
    .map((row) => ({ type: row.type, title: row.title }));
  assert.deepEqual(rows, [
    { type: 'life_event', title: 'Anniversary' },
    { type: 'life_event', title: 'Anniversary' },
    { type: 'life_event', title: 'Family trip' },
    { type: 'meal', title: 'Birthday' },
  ]);
  assert.equal((await call('POST', '/api/event-types/rename', { from: 'Birthday', to: '' })).status, 400);
});

test('clearing a map cell removes only the chosen location check-ins', async (t) => {
  const { db, call } = await serverFixture(t);
  const kept = await call('POST', '/api/entries', {
    type: 'location', occurredAt: '2026-11-01T15:00:00.000Z',
    latitude: 41.002, longitude: -87.0001, accuracyMeters: 10, source: 'device',
  });
  assert.equal(kept.status, 201);
  db.prepare('UPDATE entries SET saved_at = ?').run(new Date(Date.now() - 10 * 60000).toISOString());
  const gone = await call('POST', '/api/entries', {
    type: 'location', occurredAt: '2026-11-01T16:00:00.000Z',
    latitude: 41.0001, longitude: -87.0001, accuracyMeters: 12, source: 'device',
  });
  assert.equal(gone.status, 201);
  const event = await call('POST', '/api/entries', {
    type: 'life_event', occurredAt: '2026-11-01T16:00:00.000Z', title: 'Birthday', description: 'Cake',
  });
  assert.equal(event.status, 201);
  db.prepare(`INSERT INTO entries (
    id, type, occurred_at, saved_at, latitude, longitude, source
  ) VALUES ('trip-1', 'location', '2026-11-01T16:00:00.000Z', '2026-11-01T16:00:00.000Z', 41.0001, -87.0001, 'trip')`).run();

  const cleared = await call('POST', '/api/entries/clear', {
    ids: [gone.body.entry.id, event.body.entry.id, 'trip-1', 'missing'],
  });
  assert.equal(cleared.status, 200);
  assert.equal(cleared.body.removed, 1);
  const rows = db.prepare(`SELECT id, type FROM entries ORDER BY type, id`).all()
    .map((row) => ({ id: row.id, type: row.type }));
  assert.deepEqual(rows, [
    { id: kept.body.entry.id, type: 'location' },
    { id: 'trip-1', type: 'location' },
    { id: event.body.entry.id, type: 'life_event' },
  ].sort((a, b) => a.type.localeCompare(b.type) || a.id.localeCompare(b.id)));
});

test('the preview rename updates stored life events and leaves other entries', async () => {
  const storage = new Map();
  const sandbox = vm.createContext({
    LocationCheckIns: require('../public/location-policy'),
    crypto: require('node:crypto').webcrypto,
    fetch: async () => ({ ok: false, status: 404, json: async () => ({}) }),
    localStorage: {
      getItem: (key) => storage.get(key) ?? null,
      setItem: (key, value) => storage.set(key, value),
    },
    document: { getElementById: () => null },
  });
  const source = fs.readFileSync(path.join(__dirname, '../public/app.js'), 'utf8');
  vm.runInContext(source.replace(/boot\(\);\s*$/, ''), sandbox);
  vm.runInContext(`
    refreshAll = async () => {};
    renderEvents = () => {};
    writePreviewEntries([
      { id: '1', type: 'life_event', title: 'Birthday', description: 'Cake', occurredAt: '2026-11-01T15:00:00.000Z', savedAt: '2026-11-01T15:00:00.000Z' },
      { id: '2', type: 'life_event', title: 'birthday', occurredAt: '2026-11-02T15:00:00.000Z', savedAt: '2026-11-02T15:00:00.000Z' },
      { id: '3', type: 'life_event', title: 'Family trip', occurredAt: '2026-11-04T15:00:00.000Z', savedAt: '2026-11-04T15:00:00.000Z' },
      { id: '4', type: 'meal', title: 'Birthday', description: 'Lunch', occurredAt: '2026-11-01T12:00:00.000Z', savedAt: '2026-11-01T12:00:00.000Z' },
    ]);
    localStorage.setItem(EVENTS_KEY, JSON.stringify(['Birthday', 'Family trip']));
    pickedEvent = 'Birthday';
  `, sandbox);
  assert.equal(await vm.runInContext(`renameEventType('Birthday', 'Anniversary')`, sandbox), 'Anniversary');
  const entries = JSON.parse(storage.get('fully-tracked-preview-entries'));
  assert.deepEqual(entries.map((entry) => [entry.type, entry.title]), [
    ['life_event', 'Anniversary'],
    ['life_event', 'Anniversary'],
    ['life_event', 'Family trip'],
    ['meal', 'Birthday'],
  ]);
  assert.equal(entries[0].description, 'Cake');
  assert.deepEqual(JSON.parse(storage.get('fully-tracked-event-types')), ['Anniversary', 'Family trip']);
  assert.equal(await vm.runInContext(`renameEventType('Anniversary', 'Family trip')`, sandbox), '');
  assert.deepEqual(JSON.parse(storage.get('fully-tracked-event-types')), ['Anniversary', 'Family trip']);
});

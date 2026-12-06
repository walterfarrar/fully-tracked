(function (root) {
  'use strict';
  const METERS_PER_MILE = 1609.344;
  const CAMERA_BUFFER = 80;
  const ANCHOR_SNAP_DISTANCE = 30;
  const ANCHOR_FAILURE = 'No route reaches the dropped point within 30 m with these avoidance settings. Drop it on a nearby allowed road or change the settings.';
  const cache = new Map();
  const snapshots = new Map();
  function valid(p) {
    return p && Number.isFinite(p.lat) && Number.isFinite(p.lon) && Math.abs(p.lat) <= 90 && Math.abs(p.lon) <= 180;
  }
  function bounds(points, padding = 0) {
    if (!points.length || !points.every(valid)) throw new Error('Choose valid route locations.');
    const latPad = padding / 111320;
    const lonPad = latPad / Math.max(0.05, Math.cos(points[0].lat * Math.PI / 180));
    const box = { south: Math.max(-90, Math.min(...points.map(p => p.lat)) - latPad),
      north: Math.min(90, Math.max(...points.map(p => p.lat)) + latPad),
      west: Math.max(-180, Math.min(...points.map(p => p.lon)) - lonPad),
      east: Math.min(180, Math.max(...points.map(p => p.lon)) + lonPad) };
    if (box.north - box.south > 1.5 || box.east - box.west > 3) {
      throw new Error('Plan a shorter trip. Camera-aware routing is limited to local trips (about 100 miles).');
    }
    return box;
  }
  const contains = (b, p) => p.lat >= b.south && p.lat <= b.north && p.lon >= b.west && p.lon <= b.east;
  function cameraQuery(b) {
    const area = `${b.south},${b.west},${b.north},${b.east}`;
    return `[out:json][timeout:25];(nwr["man_made"="surveillance"]["surveillance:type"~"^(ALPR|ANPR)$",i](${area});nwr["man_made"="surveillance"]["surveillance:brand"~"flock",i](${area});nwr["man_made"="surveillance"]["brand"~"flock",i](${area}););out center tags;`;
  }
  function parseCameras(data) {
    if (data.remark || !Array.isArray(data.elements)) throw new Error('Camera data is incomplete. Please retry.');
    const result = new Map();
    for (const e of data.elements) {
      const p = { id: `${e.type}/${e.id}`, lat: e.lat ?? e.center?.lat, lon: e.lon ?? e.center?.lon,
        brand: e.tags?.['surveillance:brand'] || e.tags?.brand || 'ALPR (brand unknown)', operator: e.tags?.operator || '' };
      if (valid(p) && !result.has(p.id)) result.set(p.id, p);
    }
    return [...result.values()];
  }
  function parseIndex(buffer, metadata, country) {
    const view = new DataView(buffer);
    if (buffer.byteLength < 16 || String.fromCharCode(...new Uint8Array(buffer, 0, 4)) !== 'FHIX' || view.getUint32(4, true) !== 1 || metadata.version !== 1) throw new Error('Invalid camera index. Please retry.');
    const count = view.getUint32(8, true);
    if (count !== metadata.count || buffer.byteLength !== 16 + count * 9 || !Array.isArray(metadata.brands)) throw new Error('Camera index is incomplete. Please retry.');
    const points = [];
    for (let i = 0; i < count; i++) {
      const lat = view.getInt32(16 + i * 4, true) / 1e6, lon = view.getInt32(16 + count * 4 + i * 4, true) / 1e6;
      const brandId = view.getUint8(16 + count * 8 + i);
      if (!valid({ lat, lon }) || typeof metadata.brands[brandId] !== 'string') throw new Error('Invalid camera index. Please retry.');
      points.push({ id: `index:${country}:${i}:${lat}:${lon}`, lat, lon,
        brand: brandId === 0 ? 'ALPR (brand unknown)' : metadata.brands[brandId], operator: '' });
    }
    return points;
  }
  async function cameras(b, signal, fetcher = fetch) {
    const key = JSON.stringify(b);
    const hit = cache.get(key);
    if (hit && Date.now() - hit.at < 600000) return hit.points;
    let points;
    try {
      const response = await fetcher('https://overpass-api.de/api/interpreter', { method: 'POST',
        body: new URLSearchParams({ data: cameraQuery(b) }), signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(8000)]) : AbortSignal.timeout(8000) });
      if (!response.ok) throw new Error(`Camera service unavailable (${response.status}). Please retry.`);
      points = parseCameras(await response.json());
    } catch (error) {
      if (signal?.aborted || /incomplete/.test(error.message)) throw error;
      // The published snapshot covers the US and Canada. Do not silently use it elsewhere.
      if (b.west < -180 || b.east > -50 || b.south < 15 || b.north > 84) throw error;
      points = [];
      for (const country of ['us', 'ca']) {
        let snapshot = snapshots.get(country);
        if (!snapshot || Date.now() - snapshot.at >= 3600000) {
          const url = `https://tiles.dontgetflocked.com/cameras-${country}-hourly-index`;
          const metadataResponse = await fetcher(`${url}.json`, { signal });
          if (!metadataResponse.ok) throw new Error('Camera services are unavailable. Please retry.');
          const metadata = await metadataResponse.json();
          const response = await fetcher(`${url}.bin?build=${encodeURIComponent(metadata.build)}`, { signal });
          if (!response.ok) throw new Error('Camera services are unavailable. Please retry.');
          const all = parseIndex(await response.arrayBuffer(), metadata, country);
          if (!all.length) throw new Error('Camera index is incomplete. Please retry.');
          snapshot = { at: Date.now(), points: all }; snapshots.set(country, snapshot);
        }
        points.push(...snapshot.points.filter(p => contains(b, p)));
      }
      points.source = 'US/Canada hourly index via FlockHopper';
    }
    if (cache.size >= 32) cache.delete(cache.keys().next().value);
    cache.set(key, { at: Date.now(), points });
    return points;
  }
  function polygon(p) {
    const b = bounds([p], CAMERA_BUFFER);
    return [[b.west, b.south], [b.east, b.south], [b.east, b.north], [b.west, b.north], [b.west, b.south]];
  }
  function routeRequest(points, options, cameraPoints) {
    if (points.length < 2 || points.length > 12 || !points.every(valid)) throw new Error('Choose 2–12 route points.');
    if (options.avoidCameras && cameraPoints.length > 14) throw new Error('This trip exceeds the free service’s camera-avoidance limit. Plan a shorter trip.');
    return { locations: points.map((p, i) => ({ lat: p.lat, lon: p.lon, type: 'break',
      ...((p.isDragged || (i > 0 && i < points.length - 1)) ? { search_cutoff: ANCHOR_SNAP_DISTANCE, radius: 0, node_snap_tolerance: 0 } : {}) })), costing: 'auto',
      units: 'miles', language: 'en-US', alternates: points.length === 2 ? 2 : 0,
      costing_options: { auto: { exclude_tolls: Boolean(options.avoidTolls), exclude_unpaved: Boolean(options.avoidDirt) } },
      exclude_polygons: options.avoidCameras ? cameraPoints.map(polygon) : [] };
  }
  function decodePolyline(encoded) {
    const points = []; let index = 0, lat = 0, lon = 0;
    function component() {
      let result = 0, shift = 0, byte;
      do {
        if (index >= encoded.length || shift > 30) throw new Error('Invalid route geometry.');
        byte = encoded.charCodeAt(index++) - 63;
        if (byte < 0 || byte > 63) throw new Error('Invalid route geometry.');
        result |= (byte & 31) << shift; shift += 5;
      } while (byte >= 32);
      return result & 1 ? ~(result >> 1) : result >> 1;
    }
    while (index < encoded.length) { lat += component(); lon += component(); points.push({ lat: lat / 1e6, lon: lon / 1e6 }); }
    if (points.length < 2 || !points.every(valid)) throw new Error('Invalid route geometry.');
    return points;
  }
  // Segment/rectangle clipping catches crossings even between sparse shape points.
  function crossesBox(a, b, box) {
    let low = 0, high = 1;
    for (const [origin, delta, min, max] of [[a.lon, b.lon - a.lon, box.west, box.east], [a.lat, b.lat - a.lat, box.south, box.north]]) {
      if (delta === 0) { if (origin < min || origin > max) return false; }
      else { const x = (min - origin) / delta, y = (max - origin) / delta;
        low = Math.max(low, Math.min(x, y)); high = Math.min(high, Math.max(x, y)); if (low > high) return false; }
    }
    return true;
  }
  function touchesCamera(shape, camera) {
    const b = bounds([camera], CAMERA_BUFFER);
    return shape.slice(1).some((p, i) => crossesBox(shape[i], p, b));
  }
  function parseTrip(trip) {
    if (!trip || trip.status !== 0 || !trip.legs?.length) throw new Error('No route was found with these avoidance settings.');
    const legs = trip.legs.map(l => ({ shape: decodePolyline(l.shape), maneuvers: l.maneuvers || [] }));
    return { shape: legs.flatMap(l => l.shape), legs, miles: trip.summary.length, seconds: trip.summary.time,
      instructions: legs.flatMap(l => l.maneuvers.map(m => m.instruction)) };
  }
  function reachesAnchors(trip, points) {
    const anchors = points.map((p, i) => p.isDragged || (i > 0 && i < points.length - 1) ? i : -1).filter(i => i >= 0);
    if (!anchors.length) return true;
    if (trip.legs.length !== points.length - 1) return false;
    return anchors.every(i => {
      const boundaries = [...(i > 0 ? [trip.legs[i - 1].shape.at(-1)] : []), ...(i < points.length - 1 ? [trip.legs[i].shape[0]] : [])];
      return boundaries.every(p => valid(p) && distance(points[i], p) <= ANCHOR_SNAP_DISTANCE + 0.5);
    });
  }
  async function plan(points, options, signal, fetcher = fetch) {
    let box = bounds(points, METERS_PER_MILE), loadedBox, known = [], blocked = [], lastRequestAt = 0;
    for (let attempt = 0; attempt < 8; attempt++) {
      if (options.avoidCameras && loadedBox !== box) { known = await cameras(box, signal, fetcher); loadedBox = box; }
      const wait = Math.max(0, 1100 - (Date.now() - lastRequestAt));
      if (wait) await new Promise(resolve => setTimeout(resolve, wait));
      signal?.throwIfAborted(); lastRequestAt = Date.now();
      const response = await fetcher('https://valhalla1.openstreetmap.de/route', { method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Client-Id': 'com.fullyversed.fullytracked' },
        body: JSON.stringify(routeRequest(points, options, blocked)), signal });
      const body = await response.json();
      if (!response.ok) throw new Error(body.error ? `${body.error}. Try moving a route point or changing avoidance settings.` : 'No route found. Try moving an endpoint or changing avoidance settings.');
      const trips = [body.trip, ...(body.alternates || []).map(a => a.trip)].map(parseTrip).filter(t => reachesAnchors(t, points));
      if (!trips.length) throw new Error(ANCHOR_FAILURE);
      // Never describe a route as camera-avoiding outside the region actually queried.
      if (options.avoidCameras && trips.some(t => t.shape.some(p => !contains(box, p)))) {
        box = bounds([...points, ...trips.flatMap(t => t.shape)], METERS_PER_MILE); continue;
      }
      const accepted = trips.filter(t => !options.avoidCameras || !known.some(c => touchesCamera(t.shape, c)));
      if (!accepted.length) {
        const encounters = trips.map(t => known.filter(c => touchesCamera(t.shape, c))).sort((a, b) => a.length - b.length)[0];
        const added = encounters.filter(c => !blocked.some(b => b.id === c.id));
        if (!added.length) throw new Error('No route avoids the known camera buffers. Move an endpoint or turn off camera avoidance.');
        blocked.push(...added);
        if (blocked.length > 14) throw new Error('This trip exceeds the free service’s camera-avoidance limit. Plan a shorter trip.');
        continue;
      }
      for (const trip of accepted) {
        trip.roadWarning = trip.legs.some(l => l.maneuvers.some(m => (options.avoidTolls && m.toll) || (options.avoidDirt && m.unpaved)));
      }
      return { trips: accepted, cameras: known, cameraSource: known.source || 'OpenStreetMap / Overpass' };
    }
    throw new Error('No camera-avoiding route found within the free service limits. Try a shorter trip.');
  }
  function distance(a, b) {
    const r = Math.PI / 180, x = (b.lon - a.lon) * r * Math.cos((a.lat + b.lat) * r / 2), y = (b.lat - a.lat) * r;
    return 6371000 * Math.hypot(x, y);
  }
  const api = { METERS_PER_MILE, CAMERA_BUFFER, ANCHOR_SNAP_DISTANCE, valid, bounds, contains, cameraQuery, parseCameras, parseIndex, cameras, polygon,
    routeRequest, decodePolyline, crossesBox, touchesCamera, parseTrip, reachesAnchors, plan, distance };
  if (typeof module !== 'undefined') module.exports = api;
  else root.PrivacyRouting = api;
})(typeof window === 'undefined' ? globalThis : window);

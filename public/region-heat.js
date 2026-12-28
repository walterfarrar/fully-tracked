'use strict';

// Shared by Leaflet and the iOS app's bundled JavaScriptCore context.
(() => {
  function decodeRing(encoded) {
    let offset = 0;
    function delta() {
      let value = 0, shift = 0, chunk;
      do {
        chunk = encoded.charCodeAt(offset++) - 63;
        value |= (chunk & 31) << shift;
        shift += 5;
      } while (chunk >= 32);
      return (value >>> 1) ^ -(value & 1);
    }
    const points = [];
    let lat = 0, lon = 0;
    while (offset < encoded.length) {
      lat += delta();
      lon += delta();
      points.push([lat / 1e5, lon / 1e5]);
    }
    return points;
  }

  function rings(part) {
    return part.decoded ??= part.rings.map(decodeRing);
  }

  function contains(part, lat, lon) {
    const [west, south, east, north] = part.bounds;
    if (lon < west || lon > east || lat < south || lat > north) return false;
    // Even-odd across the closed outer ring and any holes (e.g. independent cities).
    let inside = false;
    for (const ring of rings(part)) {
      for (let i = 1; i < ring.length; i++) {
        const [y, x] = ring[i - 1], [nextY, nextX] = ring[i];
        if ((y > lat) !== (nextY > lat) && lon < x + (lat - y) * (nextX - x) / (nextY - y)) {
          inside = !inside;
        }
      }
    }
    return inside;
  }

  function createIndex({ polygons, meanLandDegrees }, cellDegrees) {
    // Use the visible map cell size, independent of the check-in save policy.
    const cellArea = cellDegrees ** 2;
    const countyCap = Math.round(meanLandDegrees.county / cellArea / 100);
    const stateCap = Math.round(meanLandDegrees.state / cellArea / 1000);
    const byDegree = new Map();
    const byID = new Map();
    for (const part of polygons) {
      if (!byID.has(part.id)) byID.set(part.id, []);
      byID.get(part.id).push(part);
      if (part.id.length !== 5) continue;
      const [west, south, east, north] = part.bounds.map(Math.floor);
      for (let y = south; y <= north; y++) {
        for (let x = west; x <= east; x++) {
          const key = y * 360 + x;
          if (!byDegree.has(key)) byDegree.set(key, []);
          byDegree.get(key).push(part);
        }
      }
    }

    function layer(counts, cap) {
      // All saved visits set the scale, even when the leading region is offscreen.
      const maximum = Math.min(cap, Math.max(0, ...counts.values()));
      const parts = [];
      for (const [id, count] of counts) {
        const mix = count >= maximum ? 1 : Math.log(count) / Math.log(maximum);
        byID.get(id).forEach((part, i) => {
          parts.push({ id: id + '-' + i, count, mix, rings: rings(part) });
        });
      }
      return { cap, maximum, parts };
    }

    function summarize(points) {
      const counties = new Map(), states = new Map(), dots = new Map();
      for (const [lat, lon] of points) {
        const nearby = byDegree.get(Math.floor(lat) * 360 + Math.floor(lon));
        const county = nearby?.find(part => contains(part, lat, lon));
        if (!county) {
          // Keep a representative dot per small area outside Census coverage.
          dots.set(Math.floor(lat * 20) + ',' + Math.floor(lon * 20), [lat, lon]);
          continue;
        }
        const state = county.id.slice(0, 2);
        counties.set(county.id, (counties.get(county.id) || 0) + 1);
        states.set(state, (states.get(state) || 0) + 1);
      }
      return { county: layer(counties, countyCap), state: layer(states, stateCap), dots: [...dots.values()] };
    }
    return { summarize };
  }

  const api = {
    createIndex,
    // Keep the index local to this context, retaining no journal points.
    loadJSON(text, cellDegrees) {
      const index = createIndex(JSON.parse(text), cellDegrees);
      api.summarizeJSON = points => JSON.stringify(index.summarize(points));
    },
    level(zoom) { return zoom <= 5.5 ? 'state' : zoom <= 9.5 ? 'county' : 'cell'; },
    weights(zoom) {
      const cell = Math.max(0, Math.min(1, zoom - 9));
      const state = Math.max(0, Math.min(1, 6 - zoom));
      // A cell is about four CSS pixels wide at Leaflet zoom 13.
      const centers = cell * Math.max(0, Math.min(1, (13.5 - zoom) * 1.5));
      return { cell, centers, county: 1 - cell - state, state, dots: 1 - cell };
    },
  };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else globalThis.RegionHeat = api;
})();

(function (root) {
  'use strict';
  const RADIUS_METERS = 45.72, SPREAD_DEGREES = 50, ZOOM = 12;
  const cardinal = { N: 0, NNE: 22.5, NE: 45, ENE: 67.5, E: 90, ESE: 112.5, SE: 135, SSE: 157.5,
    S: 180, SSW: 202.5, SW: 225, WSW: 247.5, W: 270, WNW: 292.5, NW: 315, NNW: 337.5 };

  function headings(value) {
    if (Array.isArray(value)) return [...new Set(value.flatMap(headings))].sort((a, b) => a - b);
    if (typeof value === 'number') return Number.isFinite(value) && value >= 0 && value <= 360 ? [value % 360] : [];
    if (typeof value !== 'string') return [];
    const text = value.trim().toUpperCase();
    if (!text) return [];
    if (text.startsWith('[')) { try { return headings(JSON.parse(text)); } catch { return []; } }
    if (/[;,|]/.test(text)) return headings(text.split(/[;,|]/));
    if (Object.prototype.hasOwnProperty.call(cardinal, text)) return [cardinal[text]];
    if (/^\d+(\.\d+)?°?$/.test(text)) return headings(Number(text.replace('°', '')));
    return [];
  }

  class Reader {
    constructor(bytes) { this.bytes = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes); this.pos = 0; }
    get end() { return this.pos >= this.bytes.length; }
    varint() {
      let n = 0, shift = 0;
      for (let i = 0; i < 10; i++) {
        if (this.end) throw new Error('Incomplete camera direction tile.');
        const b = this.bytes[this.pos++]; n += (b & 127) * 2 ** shift;
        if (b < 128) return n;
        shift += 7;
      }
      throw new Error('Invalid camera direction tile.');
    }
    take(length) {
      if (!Number.isSafeInteger(length) || length < 0 || this.pos + length > this.bytes.length) throw new Error('Incomplete camera direction tile.');
      const bytes = this.bytes.subarray(this.pos, this.pos + length); this.pos += length; return bytes;
    }
    block() { return this.take(this.varint()); }
    skip(wire) {
      if (wire === 0) this.varint();
      else if (wire === 1) this.take(8);
      else if (wire === 2) this.block();
      else if (wire === 5) this.take(4);
      else throw new Error('Unsupported camera direction tile.');
    }
  }
  // JavaScriptCore has no TextDecoder. This also validates malformed UTF-8.
  const string = bytes => decodeURIComponent(Array.from(bytes, b => `%${b.toString(16).padStart(2, '0')}`).join(''));
  const packed = bytes => { const r = new Reader(bytes), result = []; while (!r.end) result.push(r.varint()); return result; };
  const signed = n => n % 2 ? -(Math.floor(n / 2) + 1) : n / 2;
  function value(bytes) {
    const r = new Reader(bytes); let result;
    while (!r.end) {
      const tag = r.varint(), field = Math.floor(tag / 8), wire = tag % 8;
      if (field === 1 && wire === 2) result = string(r.block());
      else if ((field === 2 && wire === 5) || (field === 3 && wire === 1)) {
        const bytes = r.take(field === 2 ? 4 : 8), view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        result = field === 2 ? view.getFloat32(0, true) : view.getFloat64(0, true);
      } else if ([4, 5, 6, 7].includes(field) && wire === 0) {
        const n = r.varint(); result = field === 7 ? Boolean(n) : field === 6 ? signed(n) : n;
      } else r.skip(wire);
    }
    return result;
  }
  function feature(bytes, keys, values, extent, z, x, y, country, index) {
    const r = new Reader(bytes); let id, tags = [], geometry = [], type = 0;
    while (!r.end) {
      const tag = r.varint(), field = Math.floor(tag / 8), wire = tag % 8;
      if (field === 1 && wire === 0) id = r.varint();
      else if (field === 2 && wire === 2) tags = packed(r.block());
      else if (field === 3 && wire === 0) type = r.varint();
      else if (field === 4 && wire === 2) geometry = packed(r.block());
      else r.skip(wire);
    }
    if (type !== 1 || geometry.length < 3 || geometry[0] % 8 !== 1 || Math.floor(geometry[0] / 8) < 1) return null;
    const properties = Object.create(null);
    if (tags.length % 2) throw new Error('Invalid camera direction properties.');
    for (let i = 0; i < tags.length; i += 2) {
      if (tags[i] >= keys.length || tags[i + 1] >= values.length) throw new Error('Invalid camera direction properties.');
      properties[keys[tags[i]]] = values[tags[i + 1]];
    }
    let directions = headings(properties.directions);
    if (!directions.length) directions = headings(properties.direction);
    if (!directions.length) directions = headings(properties.directionCardinal);
    if (!directions.length) return null;
    const px = signed(geometry[1]), py = signed(geometry[2]), n = 2 ** z;
    const lon = (x + px / extent) / n * 360 - 180;
    const lat = Math.atan(Math.sinh(Math.PI * (1 - 2 * (y + py / extent) / n))) * 180 / Math.PI;
    const key = properties.osmId ?? id ?? `${z}/${x}/${y}/${index}`;
    return { id: `${country}:${properties.osmType || 'node'}/${key}`, lat, lon, directions };
  }
  function parseTile(bytes, z, x, y, country = 'us') {
    const r = new Reader(bytes), result = [];
    while (!r.end) {
      const tag = r.varint();
      if (tag !== 26) { r.skip(tag % 8); continue; }
      const layer = new Reader(r.block()), keys = [], values = [], features = [];
      let name = '', extent = 4096;
      while (!layer.end) {
        const tag = layer.varint(), field = Math.floor(tag / 8), wire = tag % 8;
        if (field === 1 && wire === 2) name = string(layer.block());
        else if (field === 2 && wire === 2) features.push(layer.block());
        else if (field === 3 && wire === 2) keys.push(string(layer.block()));
        else if (field === 4 && wire === 2) values.push(value(layer.block()));
        else if (field === 5 && wire === 0) extent = layer.varint();
        else layer.skip(wire);
      }
      if (name !== 'cameras') continue;
      if (!Number.isSafeInteger(extent) || extent <= 0) throw new Error('Invalid camera direction tile extent.');
      features.forEach((bytes, i) => { const aim = feature(bytes, keys, values, extent, z, x, y, country, i); if (aim) result.push(aim); });
    }
    return result;
  }
  function tiles(bounds) {
    if (![bounds.west, bounds.south, bounds.east, bounds.north].every(Number.isFinite) || bounds.west < -180 || bounds.east > -50 || bounds.south < 15 || bounds.north > 84 || bounds.east < bounds.west || bounds.north < bounds.south) return [];
    const n = 2 ** ZOOM;
    const tx = lon => Math.max(0, Math.min(n - 1, Math.floor((lon + 180) / 360 * n)));
    const ty = lat => { const r = Math.max(-85.051128, Math.min(85.051128, lat)) * Math.PI / 180; return Math.max(0, Math.min(n - 1, Math.floor((1 - Math.asinh(Math.tan(r)) / Math.PI) / 2 * n))); };
    const left = tx(bounds.west), right = tx(bounds.east), top = ty(bounds.north), bottom = ty(bounds.south);
    if (right < left || (right - left + 1) * (bottom - top + 1) > 16) return [];
    const countries = bounds.north >= 41 ? ['us', 'ca'] : ['us'], result = [];
    for (const country of countries) for (let x = left; x <= right; x++) for (let y = top; y <= bottom; y++) {
      result.push({ country, z: ZOOM, x, y, key: `${country}/${ZOOM}/${x}/${y}` });
    }
    return result;
  }
  function cone(aim, heading) {
    const r = Math.PI / 180, lat = aim.lat * r, lon = aim.lon * r, distance = RADIUS_METERS / 6371000;
    const points = [[aim.lat, aim.lon]];
    for (let i = 0; i <= 8; i++) {
      const bearing = (heading - SPREAD_DEGREES / 2 + SPREAD_DEGREES * i / 8) * r;
      const latitude = Math.asin(Math.sin(lat) * Math.cos(distance) + Math.cos(lat) * Math.sin(distance) * Math.cos(bearing));
      const longitude = lon + Math.atan2(Math.sin(bearing) * Math.sin(distance) * Math.cos(lat), Math.cos(distance) - Math.sin(lat) * Math.sin(latitude));
      points.push([latitude / r, longitude / r]);
    }
    points.push(points[0]); return points;
  }
  // JSON entry points keep the system JavaScriptCore bridge small and typed.
  const api = { RADIUS_METERS, SPREAD_DEGREES, headings, parseTile, tiles, cone,
    parseTileJSON: (...args) => JSON.stringify(parseTile(...args)), tilesJSON: b => JSON.stringify(tiles(b)) };
  if (typeof module !== 'undefined') module.exports = api;
  else root.CameraDirections = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);

'use strict';

// Attached to the existing map; journal cells and live location stay independent.
window.attachPrivacyMap = function (map, currentLocation, stopFollowing) {
  const R = window.PrivacyRouting;
  const byId = id => document.getElementById(id);
  const cameraLayer = L.layerGroup().addTo(map), routeLayer = L.layerGroup().addTo(map);
  const aimLayer = L.layerGroup().addTo(map), aimTiles = new Map();
  let aimRequest, aimPending = false, aimKey = '';
  let nearbyRequest, routeRequest, nearbyKey = '', nearbyAt = 0, cameraTimer, nearbyPending = false;
  let nearbyCenter, nearbyCameras = [], nearbyRadius;
  let points = [], trips = [], selected = 0, routeSource = '';
  const status = message => { byId('route-status').textContent = message; };
  const options = () => ({ avoidCameras: byId('avoid-cameras').checked, avoidTolls: byId('avoid-tolls').checked, avoidDirt: byId('avoid-dirt').checked });
  async function drawCameraAim(force = false) {
    if (!window.CameraDirections || !map.getBounds || !map.getZoom) return;
    if (!byId('show-cameras').checked || !byId('show-camera-aim').checked) { aimRequest?.abort(); aimPending = false; aimKey = ''; aimLayer.clearLayers(); byId('camera-aim-status').textContent = ''; return; }
    if (map.getZoom() < 12) { aimRequest?.abort(); aimPending = false; aimKey = ''; aimLayer.clearLayers(); byId('camera-aim-status').textContent = 'Zoom in to see mapped camera aim.'; return; }
    const bounds = map.getBounds(), D = window.CameraDirections;
    const box = { south: bounds.getSouth(), west: bounds.getWest(), north: bounds.getNorth(), east: bounds.getEast() };
    const tiles = D.tiles(box), key = tiles.map(t => t.key).join('|');
    if (!force && aimPending && key === aimKey) return;
    aimRequest?.abort(); const request = aimRequest = new AbortController();
    aimPending = true; aimKey = key;
    try {
      const aims = new Map();
      for (const tile of tiles) {
        let cached = aimTiles.get(tile.key);
        if (force || !cached || Date.now() - cached.at >= 3600000) {
          const response = await fetch(`https://tiles.dontgetflocked.com/cameras-${tile.country}-hourly/${tile.z}/${tile.x}/${tile.y}.mvt`,
            { signal: AbortSignal.any([request.signal, AbortSignal.timeout(10000)]) });
          if (![200, 204, 404].includes(response.status)) throw new Error('Camera aim details unavailable.');
          const bytes = response.status === 200 ? await response.arrayBuffer() : new ArrayBuffer(0);
          if (bytes.byteLength > 6000000) throw new Error('Camera direction tile is too large.');
          cached = { at: Date.now(), aims: D.parseTile(bytes, tile.z, tile.x, tile.y, tile.country) };
          if (aimTiles.size >= 64) aimTiles.delete(aimTiles.keys().next().value);
          aimTiles.set(tile.key, cached);
        }
        for (const aim of cached.aims) aims.set(aim.id, aim);
      }
      if (request.signal.aborted) return;
      aimLayer.clearLayers();
      for (const aim of aims.values()) for (const heading of aim.directions) {
        L.polygon(D.cone(aim, heading), { color: '#c16c32', weight: 1, fillOpacity: 0.25, interactive: false }).addTo(aimLayer);
      }
      byId('camera-aim-status').textContent = 'Cones show approximate mapped aim (150 ft, 50°). Actual visibility varies.';
    } catch {
      if (!request.signal.aborted) { aimLayer.clearLayers(); byId('camera-aim-status').textContent = 'Camera aim details unavailable. Camera locations and routing still work.'; }
    } finally {
      if (aimRequest === request) aimPending = false;
    }
  }
  function invalidate() {
    routeRequest?.abort(); routeLayer.clearLayers(); trips = []; byId('route-options').replaceChildren();
    byId('route-directions').replaceChildren(); status('Route changed. Choose Find route to calculate.');
  }
  function drawCameras(cameras) {
    cameraLayer.clearLayers();
    for (const c of cameras) {
      const popup = document.createElement('div');
      const title = document.createElement('strong'); title.textContent = c.brand; popup.append(title);
      if (c.operator) { const p = document.createElement('p'); p.textContent = c.operator; popup.append(p); }
      const link = document.createElement('a'); link.href = c.id.startsWith('index:')
        ? `https://www.openstreetmap.org/?mlat=${c.lat}&mlon=${c.lon}#map=19/${c.lat}/${c.lon}` : `https://www.openstreetmap.org/${c.id}`;
      link.textContent = 'View camera on OpenStreetMap'; link.target = '_blank'; link.rel = 'noopener'; popup.append(link);
      L.circleMarker([c.lat, c.lon], { radius: 6, color: '#a34c30', fillOpacity: 0.85 }).bindPopup(popup).addTo(cameraLayer);
    }
  }
  async function nearby(force = false) {
    if (!byId('show-cameras').checked) { nearbyRequest?.abort(); cameraLayer.clearLayers(); byId('camera-status').textContent = ''; return; }
    if (!force && nearbyPending) return;
    const here = currentLocation();
    if (!here) { byId('camera-status').textContent = 'Allow location to find nearby cameras.'; return; }
    const miles = Number(byId('camera-radius').value), key = `${here.lat.toFixed(3)},${here.lon.toFixed(3)},${miles}`;
    if (!force && nearbyCenter && nearbyRadius === miles && Date.now() - nearbyAt < 600000 && R.distance(here, nearbyCenter) < miles * R.METERS_PER_MILE * 0.2) {
      const cameras = nearbyCameras.filter(c => R.distance(here, c) <= miles * R.METERS_PER_MILE);
      drawCameras(cameras); byId('camera-status').textContent = `${cameras.length} mapped ALPR cameras within ${miles} miles · ${nearbyCameras.source || 'OpenStreetMap / Overpass'} (cached up to 10 minutes).`; return;
    }
    if (!force && key === nearbyKey && Date.now() - nearbyAt < 600000) return;
    nearbyKey = key; nearbyRequest?.abort();
    const request = nearbyRequest = new AbortController();
    nearbyPending = true;
    byId('camera-status').textContent = 'Loading mapped cameras…';
    try {
      const all = await R.cameras(R.bounds([here], miles * R.METERS_PER_MILE * 1.25), AbortSignal.any([request.signal, AbortSignal.timeout(35000)]));
      if (request !== nearbyRequest || request.signal.aborted) return;
      nearbyCenter = here; nearbyRadius = miles; nearbyCameras = all; nearbyAt = Date.now();
      const cameras = all.filter(c => R.distance(here, c) <= miles * R.METERS_PER_MILE);
      drawCameras(cameras);
      byId('camera-status').textContent = `${cameras.length} mapped ALPR cameras within ${miles} miles · ${all.source || 'OpenStreetMap / Overpass'} · ${new Date().toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}`;
    } catch (e) {
      if (request.signal.aborted) return;
      nearbyKey = ''; cameraLayer.clearLayers(); byId('camera-status').textContent = e.message || 'Camera lookup failed. Retry.';
    } finally { if (request === nearbyRequest) nearbyPending = false; }
  }
  function drawRoute() {
    routeLayer.clearLayers();
    trips.forEach((t, i) => {
      const line = L.polyline(t.shape.map(p => [p.lat, p.lon]), { color: i === selected ? '#345d79' : '#909c9f', weight: i === selected ? 6 : 4, opacity: 0.85 }).addTo(routeLayer);
      line.on('click', () => { selected = i; drawRoute(); });
      if (i !== selected) return;
      // A handle on each leg inserts a new via point at its correct route position.
      if (points.length < 12) t.legs.forEach((leg, legIndex) => {
        const p = leg.shape[Math.floor(leg.shape.length / 2)];
        handle(p, '+', 'Drag to change route', coordinate => points.splice(legIndex + 1, 0, coordinate));
      });
    });
    drawPointHandles();
    byId('route-options').replaceChildren();
    trips.forEach((t, i) => {
      const button = document.createElement('button'); button.type = 'button'; button.setAttribute('aria-pressed', String(i === selected));
      button.textContent = `${i + 1}: ${t.miles.toFixed(1)} mi · ${Math.round(t.seconds / 60)} min`;
      button.onclick = () => { selected = i; drawRoute(); }; byId('route-options').append(button);
    });
    const trip = trips[selected];
    byId('route-directions').replaceChildren();
    trip.instructions.forEach(text => { const li = document.createElement('li'); li.textContent = text; byId('route-directions').append(li); });
    status(`${options().avoidCameras ? `Avoids known camera buffers (80 m) using ${routeSource}.` : 'Camera avoidance is off.'} Drag + handles to change the route.${trip.roadWarning ? ' The provider reports a toll or unpaved road on this route; review directions.' : ''}`);
  }
  function drawPointHandles() {
    points.forEach((p, i) => handle(p, i === 0 ? 'A' : i === points.length - 1 ? 'B' : String(i), 'Drag route point', coordinate => { points[i] = coordinate; }));
  }
  function handle(p, label, title, update) {
    const marker = L.marker([p.lat, p.lon], { draggable: true, title, icon: L.divIcon({ className: 'route-handle', html: label, iconSize: [30, 30], iconAnchor: [15, 15] }) }).addTo(routeLayer);
    marker.on('dragstart', () => { stopFollowing(); routeRequest?.abort(); });
    marker.on('dragend', () => {
      const c = marker.getLatLng(); update({ lat: c.lat, lon: c.lng, isDragged: true });
      byId('route-from').value = `${points[0].lat.toFixed(5)}, ${points[0].lon.toFixed(5)}`;
      const last = points.at(-1); byId('route-to').value = `${last.lat.toFixed(5)}, ${last.lon.toFixed(5)}`;
      void calculate(false);
    });
  }
  async function calculate(fit = true) {
    routeRequest?.abort(); const request = routeRequest = new AbortController();
    routeLayer.clearLayers(); trips = []; byId('route-options').replaceChildren(); byId('route-directions').replaceChildren();
    drawPointHandles();
    status('Finding routes with your avoidance settings…');
    try {
      const result = await R.plan(points, options(), AbortSignal.any([request.signal, AbortSignal.timeout(90000)]));
      if (request !== routeRequest || request.signal.aborted) return;
      trips = result.trips; routeSource = result.cameraSource; selected = 0; stopFollowing(); drawRoute();
      if (byId('show-cameras').checked && options().avoidCameras) {
        nearbyRequest?.abort(); drawCameras(result.cameras);
        byId('camera-status').textContent = `${result.cameras.length} mapped cameras in the route search area · ${result.cameraSource}.`;
      }
      if (fit) map.fitBounds(L.latLngBounds(trips[selected].shape.map(p => [p.lat, p.lon])).pad(0.15));
    } catch (e) { if (!request.signal.aborted) status(e.message || 'Route service unavailable. Retry.'); }
  }
  let searchRequest, lastSearchAt = 0;
  async function resolve(text, name, signal) {
    if (!text.trim() || /^current location$/i.test(text.trim())) {
      const here = currentLocation(); if (!here) throw new Error('Allow location or enter a start address.'); return here;
    }
    const parts = text.split(',').map(s => Number(s.trim()));
    if (parts.length === 2 && R.valid({ lat: parts[0], lon: parts[1] })) return { lat: parts[0], lon: parts[1] };
    // Explicit submit only; no autocomplete. Nominatim permits at most one request per second.
    const wait = Math.max(0, 1100 - (Date.now() - lastSearchAt));
    if (wait) await new Promise(resolve => setTimeout(resolve, wait));
    signal.throwIfAborted(); lastSearchAt = Date.now();
    const response = await fetch(`https://nominatim.openstreetmap.org/search?format=jsonv2&limit=1&q=${encodeURIComponent(text)}`, { signal });
    if (!response.ok) throw new Error('Address lookup unavailable. Try coordinates (latitude, longitude).');
    const data = await response.json(); if (!data.length) throw new Error(`${name} address not found. Try a fuller address.`);
    return { lat: Number(data[0].lat), lon: Number(data[0].lon) };
  }
  byId('route-form').addEventListener('submit', async e => {
    const previous = points.slice();
    e.preventDefault(); invalidate(); searchRequest?.abort(); const request = searchRequest = new AbortController(); status('Looking up addresses…');
    try {
      const signal = AbortSignal.any([request.signal, AbortSignal.timeout(20000)]);
      const from = await resolve(byId('route-from').value, 'Start', signal);
      const to = await resolve(byId('route-to').value, 'Destination', signal);
      if (request.signal.aborted) return;
      if (previous[0]?.lat === from.lat && previous[0]?.lon === from.lon) from.isDragged = previous[0].isDragged;
      if (previous.at(-1)?.lat === to.lat && previous.at(-1)?.lon === to.lon) to.isDragged = previous.at(-1).isDragged;
      points = [from, ...previous.slice(1, -1), to]; await calculate();
    } catch (error) { if (!request.signal.aborted) status(error.message); }
  });
  for (const id of ['route-from', 'route-to', 'avoid-cameras', 'avoid-tolls', 'avoid-dirt']) byId(id).addEventListener('input', () => {
    searchRequest?.abort(); if (id === 'route-from' || id === 'route-to') points = []; invalidate();
  });
  byId('route-reverse').onclick = () => {
    searchRequest?.abort();
    const from = byId('route-from'), to = byId('route-to'); [from.value, to.value] = [to.value, from.value];
    if (points.length >= 2) { points.reverse(); void calculate(); } else invalidate();
  };
  byId('route-clear').onclick = () => { searchRequest?.abort(); points = []; invalidate(); status('Route cleared.'); };
  byId('route-here').onclick = () => { byId('route-from').value = 'Current location'; points = []; searchRequest?.abort(); invalidate(); };
  byId('show-cameras').onchange = () => { void nearby(true); void drawCameraAim(); };
  byId('show-camera-aim').onchange = () => void drawCameraAim();
  byId('camera-radius').onchange = () => void nearby(true);
  byId('camera-refresh').onclick = () => { void nearby(true); void drawCameraAim(true); };
  if (typeof map.on === 'function') map.on('moveend', () => void drawCameraAim());
  return { locationChanged() {
    if (cameraTimer) return;
    cameraTimer = setTimeout(() => { cameraTimer = null; void nearby(); }, 1200);
  } };
};

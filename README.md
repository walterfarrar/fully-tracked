# Fully Tracked

A personal life and health journal that stays on this computer. No account and no API key.

## Run

Requires Node.js 22 or newer.

```bash
npm install
npm start
```

Open http://127.0.0.1:3847

Entries are stored in `data/journal.sqlite`. That folder is gitignored. Nothing private is seeded.

## Web preview

GitHub Pages serves the files in `public/` as a browser preview of this UI. The product direction is a native iOS app. The preview page loads without the local server, so saving entries needs `npm start`.

## Entries

One search box matches type names and text fields across every entry, newest first.

| Type | How it is logged | Fields |
| --- | --- | --- |
| Check-in | Automatic at the chosen interval, or when you tap Check in now | time, latitude, longitude, accuracy in meters, source `device` |
| Meal | Manual | time, what you ate |
| Water | Manual | time, milliliters |
| Bathroom | Manual | time, stool or urine, optional Bristol scale 1–7 for stool, optional note |
| Life event | Manual | time, title, description |
| Mood | Manual | time, score 1–5, optional note |
| Sleep | Manual | time, hours slept, optional note |
| Steps | Not typed. A daily total from Apple Health, source `apple-health` | day, step count |

Every entry has a stable id, a type, when it happened (`occurredAt`), and when it was saved (`savedAt`).

## Location

Location is the coordinate saved with a check-in, rather than a separate travel history. The native iOS app saves automatic location check-ins only after the chosen interval has elapsed, plus a one-time check-in when requested. It does not save trip routes or arrival/departure records. Motion activity summaries do not contain coordinates. Places visited are counted from the place names on check-ins.

Automatic checks keep running on the chosen interval, including while the phone stays in one grid cell. A check in the same cell as the last saved check-in is not saved until about an hour has passed. A check in a different cell is saved. Leaving a cell does not start the interval over: the next check is the one already scheduled. Manual Check in now bypasses these limits. The map splits each of those save cells into four and draws only the quarters that contain a saved check-in. GPS drift across a save-cell boundary can still produce extra saves.

On the first launch of the updated iOS app, a one-time cleanup deletes old trip points and arrival/departure records, along with cached place coordinates that no remaining entry needs. Interval check-ins (including those triggered by significant changes), manual check-ins, and other journal entries are preserved. Failed cleanups retry on the next launch.

On iOS, Always location access and background location updates support check-ins while the phone is locked. The interval is a minimum gap between automatic saves, not a guaranteed background timer: late or missing system readings can leave gaps. Returning to the foreground reasserts tracking. The map starts near the latest known location and requests a fresh foreground reading without saving an extra check-in. It shows the ages of the latest location and last saved check-in separately.

Live map fixes notify only the visible map. The saved grid is computed separately from live camera updates. Location lookups fetch the needed record instead of loading the full journal. Motion batches and Health step journal writes run in utility tasks with their own SwiftData contexts; unchanged step totals are left untouched. Automatic insight refreshes run only while Analyze is selected.

Native iOS checks default to every 30 minutes; the browser preview defaults to 10 minutes. The local web server also enforces a 5-minute minimum between automatic location saves. Manual check-ins are unrestricted. This is not a second-by-second track.

Location tracking is always on. It is the default, it is remembered, and it starts by itself whenever the app runs. The first reading asks for location permission once. After that, check-ins repeat on the interval with no extra taps and no typed coordinates.

The check-in timer is not paused when the tab is in the background. While the app is running it requests a screen wake lock so the page is less likely to be suspended. A fully quit browser has no GPS. This app does not record check-ins after the browser process is gone, and it does not run a background service to do that. No check-in is invented.

## Charts

Days are this computer's local calendar. Switch between the last 7 days and the last 30 days, including today. A chart is empty when that range has none of its entries.

- **Water:** daily total milliliters
- **Meals:** daily count, not calories
- **Mood:** daily average of the 1–5 scores
- **Sleep:** daily hours, adding together every sleep entry logged that day
- **Steps:** daily step count from Apple Health. A day with no stored total is left blank. This page does not draw a sample number.

Days in a range that has some data but nothing on that day show 0 for water and meals. Mood and sleep leave a gap, because no score or no logged sleep is not a zero.

The steps chart stays empty until a real daily total is stored. This browser cannot read HealthKit, and the app will not invent a count or label a sample as Apple Health.

## Apple Health steps

HealthKit does not run in this browser or on this Linux machine. The web page only shows step totals that were actually saved. Until then, the trends screen says why it is empty.

To record real steps you need an iOS app with the HealthKit capability. The app's entitlement is `com.apple.developer.healthkit`. Its Info.plist needs `NSHealthShareUsageDescription`, explaining that the app reads the user's own steps. The user must allow read access to Steps in the system prompt. The app reads with `HKStatisticsCollectionQuery`, asking for the cumulative step sum for each day. It does not request write access. Background delivery is out of scope.

The read happens once each time that iOS app opens, then about every 30 minutes while it stays open. It is not a second-by-second stream, and it stops when the app is closed. The web page asks its reader on that same schedule and always gets "not available" here, without saving anything.

`health/steps-reader.js` states that contract. It does not query HealthKit.

## Map

The iPhone map uses MapLibre Native with OpenFreeMap vector tiles. Its dark background and outlined roads keep streets visible over saved check-in colors. Follow Me, saved locations and Drive use a tilted view to show 3D buildings up close where tile coverage allows. Drag vertically with two fingers to adjust the tilt. Route overviews open flat. The browser preview uses Leaflet with OpenStreetMap tiles. The map centers on the current location even before the first saved check-in.

Zoom out to see saved check-ins by U.S. county, then by state. Each layer scales to the highest check-in count in your history, up to **8,794 per county** or **55,293 per state**. The legend shows the current maximum. A plus sign means the scale has reached its limit. Panning keeps colors consistent, and logarithmic shading keeps infrequent visits visible. Every saved check-in contributes to both totals. Zoom back in to see and clear individual cells. Drive mode keeps the cell view.

The caps use the estimated number of visible map cells covering the average region's land area, divided by 100 for counties and 1,000 for states. The boundary builder converts Census land area to square degrees at each county's latitude. The county average includes county equivalents in the 50 states and D.C. The state average uses the 50 states. The caps affect shading only.

The map matches coordinates locally against simplified [2025 U.S. Census boundaries](https://www.census.gov/geographies/mapping-files/2025/geo/carto-boundary-file.html). Points close to a border or coastline can be approximate. Dots represent check-ins outside the polygons. The browser loads the shared boundary file from the app, and iOS bundles it. See `ci/build-map-boundaries.py` to regenerate it.

Basemap requests cover the area on screen. The app draws check-in geometry from the local journal.

### Camera map and driving routes

On iPhone, **From** and **To** suggest place names, businesses, and addresses as you type. Results show address details and favor the selected start or current area. Tapping a result resolves that specific Apple Maps completion and retains its coordinates for routing and return trips. Editing the field clears its selection. Suggestions and place lookup need internet; routing still runs on the phone with downloaded roads.

Both fields share the last five selected or looked-up places, saved locally across app launches. Focus an empty, current-location, or already-selected field to choose a recent place before typing. Reselecting a place moves it to the top; different branches with the same name remain separate. **Clear recents** removes the saved list. The automatic current-location start is not added to recents, and recent selections work without another online lookup.

On iPhone, dragging a route handle keeps the viewport still and previews the route before release. Pointer updates coalesce every 250 ms; only one preview calculation runs at a time, with the latest pending point calculated next. Longer trips and camera detours can take longer. Finger positions snap to the nearest drivable road using Valhalla's zero-radius nearest-candidate search, with the normal 35 km search cutoff instead of requiring a drop within 30 m of a road. Both adjoining legs must meet at the same snapped stop. Releasing the handle commits the road position and moves the node onto that road. A temporary failed preview retains the last usable preview while dragging. U-turns at these points are permitted where legal. If the downloaded graph cannot route through the snapped stop, the app reports the failure and keeps the point available to move again. Long-press a numbered via point to remove it. Explicit non-dragged via coordinates retain the 30 m tolerance. The browser preview uses its hosted router on release and retains its 30 m tolerance.

**Camera aim cones** are on by default and can be hidden in the camera controls. At close zoom, the app loads recorded headings from [FlockHopper's detailed US/Canada map tiles](https://github.com/flockhopper3/deflock-data/blob/main/docs/map-architecture.md) for the viewed area. On iPhone, each mapped heading gets an approximate 80 m, 70° cone. Displayed cones, routing exclusions and encounter counts share exactly the same polygon geometry; roads behind or beside a camera outside its cone are not counted. Multiple headings produce multiple cones. Unknown or unavailable directions keep a camera marker and a full circular avoidance buffer. These are modeled footprints, not measured visibility. Native routing separately loads direction tiles for cameras encountered by candidate routes, even when cones are hidden. Every route segment is checked, so a pass behind a camera cannot conceal a later pass through its cone. Direction tiles are cached on the iPhone for offline reuse and refreshed hourly when online; areas not previously loaded need a connection for direction details. The browser preview retains its illustrative 150 ft, 50° cones and its separate public-service routing behavior.

Open **Drive** on iOS, or **Plan a drive** below the browser map. Mapped ALPR cameras (Flock and other brands) are shown within 2, 5, or 10 miles of the current location. Camera visibility is separate from camera avoidance. Routes support start/destination addresses or latitude/longitude, current-location start, reverse/return routing, alternate-route selection, written directions, toll avoidance, and unpaved-road avoidance. Drag the + handle on a route leg to insert a via point, or drag A/B/numbered handles to move existing points. At most 12 route points are supported. Changing an address or preference clears the old route. Routes and searches are kept in memory and never written to the journal.

On iPhone, tap **Drive** for a full-screen map with the bottom tabs hidden. The map tilts ahead of you and follows GPS position and course even without a destination. The camera looks up to 60 seconds ahead at your current speed. During navigation it aims at the next instruction if that comes sooner. In free drive it follows bends and favors a clear straight continuation through intersections, even when a numbered highway turns. Street names help distinguish similar branches on downloaded maps. If the road ends, reaches a T or splits without a clear continuation, the camera aims at the last verified point until movement shows which way you went. Drive refreshes the road ahead before it runs out and keeps using the current path through brief lookup gaps while your position and direction still agree. Without usable road geometry, the camera follows your GPS course. A nearer camera target does not shorten the check-in prediction. The upper-left ring shows minutes and seconds throughout the countdown, down to 0:00. It resets after each scheduled check, even when the same-cell rule skips a save. Tap the ring for a manual check-in. A full ring means a check-in is due, subject to an accurate location reading. The gear opens **Map settings** for camera display, sounds, toll/dirt preferences, the Be reasonable penalty, road downloads, and learned driving speeds. **Exit drive**, or switching Drive mode off in settings, restores the ordinary map and tabs and ends guidance.

While following the car, Drive keeps the blue marker just above the destination panel as it expands or collapses. The map rotates around the marker and eases into turns. It uses recent GPS speed and course to smooth motion between readings for up to 1.25 seconds and pauses animation when the camera settles or you pan away. Route calculations run separately from animation.

During the last minute before a scheduled check-in, Drive outlines the predicted map cell in orange. The estimate assumes your current speed. Navigation follows your planned route. In free drive, the phone follows bends in your current road using the selected offline road map or bundled Alabama road sections. It assumes you stay on that road. If it cannot confirm enough road ahead, it projects straight along your GPS course. When stopped, the outline stays on the current cell. It clears when the check is due or the phone lacks a usable reading. Only actual check-ins can change the saved grid.

In foreground Drive mode, the ring and automatic check use the same deadline. At that time, a reliable GPS measurement within half a second can be used immediately. Otherwise the app compares nearby readings on either side of the deadline when available. It saves the measured coordinates and measurement time. The animation and orange preview never supply a saved position. Ordinary location callbacks remain the fallback. GPS uncertainty, speed changes and turns can still put the check-in in a different cell.

The bottom **Where to?** search opens destination lookup and navigation. **Compare three routes** calculates a separate choice for **Fewest cameras** (zero mapped camera encounters when a usable candidate is found, otherwise the minimum found), **Be reasonable** (using the saved distance penalty), and **Ignore cameras**. All three use the same toll/dirt preferences and required stops. Identical road paths can be recommended by different policies. Any policy that cannot find a usable route shows its error while other choices remain available. Choose a route, then tap **Go**. Upcoming turns, distance to the turn, remaining distance, estimated arrival time, current speed, and available posted limits appear on screen. Pan to inspect the map, then tap **Recenter** to resume following. **End navigation** keeps drive mode open. Sustained off-route readings or driving against the route trigger recalculation through the remaining via points using the selected camera policy and road preferences; failed recalculations retain the route and show an error. Arrival is detected near the end of the route. Drive mode keeps the screen awake, pauses foreground GPS guidance and audio when the app leaves the foreground, and ends when leaving the Map tab. Existing background journal check-ins continue under their existing policy.

While the map is open, nearby cameras refresh as you move and are checked every ten minutes even when stationary. The shared online US/Canada index refreshes hourly; saved data is reused offline, and failed lookups retain already loaded markers with a status message. Driving alerts also work with camera markers hidden. A chime warns about a mapped camera footprint ahead, following upcoming route turns when navigating or GPS course when driving freely. A short shutter cue indicates entry into the same approximate directional zone used by routing, including a zone crossed between consecutive GPS fixes. Alerts do not repeat for stationary readings and rearm after leaving the area. **Map settings → Camera warning and shutter sounds** controls camera audio separately from spoken directions. These cues estimate exposure from crowdsourced geometry; they cannot detect or confirm an actual camera capture.

Driving arrival estimates use posted speed limits from the downloaded graph where available. **Both route navigation and free drive** show two equally sized boxes at the top: GPS speed on the left and a posted speed-limit sign on the right, in mph. The speed box is green at or below the limit. From 0 to 10 mph over, it blends evenly from green through yellow and orange to red. It stays red from 10 mph over and stays white when the speed or limit is unknown. While a fresh lookup runs, a recent sign can remain visible across highway GPS updates up to two seconds apart when movement and heading still agree with the road. Missing limits show a dash rather than substituting a routing speed or guessing a legal limit. A status message explains unavailable road data, and Map settings shows the lookup/route metadata status.

Route limits come from the local engine's `trace_attributes` API. A failed edge walk retries map matching; returned geometry must follow the same route within 2 m before its limits can be used. Equivalent shapes with different vertex counts are accepted. Metadata failures are reported instead of silently dropping every limit. Free drive, and gaps in route metadata, use a short in-memory GPS window with the same local API to identify the current directed road edge and its posted limit. Responses request mph explicitly, so a 55 mph sign is not converted through rounded km/h. A verified live limit can repair missing route metadata only when its directed edge ID agrees with the current planned road. Neither lookup sends GPS coordinates to an external routing service.

In Alabama, **FHWA LIMIT** means the map lacks an explicit limit and the phone matched your travel to a section in the [Federal Highway Administration’s 2024 Highway Performance Monitoring System](https://datahub.transportation.gov/d/42um-tgh5). This free, bundled index works in both drive modes. It also works in free drive without a road download. For the best coverage, download and select **Alabama** under **Map settings → Road maps**. The phone checks movement, heading and road geometry and leaves the sign blank when the match is uncertain. Local street coverage is limited. FHWA reports the [predominant daytime automobile limit](https://highways.dot.gov/media/133501#page=102) for each section. Signs, temporary restrictions and school zones can differ. Follow posted signs. FHWA readings do not change route estimates or learned speeds.

The index was derived from U.S. DOT, Federal Highway Administration, Office of Highway Policy Information, [2024_HPMS_All.geojson v1](https://datahub.transportation.gov/api/views/42um-tgh5/files/4adc6967-ce30-434e-b02d-7393b97ee673?download=true) (2025, public domain). To regenerate it, run `python routing/build_speed_limits.py` with Python 3.10+, Shapely 2 and curl. The script caches public Alabama sections under `build/hpms`. The app uses the resulting file offline without an API key.

In both modes, accurate moving GPS samples teach a time-weighted average speed difference above/below the posted limit, separately for interstates/motorways, highways, dirt/unpaved roads, neighborhood roads, other local roads, and service roads. Learning skips weak/stale GPS, stopped readings, road changes, uncertain matches, and maneuver/roundabout samples. Route guidance and free-drive lookup share the same aggregates without double-counting samples. Known limits with no learned average use the limit itself; unknown or unlimited limits keep the router's original estimate. Learned differences adjust cruising time while retaining modeled delays. Camera tradeoff scoring continues to use distance. **Map settings → Learned driving speeds** shows the averages and provides **Reset learned speeds**. Only aggregate differences and sample durations are saved locally, not individual speeds or a navigation trail. This is not live traffic prediction. The browser preview retains its route-planning behavior.

Camera data comes from the [OpenStreetMap tags used by DeFlock](https://wiki.openstreetmap.org/wiki/DeFlock). Native US/Canada camera lookups download [FlockHopper's freely reusable hourly index](https://github.com/flockhopper3/deflock-data), about 1.3 MB before HTTP compression, and save it in Application Support for offline use. Online refreshes are attempted hourly; failed refreshes use the last verified download and display its saved date. The browser preview queries Overpass and uses the same index as a fallback. Native camera lookups outside US/Canada still need Overpass. Camera coverage is crowdsourced and may be incomplete, outdated, or incorrectly located. Unknown brands are labeled ALPR rather than Flock. Camera data © OpenStreetMap contributors, [ODbL](https://www.openstreetmap.org/copyright).

On iPhone, [Valhalla Mobile 0.6.6](https://github.com/Rallista/valhalla-mobile/tree/0.6.6) runs the Valhalla 3.9.2 engine against a downloaded road graph. **Map settings → Road maps** lists available regions, download sizes and dates, installed regions, selection, and removal. The app streams downloads to disk, checks file length and SHA-256 before installation, closes the engine before replacement/removal, and excludes downloaded data from iCloud backup. Camera data is saved alongside the first road-map download. Keep the app open while downloading; Wi-Fi is recommended. Separately built regions are selected individually rather than combined, so the selected region must cover the entire trip. A region includes routing data and available speed limits. The visible roads, labels and buildings load separately from OpenFreeMap and can disappear without service. Address search also requires internet.

Native routing has no 14-camera cap and sends no route request to the public Valhalla service. The app's local engine uses larger exclusion limits, and a spatial index tests every route segment against nearby direction-aware camera footprints. It first searches with the requested preferences, allowing up to 16 successive camera-area exclusion attempts per preference combination. If those overblock nearby roads, it independently tries up to 16 targeted road-edge exclusions per combination, placing exclusions on actual route segments inside camera zones. It also tries up to 24 waypoint-guided detours on nearby roads when needed. Every candidate is validated against the loaded camera zones. Internal steering points do not become user stops. It retains usable candidates and tries combinations of relaxed preferences, preferring fewer mapped camera encounters, then fewer unmet road preferences, then shorter travel time. Compromises appear as **Best available route** warnings; unavailable camera data is marked unverified. Toll and unpaved exclusions can still allow access to route endpoints. Required stops and dragged points remain mandatory in every attempt. A disconnected or missing road graph can still prevent routing. Alternatives, reverse routing, written directions, and dragged via points use the same local engine and validation. No route is silently relabeled as camera-avoiding, and this bounded search cannot guarantee finding every possible zero-camera route. The browser preview continues to use the public service's strict avoidance behavior and limits.

On iPhone, **Be reasonable** balances distance against camera exposure: **score = route miles + distinct mapped cameras × penalty miles**. The default is one mile per camera, adjustable from 0 to 20 miles in half-mile steps in Map settings. For example, an 8-mile route through two mapped cameras scores 10 miles at the default price; a 9-mile camera-free route wins, while an 11-mile camera-free route loses. Every distinct camera adds its full penalty, including overlapping cameras on the same road. ETAs remain estimated driving times and do not affect distance ranking except to break exact distance/exposure ties. The miles setting is saved separately from the former minutes setting; old time penalties are not silently reinterpreted as miles. Candidate searches favor distance and keep weighted camera costs, while still enforcing road access and requested toll/dirt preferences. This mode compares all retained candidates and probes camera detours around individual cameras, groups, and local bypasses. Changing a positive penalty rescales candidate ranking rather than changing the bounded discovery queries; zero skips camera detours. Unknown coverage is marked unverified. Fewest cameras retains camera-first ranking, and Ignore cameras keeps ordinary travel-time routing. The search finds the best score among its candidates, without guaranteeing the global minimum over every possible road path.

The browser preview retains hosted [Valhalla / FOSSGIS](https://valhalla.github.io/valhalla/start/introduction/) routing and its 14-camera/8-attempt constraints; native offline road graphs are not executed in a browser. Browser addresses go to Nominatim and route points to the public routing server. Native addresses go to Apple; native route points remain on the phone. No account or API key is needed in the app.

### Publishing and checking road regions

`routing/regions.json` defines the initial Alabama, Florida, Georgia, Mississippi, and Tennessee build recipes. `.github/workflows/offline-road-maps.yml` builds a selected region from Geofabrik OpenStreetMap extracts using Valhalla 3.9.2, tests the actual tar archive with twenty exclusion polygons, and publishes an immutable road archive plus checksum metadata. It updates the `offline-road-maps` release's `catalog.json`, which is the app's download catalog. Recipes only become available in the app after a successful build/publish. Packages stay below the release host's 2 GB per-file limit; larger regions need smaller build recipes. Do not combine graphs generated independently.

`.github/workflows/ios-offline-routing-check.yml` resolves the pinned Swift package, builds the app on a macOS runner, and runs native regression tests plus an actual local-engine route using the library's small Andorra fixture. It verifies that a request with twenty exclusion polygons succeeds locally. Test graphs are downloaded only for that workflow, not bundled into the distribution app. The local engine configuration and upstream MIT license are included in `FullyTracked/Resources/`.

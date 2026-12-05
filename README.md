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

While the latest reading stays in the grid cell of the last saved check-in, the next automatic check-in waits an hour, or the chosen interval when that interval is longer. Location updates keep arriving. As soon as a reading is outside that cell, the hourly wait ends and check-ins follow the chosen interval, measured from the last saved check-in. A same-cell skip does not keep the hourly wait in force after the cell changes. Manual Check in now bypasses these limits. The map splits each of those save cells into four and draws only the quarters that contain a saved check-in. GPS drift across a save-cell boundary can still produce extra saves.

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

The native app uses MapKit; the browser preview uses Leaflet with OpenStreetMap tiles. The map centers on the current location even before the first saved check-in. Historical cells remain independent of live location and planned routes.

Map images for the area on screen are loaded from OpenStreetMap. The journal itself stays in the local database.

### Camera map and driving routes

Open **Drive** on iOS, or **Plan a drive** below the browser map. Mapped ALPR cameras (Flock and other brands) are shown within 2, 5, or 10 miles of the current location. Camera visibility is separate from camera avoidance. Routes support start/destination addresses or latitude/longitude, current-location start, reverse/return routing, alternate-route selection, written directions, toll avoidance, and unpaved-road avoidance. Drag the + handle on a route leg to insert a via point, or drag A/B/numbered handles to move existing points. At most 12 route points are supported. Changing an address or preference clears the old route. Routes and searches are kept in memory and never written to the journal.

Camera data comes from the same [OpenStreetMap tags used by DeFlock](https://wiki.openstreetmap.org/wiki/DeFlock), queried through [Overpass](https://wiki.openstreetmap.org/wiki/Overpass_API), with [FlockHopper's freely reusable US/Canada hourly index](https://github.com/flockhopper3/deflock-data) as a fallback when Overpass is unavailable. The snapshot fallback only contains US/Canada cameras; the UI names the active source. The initial hourly index download is approximately 1.3 MB before HTTP compression and is cached in memory for an hour. Nearby results are reused for up to 10 minutes and refreshed after leaving their covered area. Camera coverage is crowdsourced and may be incomplete, outdated, or incorrectly located. Unknown brands are labeled ALPR rather than Flock. Camera data © OpenStreetMap contributors, [ODbL](https://www.openstreetmap.org/copyright).

[Valhalla / FOSSGIS](https://valhalla.github.io/valhalla/start/introduction/) supplies free, keyless demo routing. It excludes 80 m square camera buffers, toll roads, and unpaved roads according to the selected options. Toll and unpaved exclusions can still allow access to route endpoints. The planner checks returned geometry against all cameras in its queried area, requests detours around encountered cameras, and expands camera coverage when a detour leaves that area. It never falls back to an ordinary route labeled camera-avoiding. Dense camera coverage, endpoints inside a camera buffer, unavailable data, or public service limits can prevent a route. The free server limits exclusion polygon circumference to 10 km, so the planner supports at most 14 camera buffers per request and up to eight routing attempts; larger trips may need to be split. Alternative routes are shown only when the provider supplies them and they pass the same camera checks.

Overpass receives the queried area; snapshot downloads do not send location coordinates. Native address searches go to Apple, browser address searches to Nominatim, and routing sends route points and exclusion buffers to Valhalla. No account or API key is required. Browser geocoding happens only on explicit submit, at most once per second. Routing requests include an identifying `X-Client-Id` and are spaced at least 1.1 seconds apart within a calculation. Public services have availability and fair-use limits. Before publishing the app broadly, notify the FOSSGIS demo operator as requested in their documentation or configure a dedicated routing service.

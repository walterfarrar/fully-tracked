"""Rebuild public/us-boundaries.json with pyshp 2.3 and Shapely 2.1.

python ci/build-map-boundaries.py build/cb_2025_us_county_500k.zip
Source: https://www2.census.gov/geo/tiger/GENZ2025/shp/cb_2025_us_county_500k.zip
"""
import json
import math
from pathlib import Path
import sys

import shapefile
import shapely


def encode(ring):
    """Encoded polyline, latitude first, five decimal places."""
    result = []
    previous = [0, 0]
    for lon, lat in ring.coords:
        for axis, value in enumerate((lat, lon)):
            current = round(value * 100000)
            delta = current - previous[axis]
            previous[axis] = current
            number = delta * 2 if delta >= 0 else -delta * 2 - 1
            while number >= 32:
                result.append(chr(95 + (number & 31)))
                number >>= 5
            result.append(chr(63 + number))
    return "".join(result)


def layer(shapes, tolerance):
    # Simplify adjacent polygons together so shared borders stay identical.
    outlines = shapely.coverage_simplify(list(shapes.values()), tolerance)
    for code, outline in zip(shapes, outlines):
        for part in shapely.get_parts(outline):
            # Round bounds exactly like the encoded vertices, including half steps.
            yield dict(id=code, bounds=[round(n * 100000) / 100000 for n in part.bounds],
                       rings=[encode(r) for r in [part.exterior, *part.interiors]])


def land_degrees(land_m2, latitude):
    # The map grid has constant angular spacing. Estimate land in square
    # degrees using the WGS84 area scale at each county's centroid.
    phi = math.radians(latitude)
    e2 = 0.00669437999014
    square_meters = (math.radians(1) * 6378137) ** 2 * (1 - e2) * math.cos(phi) / (1 - e2 * math.sin(phi)**2)**2
    return land_m2 / square_meters


counties = {}
county_land = {}
with shapefile.Reader(sys.argv[1]) as reader:
    for item in reader.iterShapeRecords():
        code = item.record.GEOID
        counties[code] = shapely.geometry.shape(item.shape.__geo_interface__)
        # County equivalents include DC. Territories still render on the map.
        if int(item.record.STATEFP) < 60:
            county_land[code] = land_degrees(item.record.ALAND, counties[code].centroid.y)
counties = dict(sorted(counties.items()))
state_land = {}
for code, area in county_land.items():
    if code[:2] != "11":  # Exclude DC from the 50-state average.
        state_land[code[:2]] = state_land.get(code[:2], 0) + area
means = {"county": sum(county_land.values()) / len(county_land),
         "state": sum(state_land.values()) / len(state_land)}
states = {}
for code, county in counties.items():
    states.setdefault(code[:2], []).append(county)
states = {code: shapely.coverage_union_all(parts) for code, parts in states.items()}

output = Path(__file__).resolve().parents[1] / "public" / "us-boundaries.json"
with output.open("w", encoding="utf-8", newline="\n") as stream:
    # One polygon per line keeps updated datasets diffable.
    polygons = [*layer(counties, 0.0015), *layer(states, 0.009)]
    stream.write('{"meanLandDegrees":' + json.dumps(means) + ',"polygons":[\n')
    stream.write(",\n".join(json.dumps(p, separators=(",", ":")) for p in polygons) + "\n]}\n")

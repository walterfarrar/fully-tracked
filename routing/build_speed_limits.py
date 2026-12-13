"""Build the bundled FHWA 2024 HPMS section index. Requires Python 3.10+ and shapely 2.

Source: US DOT, Federal Highway Administration, Office of Highway Policy Information,
2024_HPMS_All.geojson v1, public domain. Only two-way inventory sections in Alabama.
"""
from collections import defaultdict
import json
import math
from pathlib import Path
import struct
import subprocess

from shapely import MultiLineString, line_merge

SOURCE = "https://datahub.transportation.gov/resource/42um-tgh5.json"
ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "build/hpms"
OUTPUT = ROOT / "FullyTracked/Resources/alabama-hpms-2024.bin"
PAGE = 25_000
CELL = 10_000  # microdegrees


def sections():
    CACHE.mkdir(parents=True, exist_ok=True)
    offset = 0
    while True:
        path = CACHE / f"alabama-{offset}.json"
        if not path.exists():
            temp = path.with_suffix(".part")
            subprocess.run(["curl", "-fsSLG", "--retry", "3", "--compressed", SOURCE,
                            "--data-urlencode", "$select=route_id,f_system,speed_limit,line",
                            "--data-urlencode", "$where=stateid=1 AND facility_type=2 AND speed_limit BETWEEN 5 AND 85",
                            "--data-urlencode", "$order=:id", "--data-urlencode", f"$limit={PAGE}",
                            "--data-urlencode", f"$offset={offset}", "-o", str(temp)], check=True)
            temp.replace(path)
        rows = json.loads(path.read_bytes())
        yield from rows
        if len(rows) < PAGE:
            break
        offset += PAGE


def segments(a, b):
    # A query only needs its cell and eight neighbors, even on long straight roads.
    x, y = a
    dx, dy = b[0] - x, b[1] - y
    count = max(1, math.ceil(max(abs(dx), abs(dy)) / CELL))
    for i in range(1, count + 1):
        u, v = x + round(dx * i / count), y + round(dy * i / count)
        if a != (u, v):
            col, row = (a[0] + u) // (2 * CELL), (a[1] + v) // (2 * CELL)
            yield (row * 65536 + col + 18000, a[0] - col * CELL, a[1] - row * CELL,
                   u - col * CELL, v - row * CELL)
        a = u, v


def build():
    groups = defaultdict(list)
    for section in sections():
        line = section["line"]
        if line["type"] != "LineString":
            raise ValueError("Unexpected HPMS geometry")
        key = (section["route_id"], int(section["f_system"]), int(section["speed_limit"]))
        groups[key].append(line["coordinates"])
    routes = {name: i for i, name in enumerate(sorted({k[0] for k in groups}))}
    records = []
    for (name, system, mph), lines in groups.items():
        # Merge only connected sections with identical limits. Reduce geometry
        # error to at most ~1.7 m and retain the exact ends of speed zones.
        merged = line_merge(MultiLineString(lines))
        for line in getattr(merged, "geoms", [merged]):
            points = [(round(x * 1e6), round(y * 1e6)) for x, y in line.simplify(0.000015).coords]
            for a, b in zip(points, points[1:]):
                records.extend((*s, routes[name], system, mph) for s in segments(a, b))
    if not records:
        raise ValueError("No speed limits found")
    # Sorted fixed-size records allow binary search directly in memory-mapped data.
    with OUTPUT.open("wb") as stream:
        stream.write(struct.pack("<4sI", b"HPM1", len(records)))
        for record in sorted(records):
            stream.write(struct.pack("<IhhhhHBB", *record))
    print(f"{len(routes)} routes, {len(records)} segments, {OUTPUT.stat().st_size} bytes")


if __name__ == "__main__":
    build()

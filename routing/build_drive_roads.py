"""Build the offline Drive preview graph from the Geofabrik OpenStreetMap extract.

Run with Python, osmium and shapely. Coordinates share the speed indexes' grid.
Keep intersections during simplification. Store one oriented record per segment
with its OSM way ID, road flags and speed tags in each direction.
"""
from collections import Counter
from pathlib import Path
import re
import struct
import sys
import zlib

import osmium
from shapely import LineString

from build_speed_limits import segments

RECORD = struct.Struct("<hhhhIBBBx")
CELL = struct.Struct("<III")
LINK, ONE_WAY, CIRCLE = 8, 16, 32
ROADS = {"motorway": 0, "trunk": 1, "primary": 1, "secondary": 1, "tertiary": 4,
         "residential": 3, "unclassified": 4, "living_street": 3, "service": 5,
         "track": 2, "road": 4}
DIRT = {"dirt", "ground", "gravel", "unpaved", "sand", "earth", "mud", "fine_gravel", "compacted"}


def flags(t):
    highway = t.get("highway", "")
    kind = ROADS.get(highway.removesuffix("_link"))
    if kind is None or t.get("area") == "yes" or t.get("service") in (
            "parking_aisle", "driveway", "drive-through", "emergency_access"):
        return None
    access = next((t[k] for k in ("motorcar", "motor_vehicle", "vehicle", "access") if k in t), None)
    if access in ("no", "private", "agricultural", "forestry"):
        return None
    if t.get("surface") in DIRT:
        kind = 2
    if highway.endswith("_link"):
        kind |= LINK
    if t.get("junction") == "roundabout":
        kind |= CIRCLE
    if t.get("oneway", "yes" if highway == "motorway" or kind & CIRCLE else "no") in ("yes", "true", "1", "-1"):
        kind |= ONE_WAY
    return kind


def speed(tags, direction):
    # 0 = absent, 255 = explicitly unsuitable for a fixed limit.
    if any(k.startswith("maxspeed") and ("conditional" in k or "variable" in k or "lanes" in k)
           for k in tags):
        return 255
    value = tags.get("maxspeed:" + direction, tags.get("maxspeed"))
    if value is None:
        return 0
    match = re.fullmatch(r"(\d+)\s*(mph|km/h|kmh)?", value.strip().lower())
    if not match:
        return 255
    mph = round(int(match[1]) / (1 if match[2] == "mph" else 1.609344))
    return mph if 5 <= mph <= 85 else 255


def junctions(pbf):
    seen, shared = set(), set()
    for way in osmium.FileProcessor(str(pbf), osmium.osm.WAY):
        if "highway" not in way.tags or flags(way.tags) is None:
            continue
        for node in way.nodes:
            if node.ref in seen:
                shared.add(node.ref)
            seen.add(node.ref)
    return shared


def simplify(nodes, shared):
    # Simplify each piece separately so no junction or speed boundary disappears.
    part = []
    for ref, point in nodes:
        part.append(point)
        if len(part) > 1 and ref in shared:
            yield from simplified(part)
            part = [point]
    if len(part) > 1:
        yield from simplified(part)


def simplified(points):
    if len(points) > 2:
        points = [(round(x), round(y)) for x, y in LineString(points).simplify(13, preserve_topology=False).coords]
    for a, b in zip(points, points[1:]):
        yield from segments(a, b)


def build(pbf, output):
    shared = junctions(pbf)
    print(len(shared), "junctions", flush=True)
    cells = {}
    counts = Counter()
    for way in osmium.FileProcessor(str(pbf)).with_locations().with_filter(osmium.filter.EntityFilter(osmium.osm.WAY)):
        if "highway" not in way.tags:
            continue
        kind = flags(way.tags)
        if kind is None:
            continue
        nodes = [(n.ref, (round(n.lon * 1e6), round(n.lat * 1e6))) for n in way.nodes if n.location.valid()]
        if len(nodes) < 2 or len(nodes) != len(way.nodes):
            continue
        tags = dict(way.tags)
        fwd, back = speed(tags, "forward"), speed(tags, "backward")
        if tags.get("oneway") == "-1":
            nodes.reverse()
            fwd, back = back, fwd
        if kind & ONE_WAY:
            back = 0
        for segment in simplify(nodes, shared):
            cells.setdefault(segment[0], bytearray()).extend(RECORD.pack(*segment[1:], way.id, kind, fwd, back))
            counts[kind & 7] += 1
            counts["ramps"] += bool(kind & LINK)
            if any(5 <= mph <= 85 for mph in (fwd, back)):
                counts["limits"] += 1
                counts["small limits"] += (kind & 7) >= 2 and not kind & LINK
    count = sum(map(len, cells.values())) // RECORD.size
    if not count:
        raise ValueError("No roads")
    write_cells(cells, output)
    print(count, "segments", counts, output.stat().st_size, "bytes")


def write_cells(cells, output):
    # One independent raw DEFLATE stream per cell for Apple's COMPRESSION_ZLIB.
    with output.open("wb") as stream:
        stream.write(struct.pack("<4sI", b"DRV2", len(cells)))
        stream.seek(8 + len(cells) * CELL.size)
        table = bytearray()
        for key in sorted(cells):
            table.extend(CELL.pack(key, stream.tell(), len(cells[key])))
            compressor = zlib.compressobj(wbits=-15)
            stream.write(compressor.compress(cells[key]) + compressor.flush())
        stream.seek(8)
        stream.write(table)


if __name__ == "__main__":
    build(Path(sys.argv[1]), Path(sys.argv[2]))

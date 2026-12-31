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
import shapely as geo
from shapely import LineString

from build_speed_limits import segments
from speed_sources import boundary

# The last byte was zero padding in DRV2. Keep estimates separate from signs.
RECORD = struct.Struct("<hhhhIBBBB")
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


def alabama_estimate(tags):
    """Display only. ALEA speed categories and Alabama Code 32-5A-171.
    Map classifications alone cannot establish the applicable legal limit.
    """
    road = tags.get("highway")
    if road not in ("motorway", "trunk", "primary", "secondary", "tertiary", "unclassified", "residential"):
        return 0
    if any("maxspeed" in k or "speed_limit" in k or "school" in k or "construction" in k
           for k in tags) or any(k in tags for k in ("junction", "service", "access", "motor_vehicle",
                                                      "motorcar", "vehicle", "traffic_calming", "zone:traffic")):
        return 0
    refs = [ref.strip() for ref in tags.get("ref", "").upper().split(";") if ref.strip()]
    county = any(re.fullmatch(r"CR[ -]?\d+[A-Z]?", ref) for ref in refs) or bool(
        re.match(r"COUNTY (ROAD|RD\.?|HIGHWAY|HWY\.?) \d", tags.get("name", "").upper()))
    surface = tags.get("surface")
    if county:
        if surface in DIRT:
            return 35
        return 45 if surface in ("paved", "asphalt", "concrete") else 0
    if surface in DIRT:
        return 0
    if road == "residential" and not refs and tags.get("name"):
        return 25
    if road == "motorway" and any(re.fullmatch(r"I[ -]?\d+", ref) for ref in refs):
        return 70
    if road in ("trunk", "primary", "secondary") and any(re.fullmatch(r"(AL|US)[ -]?\d+", ref) for ref in refs):
        # No inference from the opposing carriageway of a divided highway.
        return 65 if tags.get("lanes") in ("4", "5", "6", "7", "8") and not tags.get("oneway") else 55
    return 0


def estimate_areas(pbf):
    # Apply geographic exclusions offline, without location queries on the phone.
    area = boundary("01").buffer(-0.005)
    geo.prepare(area)
    schools, towns = [], []
    selected = osmium.filter.TagFilter(("admin_level", "8"), ("landuse", "residential"),
                                       ("amenity", "school"), ("amenity", "kindergarten"), ("building", "school"))
    factory = osmium.geom.WKBFactory()
    for item in osmium.FileProcessor(str(pbf)).with_areas(selected).with_filter(selected):
        school = item.tags.get("amenity") in ("school", "kindergarten") or item.tags.get("building") == "school"
        if item.is_node() and school:
            schools.append(geo.Point(item.location.lon, item.location.lat))
        elif item.is_area() and item.num_rings()[0]:
            shape = geo.from_wkb(factory.create_multipolygon(item))
            (schools if school else towns).append(shape)
    if not schools or not towns:
        raise ValueError("Missing Alabama school or town exclusions")
    schools, towns = geo.STRtree(schools), geo.STRtree(towns)

    def estimate(tags, nodes):
        mph = alabama_estimate(tags)
        if not mph:
            return 0
        line = LineString([(x / 1e6, y / 1e6) for _, (x, y) in nodes])
        if not area.contains(line) or len(schools.query(line, predicate="dwithin", distance=0.0035)):
            return 0
        if mph > 25 and len(towns.query(line, predicate="intersects")):
            return 0
        return mph
    return estimate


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
    estimate = estimate_areas(pbf)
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
        fallback = estimate(tags, nodes) if not fwd and not back else 0
        if tags.get("oneway") == "-1":
            nodes.reverse()
            fwd, back = back, fwd
        if kind & ONE_WAY:
            back = 0
        for segment in simplify(nodes, shared):
            cells.setdefault(segment[0], bytearray()).extend(RECORD.pack(*segment[1:], way.id, kind, fwd, back, fallback))
            if fallback:
                counts[f"estimated {fallback}"] += 1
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

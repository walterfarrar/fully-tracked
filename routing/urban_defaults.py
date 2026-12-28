"""Display-only urban defaults. Require positive evidence of built-up frontage."""
from collections import defaultdict
from math import cos, radians

import osmium
import numpy as np
import shapely as geo
from shapely.ops import substring

from speed_sources import boundary, partitions, section


def runs(intervals, spacing, length):
    start = previous = None
    for left, right in sorted(intervals):
        if previous is None or left - previous >= spacing:
            if start is not None and previous - start >= length:
                yield start, previous
            start = left
        previous = right if previous is None else max(previous, right)
    if start is not None and previous - start >= length:
        yield start, previous


def street_key(name):
    words = name.casefold().replace(".", "").split()
    abbreviations = {"street": "st", "road": "rd", "avenue": "ave", "drive": "dr",
                     "boulevard": "blvd", "lane": "ln", "place": "pl", "circle": "cir",
                     "east": "e", "west": "w", "south": "s", "north": "n", "court": "ct"}
    return " ".join(abbreviations.get(word, word) for word in words)


def frontage(area, release):
    """One centroid per substantial building with a matching street address.
    Discard individual addresses and footprints before exporting road sections.
    """
    import pyarrow.dataset as ds
    subtype = ds.field("subtype")
    eligible = subtype.is_null() | subtype.isin(["commercial", "industrial", "residential"])
    centers, radii = [], []
    for batch in partitions(release, area, "buildings", "building", ["geometry"], eligible):
        shapes = geo.from_wkb(batch["geometry"].to_numpy(zero_copy_only=False))
        shapes = shapes[geo.area(shapes) >= 7e-9]
        points = geo.centroid(shapes)
        centers.append(points)
        # Use the inscribed part of the footprint, not a street-facing
        # bounding box that could exaggerate frontage for angled buildings.
        radii.append(np.minimum(10, geo.distance(points, geo.boundary(shapes)) * 90000)
                     * geo.contains(shapes, points))
    tree = geo.STRtree(np.concatenate(centers))
    addresses = {}
    for batch in partitions(release, area, "addresses", "address", ["geometry", "street"], ds.field("street").is_valid()):
        points = geo.from_wkb(batch["geometry"].to_numpy(zero_copy_only=False))
        names = batch["street"].to_pylist()
        indexes, matches = tree.query_nearest(points, max_distance=.00012, all_matches=False)
        for i, j in zip(indexes, matches):
            street = street_key(names[i])
            if addresses.setdefault(j, street) != street:
                addresses[j] = None
    return tree, addresses, np.concatenate(radii)


def urban(pbf, state, rule, release):
    area = boundary(state)
    # An inset keeps the simplified state outline away from neighboring states.
    area = area.buffer(-0.005)
    geo.prepare(area)
    roads = defaultdict(list)
    schools = []
    for item in osmium.FileProcessor(str(pbf)).with_locations():
        tags = item.tags
        school = tags.get("amenity") in ("school", "kindergarten") or tags.get("building") == "school"
        if item.is_node() and school:
            schools.append(geo.Point(item.location.lon, item.location.lat))
        if not item.is_way():
            continue
        street = tags.get("highway") in ("residential", "unclassified", "tertiary")
        if not (street or school):
            continue
        points = [(p.lon, p.lat) for p in item.nodes if p.location.valid()]
        if len(points) < 2 or len(points) != len(item.nodes):
            continue
        if school:
            schools.append(geo.Polygon(points) if item.is_closed() and len(points) >= 4 else geo.LineString(points))
        elif street and "name" in tags and not any(k in tags for k in (
                "ref", "access", "junction", "service", "bridge", "tunnel", "motor_vehicle", "school_zone")):
            if any("maxspeed" in t.k or "speed_limit" in t.k for t in tags):
                continue
            if tags.get("surface", "paved") in ("dirt", "gravel", "unpaved", "ground", "sand"):
                continue
            roads[tags["name"]].append(points)
    tree, addresses, radii = frontage(area, release)
    exclusions = geo.STRtree(schools)
    for name, parts in roads.items():
        key = street_key(name)
        merged = geo.line_merge(geo.MultiLineString(parts))
        for line in getattr(merged, "geoms", [merged]):
            if line.length * 111400 < rule["length"] or not area.contains(line):
                continue
            # Local metric projection. Leave a margin on both statutory thresholds.
            scale = cos(radians(line.coords[0][1])) * 111320
            path = geo.LineString([(x * scale, y * 111320) for x, y in line.coords])
            if path.length < rule["length"]:
                continue
            positions = []
            for index in tree.query(line, predicate="dwithin", distance=0.00045):
                if addresses.get(index) != key:
                    continue
                pt = tree.geometries[index]
                point = geo.Point(pt.x * scale, pt.y * 111320)
                if path.distance(point) < 35:
                    center = path.project(point)
                    positions.append((max(0, center - radii[index]), min(path.length, center + radii[index])))
            for start, end in runs(positions, rule["spacing"], rule["length"]):
                coords = [(x / scale, y / 111320) for x, y in substring(path, start, end).coords]
                if not len(exclusions.query(geo.LineString(coords), predicate="dwithin", distance=0.0035)):
                    yield section(name, rule["mph"], coords)

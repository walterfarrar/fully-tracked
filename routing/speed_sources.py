"""Public, offline speed sources. Only unconditional passenger-car limits."""
from itertools import accumulate, pairwise
import json
import re
import subprocess

import shapely as geo

from build_speed_limits import ROOT, sections


def fetch(url):
    return json.loads(subprocess.check_output(["curl", "-fsSL", "--retry", "3", "--max-time", "90", url]))


def federal():
    catalog = fetch("https://api.us.socrata.com/api/catalog/v1?search_context=datahub.transportation.gov&q=HPMS&limit=100")
    choices = []
    for result in catalog["results"]:
        resource = result["resource"]
        year = re.fullmatch(r"HPMS Spatial All Sections - (\d{4})", resource["name"])
        if year and re.fullmatch(r"[a-z0-9]{4}-[a-z0-9]{4}", resource["id"]):
            choices.append((int(year[1]), resource["id"]))
    year, dataset = max(choices)
    meta = fetch(f"https://datahub.transportation.gov/api/views/{dataset}.json")
    fields = {x["fieldName"]: x["dataTypeName"] for x in meta["columns"]}
    if fields["speed_limit"] not in ("number", "text") or fields["line"] != "line" or year < 2025:
        raise ValueError("Review the new HPMS schema before publishing")
    revision = f"{year}-{dataset}-{meta['rowsUpdatedAt']}"
    return revision, lambda state, work: sections(int(state), f"https://datahub.transportation.gov/resource/{dataset}.json",
                                                 work / revision, fields["speed_limit"] == "text")


def decode(ring):
    values = iter(map(ord, ring))
    def delta(first):
        n = shift = 0
        while True:
            n |= ((first - 63) & 31) << shift
            if first < 95:
                return (n >> 1) ^ -(n & 1)
            shift += 5
            first = next(values)
    x = y = 0
    for first in values:
        y += delta(first)
        x += delta(next(values))
        yield x / 1e5, y / 1e5


def boundary(state):
    parts = json.loads((ROOT / "public/us-boundaries.json").read_bytes())["polygons"]
    shape = geo.union_all([geo.make_valid(geo.Polygon(list(decode(r[0])), [list(decode(h)) for h in r[1:]]))
                           for p in parts if p["id"] == state for r in [p["rings"]]])
    if shape.is_empty:
        raise ValueError("Unknown state FIPS code")
    geo.prepare(shape)
    return shape


def section(name, mph, coordinates, system=7):
    return {"route_id": name, "speed_limit": mph, "f_system": system,
            "line": {"type": "LineString", "coordinates": coordinates}}


def local_rows(data, area):
    for feature in data["features"]:
        props = feature["properties"]
        line = geo.geometry.shape(feature["geometry"])
        mph = props.get("mph")
        if (props.get("two_way") is True and props.get("unconditional") is True
                and props.get("street") and isinstance(mph, int) and 5 <= mph <= 85
                and line.geom_type == "LineString" and area.contains(line)):
            yield section(props["street"], mph, list(line.coords))


def speed_zones(rules):
    """Accept only unambiguous passenger-car limits in both directions."""
    zones = []
    for rule in rules or []:
        when = rule.get("when") or {}
        # A restriction exclusively on heavy goods vehicles does not change
        # the underlying passenger-car limit.
        if when.get("mode") == ["hgv"]:
            continue
        if when or rule.get("is_max_speed_variable"):
            return []
        bounds = rule.get("between")
        if bounds is None:
            bounds = [0, 1]
        if (not isinstance(bounds, list) or len(bounds) != 2
                or not all(type(n) in (int, float) for n in bounds) or not 0 <= bounds[0] < bounds[1] <= 1):
            return []
        maximum = rule.get("max_speed") or {}
        value = maximum.get("value")
        if maximum.get("unit") != "mph" or type(value) is not int or not 5 <= value <= 85:
            return []
        zones.append((*bounds, value))
    zones.sort()
    if any(a[1] > b[0] for a, b in pairwise(zones)):
        return []
    return zones


def zone_lines(shape, zones):
    """Overture fractions measure distance along the WGS84 ellipsoid."""
    if not zones:
        return
    points = list(shape.coords)
    if zones[0][:2] == (0, 1):
        yield zones[0][2], points
        return
    from bisect import bisect_right
    from geographiclib.geodesic import Geodesic
    geod = Geodesic.WGS84
    legs = [geod.Inverse(y, x, v, u) for (x, y), (u, v) in pairwise(points)]
    distances = list(accumulate((leg["s12"] for leg in legs), initial=0.0))
    if distances[-1] <= 0:
        return

    def at(meters):
        i = bisect_right(distances, meters) - 1
        if meters == distances[i]:
            return points[i]
        x, y = points[i]
        position = geod.Direct(y, x, legs[i]["azi1"], meters - distances[i])
        return position["lon2"], position["lat2"]

    for start, end, mph in zones:
        low, high = start * distances[-1], end * distances[-1]
        interior = [p for d, p in zip(distances, points) if low < d < high]
        yield mph, [at(low), *interior, at(high)]


def overture_release():
    links = fetch("https://stac.overturemaps.org/catalog.json")["links"]
    return max(link["href"].split("/")[-2] for link in links if link["rel"] == "child"
               and re.fullmatch(r"https://stac.overturemaps.org/\d{4}-\d\d-\d\d\.\d+/catalog.json", link["href"]))


def partitions(release, area, theme, collection, columns, predicate=None):
    import pyarrow as pa
    import pyarrow.dataset as ds
    import pyarrow.fs as fs
    import pyarrow.parquet as pq
    west, south, east, north = area.bounds
    s3 = fs.S3FileSystem(anonymous=True, region="us-west-2")
    def read(path, columns, predicate):
        return ds.dataset(path, format="parquet", filesystem=s3).to_batches(
            columns=columns, filter=predicate, batch_size=8192, batch_readahead=2)
    bucket = "overturemaps-us-west-2/"
    catalog = subprocess.check_output(["curl", "-fsSL", "--retry", "3",
                                      f"https://stac.overturemaps.org/{release}/collections.parquet"])
    files = pq.read_table(pa.BufferReader(catalog), columns=["bbox", "assets"],
                          filters=[("collection", "=", collection)]).to_pylist()
    box = lambda field: ds.field(("bbox", field))
    bounds = ((box("xmin") >= west) & (box("xmax") <= east) & (box("ymin") >= south) & (box("ymax") <= north))
    for item in files:
        b = item["bbox"]
        if b["xmax"] < west or b["xmin"] > east or b["ymax"] < south or b["ymin"] > north:
            continue
        path = item["assets"]["aws"]["href"].split(".amazonaws.com/")[1]
        if not path.startswith(f"release/{release}/theme={theme}/type={collection}/"):
            raise ValueError("Unexpected Overture partition")
        yield from read(bucket + path, columns, bounds if predicate is None else bounds & predicate)


def overture(release, state):
    import pyarrow.dataset as ds
    area = boundary(state)
    # Code 4 is reserved for service streets in Overture packs only.
    classes = {"residential": 7, "unclassified": 7, "living_street": 7, "tertiary": 6, "secondary": 5,
               "service": 4, "primary": 3, "trunk": 2, "motorway": 1}
    predicate = (ds.field("class").isin(list(classes)) & ds.field("speed_limits").is_valid()
                 & (ds.field("subtype") == "road"))
    columns = ["id", "names", "geometry", "speed_limits", "class", "subclass"]
    for batch in partitions(release, area, "transportation", "segment", columns, predicate):
        for row in batch.to_pylist():
            # Keep unnamed streets separate. A common placeholder would
            # incorrectly join nearby roads with different posted limits.
            name = (row["names"] or {}).get("primary") or row["id"]
            zones = speed_zones(row["speed_limits"])
            if not name or not zones or row["subclass"] in ("link", "alley", "parking_aisle", "driveway"):
                continue
            shape = geo.from_wkb(row["geometry"])
            if shape.geom_type == "LineString" and area.contains(shape):
                for speed, coordinates in zone_lines(shape, zones):
                    yield section(name, speed, coordinates, classes[row["class"]])

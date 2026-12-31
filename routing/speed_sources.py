"""Public, offline speed sources. Only unconditional passenger-car limits."""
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


def explicit(rules):
    if not rules or len(rules) != 1:
        return None
    rule = rules[0]
    if rule.get("when") or rule.get("is_max_speed_variable") or rule.get("between") not in (None, [0, 1]):
        return None
    maximum = rule.get("max_speed") or {}
    value = maximum.get("value")
    if maximum.get("unit") == "mph" and isinstance(value, int) and 5 <= value <= 85:
        return value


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
    classes = {"residential": 7, "unclassified": 7, "living_street": 7, "tertiary": 6, "secondary": 5,
               "primary": 3, "trunk": 2, "motorway": 1}
    predicate = (ds.field("class").isin(list(classes)) & ds.field("speed_limits").is_valid()
                 & (ds.field("subtype") == "road"))
    columns = ["id", "names", "geometry", "speed_limits", "class", "subclass"]
    for batch in partitions(release, area, "transportation", "segment", columns, predicate):
        for row in batch.to_pylist():
            # Keep unnamed streets separate. A common placeholder would
            # incorrectly join nearby roads with different posted limits.
            name = (row["names"] or {}).get("primary") or row["id"]
            speed = explicit(row["speed_limits"])
            if not name or not speed or row["subclass"] in ("link", "alley", "parking_aisle", "driveway"):
                continue
            shape = geo.from_wkb(row["geometry"])
            if shape.geom_type == "LineString" and area.contains(shape):
                yield section(name, speed, list(shape.coords), classes[row["class"]])

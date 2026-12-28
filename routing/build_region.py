"""Build a compatible, seekable Valhalla road archive and its download metadata.

Run on a Linux machine with Docker. No route computation is hosted by this job;
the resulting OpenStreetMap data is downloaded and routed on the iPhone.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time
import urllib.request

IMAGE = "ghcr.io/valhalla/valhalla:3.9.2"


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def download(url, destination):
    # Some hosted runners have DNS AAAA records but no IPv6 egress.
    run("curl", "-4", "--fail", "--location", "--retry", "4", "--retry-all-errors", "--connect-timeout", "30",
        "--user-agent", "FullyTracked-road-map-builder/1.0", "--output", str(destination), url)


def sha256(path):
    result = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            result.update(chunk)
    return result.hexdigest()


def build(region_id, output, repository, tag, pbf=None):
    regions = json.loads(Path(__file__).with_name("regions.json").read_text())
    region = regions[region_id]
    output.mkdir(parents=True, exist_ok=True)
    work = output.resolve()
    if pbf is None:
        pbf = work / "region.osm.pbf"
        download(f"https://download.geofabrik.de/{region['extract']}-latest.osm.pbf", pbf)
    elif pbf.resolve() != work / "region.osm.pbf":
        raise ValueError("The extract must be staged in the mounted build directory")
    prefix = ["docker", "run", "--rm", "--entrypoint", "", "-v", f"{work}:/work", "-w", "/work", IMAGE]
    config = json.loads(subprocess.check_output(prefix + ["valhalla_build_config"]))
    config["mjolnir"].update({"tile_dir": "/work/tiles", "tile_extract": "/work/roads.tar", "concurrency": 2,
                              "admin": "/work/admin.sqlite", "timezone": "/work/tz_world.sqlite",
                              "include_bicycle": False, "include_pedestrian": False})
    config["loki"]["use_connectivity"] = False
    config["service_limits"].update({"max_exclude_polygons_length": 1_000_000_000,
                                      "max_exclude_polygons_vertices": 1_000_000, "allow_hard_exclusions": True})
    config["logging"] = {"type": "std_out", "color": False}
    (work / "valhalla.json").write_text(json.dumps(config))
    run(*(prefix + ["valhalla_build_admins", "-c", "/work/valhalla.json", "/work/region.osm.pbf"]))
    run(*(prefix + ["valhalla_build_tiles", "-c", "/work/valhalla.json", "/work/region.osm.pbf"]))
    run(*(prefix + ["valhalla_build_extract", "-c", "/work/valhalla.json", "-O"]))
    # Validate the actual archive through the same routing engine before publishing.
    config["mjolnir"]["tile_dir"] = "/work/no-loose-tiles"
    (work / "valhalla.json").write_text(json.dumps(config))
    container = f"fully-tracked-road-check-{os.getpid()}"
    run("docker", "run", "--detach", "--name", container, "--entrypoint", "", "-p", "127.0.0.1:8765:8002",
        "-v", f"{work}:/work", IMAGE, "valhalla_service", "/work/valhalla.json", "1", stdout=subprocess.DEVNULL)
    try:
        payload = {"locations": [{"lat": p[0], "lon": p[1]} for p in region["sample"]], "costing": "auto",
                   "units": "miles", "costing_options": {"auto": {"exclude_tolls": True, "exclude_unpaved": True}},
                   # Twenty polygons prove the old public-service limit is absent.
                   "exclude_polygons": [[[0 + i * .01, 0], [.001 + i * .01, 0], [.001 + i * .01, .001],
                                          [0 + i * .01, .001], [0 + i * .01, 0]] for i in range(20)]}
        for attempt in range(30):
            try:
                request = urllib.request.Request("http://127.0.0.1:8765/route", data=json.dumps(payload).encode(),
                                                 headers={"Content-Type": "application/json"})
                result = json.load(urllib.request.urlopen(request, timeout=60))
                assert result["trip"]["status"] == 0 and result["trip"]["legs"], result
                break
            except (OSError, AssertionError):
                if attempt == 29:
                    raise
                time.sleep(2)
    finally:
        run("docker", "rm", "--force", container, stdout=subprocess.DEVNULL)
    archive = work / "roads.tar"
    if archive.stat().st_size >= 2_000_000_000:
        raise ValueError("Region exceeds the release host's per-file size limit; split its coverage before publishing.")
    name = f"{region_id}-roads.tar"
    archive.rename(work / name)
    metadata = {"id": region_id, "name": region["name"], "format": 1, "engineVersion": "3.9.2",
                "version": tag, "bytes": (work / name).stat().st_size, "sha256": sha256(work / name),
                "url": f"https://github.com/{repository}/releases/download/{tag}/{name}",
                "bounds": region["bounds"], "builtAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "attribution": "© OpenStreetMap contributors, ODbL; extract by Geofabrik"}
    (work / f"{region_id}.json").write_text(json.dumps(metadata, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--region", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--tag", required=True)
    args = parser.parse_args()
    build(args.region, args.output, args.repository, args.tag)

"""Refresh regional releases without replacing good packages when a provider fails."""
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import tempfile
import traceback

import build_region
import build_speed_limits as limits
import speed_sources as sources
from urban_defaults import urban

REGIONS = json.loads(Path(__file__).with_name("regions.json").read_bytes())


def revision_for(kind, config, pbf, digest, work):
    state = config["fips"]
    if kind == "fhwa":
        version, rows = sources.federal()
        return version, "US DOT / FHWA HPMS " + version[:4], lambda: rows(state, work)
    if kind == "overture":
        release = sources.overture_release()
        return release + "-v4", "Overture Maps Foundation, OpenStreetMap contributors · ODbL", lambda: sources.overture(release, state)
    if kind == "urban":
        rule = config["urban"]
        release = sources.overture_release()
        credit = rule["authority"] + " · Overture Maps Foundation, OpenStreetMap contributors, ODbL"
        return digest + release + json.dumps(rule, sort_keys=True), credit, lambda: urban(pbf, state, rule, release)
    if kind == "local":
        # Reviewed, licensed, two-way municipal speed zones in WGS84.
        import hashlib
        feed = config["local"]
        data = sources.fetch(feed["url"])
        version = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
        return version, feed["credit"], lambda: sources.local_rows(data, sources.boundary(state))
    raise ValueError(f"Unsupported speed source {kind}")


def update(catalog, key, metadata):
    rows = catalog.setdefault(key, [])
    rows[:] = sorted([r for r in rows if r["id"] != metadata["id"]] + [metadata], key=lambda r: r["id"])


def refresh(region, config, catalog, work, repository, run, force, *, speeds_only=False):
    tag = f"roads-{region}-{run}"
    pbf = work / "region.osm.pbf"
    previous = {r["id"]: r for key in ("regions", "speedPacks") for r in catalog.get(key, [])}
    assets, errors = [], []
    digest = None
    if not speeds_only:
        try:
            build_region.download(f"https://download.geofabrik.de/{config['extract']}-latest.osm.pbf", pbf)
            digest = build_region.sha256(pbf)
            if force or previous.get(region, {}).get("sourceRevision") != digest:
                build_region.build(region, work, repository, tag, pbf)
                path = work / f"{region}.json"
                record = json.loads(path.read_bytes())
                record["sourceRevision"] = digest
                path.write_text(json.dumps(record, indent=2))
                assets.extend([path, work / f"{region}-roads.tar"])
                update(catalog, "regions", record)
        except Exception:
            traceback.print_exc()
            errors.append(region)
    for kind in config.get("sources", []):
        identity = f"{region}-{kind}"
        old = previous.get(identity, {})
        try:
            if kind == "urban" and not digest:
                raise ValueError("No complete road extract")
            revision, credit, rows = revision_for(kind, config, pbf, digest, work)
            if not force and old.get("sourceRevision") == revision:
                continue
            if kind in ("overture", "fhwa") and revision[:4] < old.get("sourceRevision", "")[:4]:
                raise ValueError("Refusing an older dataset")
            path = work / f"{identity}.bin"
            limits.build(rows(), path)
            size = path.stat().st_size
            if size < old.get("bytes", 0) * .75 or size > 100_000_000:
                raise ValueError("Unexpected coverage change, review source before publishing")
            checksum = build_region.sha256(path)
            record = dict(id=identity, region=region, kind=kind, format=1, attribution=credit,
                          sourceRevision=revision, bytes=size, sha256=checksum,
                          builtAt=datetime.now(timezone.utc).isoformat(),
                          url=f"https://github.com/{repository}/releases/download/{tag}/{path.name}")
            if checksum == old.get("sha256"):
                record["url"] = old["url"]
                record["builtAt"] = old["builtAt"]
            else:
                assets.append(path)
            update(catalog, "speedPacks", record)
        except Exception:
            traceback.print_exc()
            errors.append(identity)
    return tag, assets, errors


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--region", choices=["weekly", *REGIONS], required=True)
    parser.add_argument("--repository", required=True)
    parser.add_argument("--run", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--catalog", required=True, type=Path)
    args = parser.parse_args()
    catalog = json.loads(args.catalog.read_bytes())
    failures = []
    for key, config in REGIONS.items():
        weekly = args.region == "weekly"
        # Keep supplemental limits current for every published road region.
        # Only the opt-in regions need their full routing graph rebuilt weekly.
        speeds_only = weekly and not config.get("weekly")
        if speeds_only and not any(r["id"] == key for r in catalog["regions"]):
            continue
        if not weekly and key != args.region:
            continue
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
            before = json.dumps(catalog)
            tag, assets, errors = refresh(key, config, catalog, Path(directory), args.repository, args.run,
                                          not weekly, speeds_only=speeds_only)
            failures.extend(errors)
            if assets:
                credits = [r["attribution"] for r in catalog.get("speedPacks", []) if r["region"] == key]
                subprocess.run(["gh", "release", "create", tag, *assets, "--title", f"Road data · {config['name']}",
                                "--notes", "OpenStreetMap contributors, ODbL. Geofabrik extract. " + " / ".join(credits),
                                "--target", args.commit, "--latest=false"], check=True)
            if json.dumps(catalog) != before:
                args.catalog.write_text(json.dumps(catalog, indent=2))
                subprocess.run(["gh", "release", "upload", "offline-road-maps", args.catalog, "--clobber"], check=True)
    if failures:
        raise SystemExit(f"Previous versions retained for {failures}")


if __name__ == "__main__":
    main()

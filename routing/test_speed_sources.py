import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

import shapely as geo

from build_speed_limits import ROOT, route_ids
import speed_sources as sources
from update_regions import REGIONS, refresh
from urban_defaults import runs, street_key


class SpeedSourcesTests(unittest.TestCase):
    def test_unnamed_local_limits_stay_on_distinct_segments(self):
        class Batch:
            def to_pylist(self):
                line = geo.LineString([(-86, 32), (-86, 32.001)])
                rule = {"max_speed": {"value": 25, "unit": "mph"}}
                row = {"id": "first", "names": None, "geometry": geo.to_wkb(line), "speed_limits": [rule],
                       "class": "living_street", "subclass": None}
                return [row, dict(row, id="second"), dict(row, id="ramp", subclass="link")] + [
                    dict(row, id=kind, **{"class": kind}) for kind in ("primary", "trunk", "motorway")]

        with patch("speed_sources.partitions", return_value=[Batch()]):
            limits = list(sources.overture("test", "01"))
        self.assertEqual([row["route_id"] for row in limits], ["first", "second", "primary", "trunk", "motorway"])
        self.assertEqual([row["f_system"] for row in limits], [7, 7, 3, 2, 1])
        self.assertTrue(all(row["speed_limit"] == 25 for row in limits))

    def test_only_unambiguous_passenger_limits(self):
        rule = {"max_speed": {"value": 35, "unit": "mph"}}
        truck = {"when": {"mode": ["hgv"]}, "max_speed": {"value": 25, "unit": "mph"}}
        self.assertEqual(sources.speed_zones([rule, truck]), [(0, 1, 35)])
        for invalid in [[], None, [rule, rule], [dict(rule, between=[.1, .9]), rule],
                        [dict(rule, between=[-.1, .9])], [dict(rule, between=[.8, .7])],
                        [dict(rule, when={"heading": "forward"})], [dict(rule, when={"during": "Mo-Fr"})],
                        [dict(rule, is_max_speed_variable=True)], [{"max_speed": {"value": 80, "unit": "km/h"}}]]:
            self.assertFalse(sources.speed_zones(invalid))

    def test_limits_follow_wgs84_distance_around_a_bend_and_leave_gaps(self):
        shape = geo.LineString([(-86, 32), (-85.99, 32), (-85.99, 32.01)])
        rules = [{"max_speed": {"value": mph, "unit": "mph"}, "between": span}
                 for mph, span in [(25, [.5, .8]), (45, [0, .5]), (35, [.9, 1])]]
        first, second, last = sources.zone_lines(shape, sources.speed_zones(rules))
        self.assertEqual([first[0], second[0], last[0]], [45, 25, 35])
        self.assertEqual(first[1][1], (-85.99, 32))
        self.assertEqual(first[1][-1], second[1][0])
        self.assertAlmostEqual(first[1][-1][1], 32.00074, places=5)
        self.assertLess(second[1][-1][1], last[1][0][1])
        self.assertEqual(last[1][-1], shape.coords[-1])

    def test_large_pack_ids_are_reused_only_on_distant_roads(self):
        groups = {(name, 7, 25): [[(x, 32), (x + .01, 32)]] for name, x in
                  [("a", -86), ("b", -85.99), ("c", -85)]}
        ids = route_ids(groups, capacity=2)
        self.assertNotEqual(ids["a"], ids["b"])
        self.assertEqual(ids["a"], ids["c"])
        with self.assertRaises(ValueError):
            route_ids(groups, capacity=1)

    def test_all_regions_have_speed_sources_without_weekly_graph_rebuild(self):
        for config in REGIONS.values():
            self.assertTrue({"fhwa", "overture"}.issubset(config["sources"]))
            self.assertFalse(sources.boundary(config["fips"]).is_empty)
        with tempfile.TemporaryDirectory() as temp, patch("build_region.download") as download, \
                patch("update_regions.revision_for") as source:
            source.return_value = ("2026", "Source", lambda: [sources.section("A", 25, [[-84, 33], [-84, 33.001]])])
            catalog = {"regions": [{"id": "georgia"}]}
            _, assets, errors = refresh("georgia", REGIONS["georgia"], catalog, Path(temp),
                                        "owner/repo", "1", False, speeds_only=True)
            self.assertFalse(errors)
            self.assertEqual(len(assets), 2)
            download.assert_not_called()

    def test_urban_spacing_breaks_and_street_identity(self):
        intervals = [(i, i + 6) for i in range(0, 421, 35)]
        self.assertEqual(list(runs(intervals, 30, 405)), [(0, 426)])
        self.assertFalse(list(runs(intervals[1:], 30, 405)))
        intervals[5] = (176, 181)
        self.assertFalse(list(runs(intervals, 30, 405)))
        self.assertEqual(street_key("W. 3rd St."), street_key("West 3rd Street"))
        self.assertNotEqual(street_key("East 3rd Street"), street_key("West 3rd Street"))

    def test_local_feed_and_state_boundary(self):
        feature = {"properties": {"street": "Example", "two_way": True, "unconditional": True, "mph": 25},
                   "geometry": {"type": "LineString", "coordinates": [[-85.97, 31.81], [-85.97, 31.82]]}}
        invalid = [dict(feature, properties=dict(feature["properties"], **change))
                   for change in ({"two_way": False}, {"unconditional": False}, {"mph": 999})]
        features = {"features": [feature, *invalid]}
        self.assertEqual(len(list(sources.local_rows(features, sources.boundary("01")))), 1)
        self.assertFalse(list(sources.local_rows(features, geo.box(-85, 32, -84, 33))))

    def test_federal_version_and_text_speed(self):
        catalog = {"results": [{"resource": {"name": f"HPMS Spatial All Sections - {y}", "id": key}}
                               for y, key in [(2024, "42um-tgh5"), (2025, "6uzi-vq42")]]}
        meta = {"columns": [{"fieldName": "speed_limit", "dataTypeName": "text"},
                            {"fieldName": "line", "dataTypeName": "line"}], "rowsUpdatedAt": 101}
        with patch("speed_sources.fetch", side_effect=[catalog, meta]), patch("speed_sources.sections") as sections:
            version, factory = sources.federal()
            self.assertEqual(version, "2025-6uzi-vq42-101")
            factory("01", Path("tmp"))
            self.assertEqual(sections.call_args.args[0], 1)
            self.assertTrue(sections.call_args.args[-1])

    def test_independent_updates(self):
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            (work / "region.osm.pbf").write_bytes(b"unchanged")
            digest = hashlib.sha256(b"unchanged").hexdigest()
            catalog = {"regions": [{"id": "example", "sourceRevision": digest}]}
            config = {"extract": "example", "sources": ["local"]}
            rows = [sources.section("example", 25, [[-86, 32], [-86, 32.001]])]
            with patch("build_region.download"), patch("build_region.build") as graph, patch("update_regions.revision_for") as source:
                source.return_value = ("1", "City", lambda: rows)
                def run():
                    return refresh("example", config, catalog, work, "owner/repo", "1", False)
                self.assertEqual(len(run()[1]), 1)
                self.assertEqual(run()[1:], ([], []))
                source.return_value = ("2", "City", lambda: rows)
                self.assertEqual(run()[1:], ([], []))
                source.return_value = ("3", "City", lambda: [])
                with patch("traceback.print_exc"):
                    self.assertEqual(run()[2], ["example-local"])
                self.assertEqual(catalog["speedPacks"][0]["sourceRevision"], "2")
                graph.assert_not_called()

    def test_shipped_indexes(self):
        root = ROOT / "FullyTracked/Resources"
        for item in json.loads((root / "included-speeds.json").read_bytes()):
            data = (root / (item["id"] + ".bin")).read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(), item["sha256"])
            self.assertEqual(len(data), item["bytes"])
            magic, count = struct.unpack("<4sI", data[:8])
            self.assertEqual(magic, b"HPM1")
            self.assertEqual(len(data), count * 16 + 8)
            previous = 0
            for key, _, _, _, _, _, system, mph in struct.iter_unpack("<IhhhhHBB", data[8:]):
                self.assertGreaterEqual(key, previous)
                self.assertTrue(1 <= system <= 7 and 5 <= mph <= 85)
                previous = key

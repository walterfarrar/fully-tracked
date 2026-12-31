import struct
import unittest
import zlib

from build_drive_roads import CELL, CIRCLE, LINK, ONE_WAY, RECORD, alabama_estimate, flags, simplify, speed
from build_speed_limits import ROOT


class DriveRoadTests(unittest.TestCase):
    def test_estimates_need_specific_road_details_and_no_sign(self):
        highway = {"highway": "primary", "ref": "US 231"}
        county = {"highway": "tertiary", "ref": "CR 7"}
        self.assertEqual(alabama_estimate(highway), 55)
        self.assertEqual(alabama_estimate(dict(highway, lanes="4")), 65)
        self.assertEqual(alabama_estimate({"highway": "motorway", "ref": "I 65"}), 70)
        self.assertEqual(alabama_estimate(dict(county, surface="gravel")), 35)
        self.assertEqual(alabama_estimate(dict(county, surface="asphalt")), 45)
        self.assertEqual(alabama_estimate({"highway": "residential", "name": "Oak Street"}), 25)
        for road in (county, {"highway": "primary"}, {"highway": "track"}, dict(highway, highway="primary_link"),
                     dict(highway, junction="roundabout"), dict(highway, school_zone="yes"),
                     dict(highway, maxspeed="none"), dict(highway, **{"maxspeed:conditional": "25 @ (wet)"}),
                     dict(highway, **{"maxspeed:backward": "45 mph"}), dict(highway, access="private")):
            self.assertEqual(alabama_estimate(road), 0)

    def test_vehicle_roads_and_one_way_ramps(self):
        self.assertEqual(flags({"highway": "motorway_link", "oneway": "-1"}), LINK | ONE_WAY)
        self.assertEqual(flags({"highway": "residential", "surface": "gravel"}), 2)
        self.assertEqual(flags({"highway": "track"}), 2)
        self.assertEqual(flags({"highway": "living_street"}), 3)
        for road in ({"highway": "path"}, {"highway": "track", "access": "private"},
                     {"highway": "service", "service": "driveway"}, {"highway": "construction"}):
            self.assertIsNone(flags(road))

    def test_directional_and_conditional_signs(self):
        road = {"maxspeed": "25 mph", "maxspeed:backward": "50"}
        self.assertEqual(speed(road, "forward"), 25)
        self.assertEqual(speed(road, "backward"), 31)
        self.assertEqual(speed({}, "forward"), 0)
        self.assertEqual(speed({"maxspeed": "none"}, "forward"), 255)
        road["maxspeed:conditional"] = "15 mph @ (school)"
        self.assertEqual(speed(road, "forward"), 255)

    def test_simplification_keeps_a_straight_streets_intersection(self):
        nodes = [(1, (200, 100)), (2, (400, 100)), (3, (600, 100))]
        self.assertEqual(len(list(simplify(nodes, set()))), 1)
        self.assertEqual(len(list(simplify(nodes, {2}))), 2)

    def test_shipped_graph(self):
        data = (ROOT / "FullyTracked/Resources/alabama-drive.bin").read_bytes()
        magic, n = struct.unpack_from("<4sI", data)
        self.assertEqual(magic, b"DRV2")
        self.assertGreater(n, 90000)
        previous = 0
        ramps = dirt = residential = 0
        estimates = set()
        for i in range(n):
            key, start, size = CELL.unpack_from(data, 8 + i * CELL.size)
            end = CELL.unpack_from(data, 8 + (i + 1) * CELL.size)[1] if i + 1 < n else len(data)
            self.assertGreater(key, previous)
            previous = key
            self.assertTrue(8 + n * CELL.size <= start < end <= len(data))
            raw = zlib.decompress(data[start:end], wbits=-15)
            self.assertEqual(len(raw), size)
            for _, _, _, _, way, kind, fwd, back, estimate in RECORD.iter_unpack(raw):
                if not way or (kind & ONE_WAY and back):
                    self.fail("Invalid directed edge")
                if estimate:
                    estimates.add(estimate)
                    if fwd or back or kind & (LINK | CIRCLE) or (kind & 7) == 5:
                        self.fail("Estimate on an ineligible road or a tagged speed zone")
                ramps += bool(kind & LINK)
                if 5 <= fwd <= 85:
                    dirt += (kind & 7) == 2
                    residential += (kind & 7) == 3
        self.assertGreater(ramps, 25000)
        self.assertGreater(dirt, 1000)
        self.assertGreater(residential, 30000)
        self.assertEqual(estimates, {25, 35, 45, 55, 65, 70})


if __name__ == "__main__":
    unittest.main()

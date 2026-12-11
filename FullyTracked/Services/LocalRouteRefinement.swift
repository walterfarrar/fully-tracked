import Foundation

/// Replace a short part of a route without asking the router to choose the
/// rest of the trip again. Rematch the result before using its time or turns.
enum LocalRouteRefinement {
    struct Window {
        let leg: Int
        let start: DrivePoint
        let end: DrivePoint
        let prefix: [DrivePoint]
        let suffix: [DrivePoint]

        func replacing(in legs: [[DrivePoint]], with shape: [DrivePoint]) -> [[DrivePoint]]? {
            guard let first = shape.first, let last = shape.last,
                  LocalRouteRefinement.distance(first, start) <= 3,
                  LocalRouteRefinement.distance(last, end) <= 3 else { return nil }
            var result = legs
            result[leg] = prefix + shape + suffix
            return result
        }
    }

    struct Path {
        let points: [DrivePoint]
        let distances: [Double]
        var length: Double { distances.last ?? 0 }

        init(_ points: [DrivePoint]) {
            self.points = points
            var distances = [0.0]
            for (a, b) in zip(points, points.dropFirst()) {
                distances.append(distances[distances.count - 1] + LocalRouteRefinement.distance(a, b))
            }
            self.distances = distances
        }

        // Return the segment's end index and the point within that segment.
        private func position(at target: Double) -> (index: Int, point: DrivePoint) {
            if target <= 0 { return (0, points[0]) }
            if target >= length { return (points.count - 1, points[points.count - 1]) }
            var low = 1
            var high = points.count - 1
            while low < high {
                let mid = (low + high) / 2
                if distances[mid] < target { low = mid + 1 } else { high = mid }
            }
            let span = distances[low] - distances[low - 1]
            guard span > 0 else { return (low, points[low]) }
            let fraction = (target - distances[low - 1]) / span
            return (low, CameraAvoidanceZone.interpolate(points[low - 1], points[low], at: fraction))
        }

        func window(leg: Int, crossing: DrivePoint, radius: Double) -> Window? {
            guard points.count > 1, length > 0 else { return nil }
            var closest = Double.infinity
            var center = 0.0
            let scale = cos(crossing.lat * .pi / 180)
            for index in 1..<points.count {
                let a = points[index - 1], b = points[index]
                let x = (a.lon - crossing.lon) * scale, y = a.lat - crossing.lat
                let dx = (b.lon - a.lon) * scale, dy = b.lat - a.lat
                let square = dx * dx + dy * dy
                guard square > 0 else { continue }
                let fraction = max(0, min(1, -(x * dx + y * dy) / square))
                let separation = hypot(x + fraction * dx, y + fraction * dy)
                if separation < closest {
                    closest = separation
                    center = distances[index - 1] + fraction * (distances[index] - distances[index - 1])
                }
            }
            let lower = max(0, center - radius), upper = min(length, center + radius)
            guard upper - lower >= 100 else { return nil }
            let start = position(at: lower), end = position(at: upper)
            let suffixStart = upper == length ? points.count : end.index
            return Window(leg: leg, start: start.point, end: end.point,
                          prefix: Array(points[..<start.index]), suffix: Array(points[suffixStart...]))
        }

        // Reject partial matches and a matcher silently choosing other roads.
        // The samples are compared in order so loops and reversals also differ.
        func matches(_ other: Path, tolerance: Double = 15, lengthTolerance: Double = 20) -> Bool {
            guard points.count > 1, other.points.count > 1, length > 0, other.length > 0,
                  abs(length - other.length) <= lengthTolerance,
                  LocalRouteRefinement.distance(points[0], other.points[0]) <= min(5, tolerance),
                  LocalRouteRefinement.distance(points[points.count - 1], other.points[other.points.count - 1]) <= min(5, tolerance)
            else { return false }
            return follows(other, tolerance: tolerance) && other.follows(self, tolerance: tolerance)
        }

        private func follows(_ other: Path, tolerance: Double) -> Bool {
            for (point, offset) in zip(points, distances) {
                let matched = other.position(at: offset * other.length / length).point
                if LocalRouteRefinement.distance(point, matched) > tolerance { return false }
            }
            return true
        }
    }

    static func distance(_ a: DrivePoint, _ b: DrivePoint) -> Double {
        111_320 * hypot((a.lon - b.lon) * cos((a.lat + b.lat) * .pi / 360), a.lat - b.lat)
    }

    static func matches(_ expected: [[DrivePoint]], _ actual: [[DrivePoint]]) -> Bool {
        expected.count == actual.count && zip(expected, actual).allSatisfy { Path($0.0).matches(Path($0.1)) }
    }
}

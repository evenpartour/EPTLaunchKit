import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Flight path") struct MevoFlightPathTests {
    /// The two full results in ironsight's Xi fixtures: a shot that lands 10.8 m left and a draw.
    static func flights() throws -> [MevoFlightResult] {
        let v = try Vectors.shared
        return try ["XI_SHOT_D4", "XI_DRAW_D4"].map { try MevoFlightResult.decode(v.payload($0)) }
    }

    /// Evaluated at the flight time, the path lands on the device's own landing spot, and its
    /// highest point is the device's maximum height.
    @Test func landsOnTheLandingSpotAtTheApexHeight() throws {
        for f in try Self.flights() {
            let path = try #require(MevoFlightPath(f))
            #expect(path.duration == f.flightTime)
            #expect(abs(path.landing.forward - f.landingPosition[0]) < 0.05, "carry \(f.carryDistance)")
            // The path's side is positive right; the device's lateral positive left.
            #expect(abs(path.landing.side + f.landingPosition[2]) < 0.05, "lateral \(f.landingPosition[2])")
            #expect(abs(path.landing.height) < 0.05)
            #expect(abs(path.apex.height - f.maxHeight) < 0.1, "apex \(f.maxHeight)")
            #expect(path.apex.forward > 0 && path.apex.forward < path.landing.forward)
            let start = path.position(at: 0)
            #expect(abs(start.forward) < 0.01 && abs(start.height) < 0.01 && abs(start.side) < 0.01)
        }
    }

    /// The Xi shot lands 10.8 m to the device's left: on the path, that is a negative side.
    @Test func sideIsPositiveRight() throws {
        let f = try Self.flights()[0]
        #expect(f.landingPosition[2] > 10)
        let path = try #require(MevoFlightPath(f))
        #expect(path.side == f.polyZ.map { -$0 })
        #expect(path.landing.side < -10)
    }

    @Test func forwardFractionRunsFromImpactToLanding() throws {
        let path = try #require(MevoFlightPath(try Self.flights()[0]))
        #expect(path.forwardFraction(at: 0) < 0.01)
        #expect(path.forwardFraction(at: path.duration) == 1)
        // A ball slows down: more than half the carry in the first half of the flight.
        #expect(path.forwardFraction(at: path.duration / 2) > 0.5)
        let fractions = (0 ... 20).map { path.forwardFraction(at: path.duration * Double($0) / 20) }
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
    }

    /// A hand-made path: positions from the polynomials, clamped to the flight, and even points.
    @Test func positionsAndPoints() {
        // forward 10t, height 5t − t², side 1 + t, over 5 s.
        let path = MevoFlightPath(forward: [0, 10], height: [0, 5, -1], side: [1, 1], duration: 5)
        #expect(path.position(at: 2) == MevoFlightPath.Point(forward: 20, height: 6, side: 3))
        #expect(path.position(at: -1) == path.position(at: 0))
        #expect(path.position(at: 9) == path.landing)
        #expect(path.landing == MevoFlightPath.Point(forward: 50, height: 0, side: 6))
        #expect(path.apex == MevoFlightPath.Point(forward: 25, height: 6.25, side: 3.5))
        let points = path.points(count: 6)
        #expect(points.map(\.forward) == [0, 10, 20, 30, 40, 50])
        #expect(path.points(count: 1) == [path.landing])
    }

    /// No path without a flight to draw, or for one that doesn't hold together.
    @Test func noPathWithoutAFlight() throws {
        let good = try Self.flights()[0]
        #expect(MevoFlightPath(good) != nil)
        let broken: [(String, (inout MevoFlightResult) -> Void)] = [
            ("model failure", { $0.launchSpeed = 0 }),
            // Each of these is made to land within 1 m of its carry, so only its own check stops it.
            ("no flight time", { ($0.flightTime, $0.carryDistance) = (0, 0.5) }),
            ("no carry", { ($0.flightTime, $0.carryDistance) = (0.01, 0) }),
            ("carry not a number", { $0.carryDistance = .nan }),
            ("no polynomial", { ($0.polyX, $0.polyY, $0.polyZ, $0.carryDistance) = ([], [], [], 0.5) }),
            ("short height polynomial", { $0.polyY.removeLast() }),
            ("short side polynomial", { $0.polyZ.removeLast() }),
            ("a height coefficient not a number", { $0.polyY[2] = .nan }),
            ("a side coefficient infinite", { $0.polyZ[2] = .infinity }),
            // A path that ends far from its own carry: more than 5% of an 85 m carry short.
            ("lands far short of the carry", { $0.carryDistance *= 1.5 }),
            ("lands 5 m short of the carry", { $0.carryDistance += 5 }),
        ]
        for (what, breakIt) in broken {
            var f = good
            breakIt(&f)
            #expect(MevoFlightPath(f) == nil, "\(what)")
        }
        // Within the tolerance it stands: 3 m off an 85 m carry is under 5%.
        var near = good
        near.carryDistance += 3
        #expect(MevoFlightPath(near) != nil)
        // A short carry has 1 m: a path shrunk to land about 8.6 m out stands 0.8 m off, not 1.5 m.
        var chip = good
        chip.polyX = good.polyX.map { $0 / 10 }
        chip.polyZ = good.polyZ.map { $0 / 10 }
        let landing = MevoFlightPath(
            forward: chip.polyX, height: chip.polyY, side: chip.polyZ, duration: chip.flightTime
        ).landing
        let reach = hypot(landing.forward, landing.side)
        chip.carryDistance = reach + 0.8
        #expect(MevoFlightPath(chip) != nil)
        chip.carryDistance = reach + 1.5
        #expect(MevoFlightPath(chip) == nil)
    }

    @Test func codableRoundTrip() throws {
        let path = try #require(MevoFlightPath(try Self.flights()[1]))
        #expect(try JSONDecoder().decode(MevoFlightPath.self, from: JSONEncoder().encode(path)) == path)
    }
}

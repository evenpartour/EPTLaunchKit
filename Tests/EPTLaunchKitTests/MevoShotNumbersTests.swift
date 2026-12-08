import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Shot numbers") struct MevoShotNumbersTests {
    static let mph = 2.236_936_29
    static let yards = 1.093_613_3

    /// Every optional number, by name, to check none is filled with a default.
    static func filled(_ numbers: MevoShotNumbers) -> Set<String> {
        Set(
            Mirror(reflecting: numbers).children.compactMap { child in
                guard let label = child.label, let value = child.value as? Double? else { return nil }
                return value == nil ? nil : label
            })
    }

    /// A real shot's numbers as FS Golf showed them, set into the Xi fixture in the device's signs:
    /// launch 1.8° left, side spin +948 rpm (curving left), path 2.1° right, face 2.6° left.
    static func shot() throws -> (MevoFlightResult, MevoClubResult) {
        let v = try Vectors.shared
        var d4 = try MevoFlightResult.decode(v.payload("XI_SHOT_D4"))
        d4.launchSpeed = 103.2 / mph
        d4.launchAzimuth = 1.8
        d4.launchElevation = 13.0
        d4.carryDistance = 134 / yards
        d4.backspinRPM = 3918
        d4.sidespinRPM = 948
        d4.landingPosition = [122, 0, 4]
        var ed = try MevoClubResult.decode(v.payload("XI_SHOT_ED"))
        ed.preClubSpeed = 88.9 / mph
        ed.smashFactor = 1.16
        ed.strikeDirection = -2.1
        ed.faceAngle = 2.6
        return (d4, ed)
    }

    /// Directions come out positive right: each of the device's left-positive values is negated.
    @Test func directionsArePositiveRight() throws {
        let (d4, ed) = try Self.shot()
        let n = MevoShotNumbers(flight: d4, club: ed)
        #expect(!n.isEstimated)
        #expect(abs(try #require(n.ballSpeedMPH) - 103.2) < 1e-9)
        #expect(abs(try #require(n.clubSpeedMPH) - 88.9) < 1e-9)
        #expect(n.smashFactor == 1.16)
        #expect(n.launchVertical == 13)
        #expect(n.launchHorizontal == -1.8)
        #expect(abs(try #require(n.carryYards) - 134) < 1e-9)
        #expect(abs(try #require(n.lateralYards) + 4 * Self.yards) < 1e-9)
        // The device's spin result gave an axis of 13.6° left for this shot.
        #expect(abs(try #require(n.spinAxis) + 13.6) < 0.05)
        #expect(n.spinRPM == hypot(3918, 948).rounded())
        #expect(n.clubPath == 2.1)
        #expect(n.faceToTarget == -2.6)
        #expect(abs(try #require(n.faceToPath) - (-2.6 - 2.1)) < 1e-9)
        #expect(n.swingPlaneHorizontal == -ed.swingPlaneHorizontal)
        #expect(n.swingPlaneVertical == ed.swingPlaneVertical)
        // Curve: the lateral less where the start line alone goes, carry × sin(launch right).
        let curve = -4 * Self.yards - 134 * sin(-1.8 * .pi / 180)
        #expect(abs(try #require(n.curveYards) - curve) < 1e-9)
    }

    /// The Xi's full shot fills every number, and a descending ball has a positive descent angle.
    @Test func fullShotFillsEveryNumber() throws {
        let v = try Vectors.shared
        let n = MevoShotNumbers(
            flight: try MevoFlightResult.decode(v.payload("XI_SHOT_D4")),
            club: try MevoClubResult.decode(v.payload("XI_SHOT_ED")))
        let all = Set(Mirror(reflecting: n).children.compactMap(\.label)).subtracting(["isEstimated"])
        #expect(all.count == 21)
        #expect(Self.filled(n) == all)
        #expect(try #require(n.descentAngle) > 0)
    }

    /// A model failure leaves the early estimate: its ball numbers, marked estimated, and no spin,
    /// curve or descent. A no-read gives nothing.
    @Test func estimatedOnly() throws {
        let v = try Vectors.shared
        var d4 = try MevoFlightResult.decode(v.payload("XI_SHOT_D4"))
        d4.launchSpeed = 0
        let e8 = try MevoFlightResultV1.decode(v.payload("XI_SHOT_E8"))
        for n in [
            MevoShotNumbers(flight: d4, club: nil, early: e8), MevoShotNumbers(flight: nil, club: nil, early: e8),
        ] {
            #expect(n.isEstimated)
            #expect(n.ballSpeedMPH == e8.ballVelocity * Self.mph)
            #expect(n.launchHorizontal == -e8.azimuth)
            #expect(n.carryYards == e8.distance * Self.yards)
            #expect(n.lateralYards == -e8.lateral * Self.yards)
            #expect(n.spinRPM == nil && n.spinAxis == nil && n.curveYards == nil && n.descentAngle == nil)
        }
        // A usable full result wins over the estimate.
        let full = MevoShotNumbers(flight: try MevoFlightResult.decode(v.payload("XI_SHOT_D4")), club: nil, early: e8)
        #expect(!full.isEstimated && full.spinRPM != nil)

        let noRead = MevoShotNumbers(
            flight: nil, club: nil, early: try MevoFlightResultV1.decode(v.payload("XI_NO_READ_E8")))
        #expect(Self.filled(noRead).isEmpty)
    }

    /// A launch-only full result (no flight, no spin, launched at 5° or more): launch numbers only.
    @Test func launchOnly() throws {
        var f = try MevoFlightResult.decode((try Vectors.shared).payload("XI_SHOT_D4"))
        (f.carryDistance, f.flightTime, f.maxHeight) = (0, 0, 0)
        (f.backspinRPM, f.sidespinRPM) = (0, 0)
        let n = MevoShotNumbers(flight: f, club: nil)
        #expect(Self.filled(n) == ["ballSpeedMPH", "launchVertical", "launchHorizontal"])
    }

    /// A Mevo+ swing with no ball in club-only mode: club speed, path, attack angle and swing plane,
    /// no ball numbers and no face (its face angle and dynamic loft are 0), so no spin loft.
    @Test func clubOnlySwingHasNoFace() throws {
        let d4 = try MevoFlightResult.decode(FakeShot.noBallD4)
        let ed = try MevoClubResult.decode(FakeShot.noBallED)
        let n = MevoShotNumbers(flight: d4, club: ed)
        #expect(abs(try #require(n.clubSpeedMPH) - 98.0) < 0.1)
        #expect(abs(try #require(n.clubPath) - 8.44) < 0.01)
        #expect(abs(try #require(n.attackAngle) - 3.37) < 0.01)
        #expect(abs(try #require(n.swingPlaneHorizontal) - 10.57) < 0.01)
        #expect(abs(try #require(n.swingPlaneVertical) - 57.77) < 0.01)
        #expect(
            Self.filled(n) == [
                "clubSpeedMPH", "clubPath", "attackAngle", "swingPlaneHorizontal", "swingPlaneVertical",
            ])
        #expect(!n.isEstimated)
    }

    /// A slow chip on a Mevo+: a club speed, flag 0x2000 clear and every angle 0 (FS Golf shows
    /// "-"). A swing plane of 0 isn't measured either. No club speed, no club numbers at all.
    @Test func unmeasuredClubAngles() throws {
        var ed = try MevoClubResult.decode((try Vectors.shared).payload("XI_SHOT_ED"))
        #expect(ed.pathMeasured)
        ed.flags = 0x8004
        (ed.attackAngle, ed.faceAngle, ed.strikeDirection, ed.dynamicLoft) = (0, 0, 0, 0)
        (ed.swingPlaneHorizontal, ed.swingPlaneVertical) = (0, 0)
        #expect(!ed.pathMeasured)
        #expect(Self.filled(MevoShotNumbers(flight: nil, club: ed)) == ["clubSpeedMPH", "smashFactor"])

        ed = try MevoClubResult.decode((try Vectors.shared).payload("XI_SHOT_ED"))
        (ed.swingPlaneHorizontal, ed.swingPlaneVertical) = (0, 0)
        let noPlane = MevoShotNumbers(flight: nil, club: ed)
        #expect(noPlane.swingPlaneHorizontal == nil && noPlane.swingPlaneVertical == nil && noPlane.faceToTarget != nil)

        ed.preClubSpeed = 0
        #expect(Self.filled(MevoShotNumbers(flight: nil, club: ed)).isEmpty)
        let (d4, _) = try Self.shot()
        #expect(MevoShotNumbers(flight: d4, club: nil).clubSpeedMPH == nil)
    }

    /// Flag 0x2000 clear: the path and attack angle read 0 and aren't given, nor anything made
    /// from them, even when the face was read (an Xi's chip). Set, a path of 0 is a real 0.
    @Test func pathFlagDecidesThePath() throws {
        let v = try Vectors.shared
        let chip = try MevoClubResult.decode(v.payload("XI_CHIP_ED"))
        #expect(!chip.pathMeasured)
        let n = MevoShotNumbers(flight: nil, club: chip)
        #expect(n.clubPath == nil && n.attackAngle == nil && n.faceToPath == nil && n.spinLoft == nil)
        #expect(n.faceToTarget != nil && n.dynamicLoft != nil)

        var straight = try MevoClubResult.decode(v.payload("XI_SHOT_ED"))
        straight.strikeDirection = 0
        #expect(MevoShotNumbers(flight: nil, club: straight).clubPath == 0)
    }

    /// Spin loft is the 3D angle between travel and face, not dynamic loft − attack angle.
    @Test func spinLoftIsTheThreeDimensionalAngle() throws {
        #expect(abs(MevoShotNumbers.spinLoft(attackAngle: -4, clubPath: 0, dynamicLoft: 20, faceAngle: 0) - 24) < 1e-9)
        // 4° down, 5° left against a face 20° up, 3° right: 25.25°, more than 24 from the sideways part.
        let skewed = MevoShotNumbers.spinLoft(attackAngle: -4, clubPath: -5, dynamicLoft: 20, faceAngle: 3)
        #expect(abs(skewed - 25.25) < 0.01)
        #expect(MevoShotNumbers.spinLoft(attackAngle: 2, clubPath: 1, dynamicLoft: 2, faceAngle: 1) < 1e-6)
        // A shot's spin loft is the same angle, from its own numbers.
        let (d4, ed) = try Self.shot()
        let n = MevoShotNumbers(flight: d4, club: ed)
        let expected = MevoShotNumbers.spinLoft(
            attackAngle: ed.attackAngle, clubPath: 2.1, dynamicLoft: ed.dynamicLoft, faceAngle: -2.6)
        #expect(try #require(n.spinLoft) == expected)
    }

    /// A record's numbers come from the latest of each result.
    @Test func recordUsesTheLatest() throws {
        let (d4, ed) = try Self.shot()
        var assembler = MevoShotAssembler(wallClock: { _ in Date(timeIntervalSince1970: 0) })
        func env(_ type: UInt8, _ message: MevoMessage) -> MevoEnvelope {
            MevoEnvelope(source: .avr, type: type, payload: [], message: message, received: .zero)
        }
        _ = assembler.observe(env(0xE5, .shotText("BALL TRIGGER: 63 ms")), event: .trigger)
        _ = assembler.observe(env(0xD4, .flightResult(d4)), event: .shotDatum(.flight(d4)))
        var revised = d4
        revised.launchSpeed = 50
        _ = assembler.observe(env(0xED, .clubResult(ed)), event: .shotDatum(.club(ed)))
        let record = try #require(
            assembler.observe(env(0xD4, .flightResult(revised)), event: .shotDatum(.flight(revised))).last)
        #expect(abs(try #require(record.numbers.ballSpeedMPH) - 50 * Self.mph) < 1e-9)
        #expect(record.numbers.clubSpeedMPH != nil)
        #expect(record.numbers == MevoShotNumbers(flight: revised, club: ed))
    }

    @Test func codableRoundTrip() throws {
        let (d4, ed) = try Self.shot()
        let n = MevoShotNumbers(flight: d4, club: ed)
        #expect(try JSONDecoder().decode(MevoShotNumbers.self, from: JSONEncoder().encode(n)) == n)
    }
}

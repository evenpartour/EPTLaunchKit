// Ported from ironsight's testing/fixtures.rs tests ((c) 2026 Eric Thill, MIT; see
// THIRD-PARTY-ironsight.txt): result frames recorded from an Xi, which shares the Mevo+'s result
// layouts. Every field is compared with ironsight's own decode, dumped by examples/launchkit_vectors.rs.

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Mevo+ shot results") struct MevoFixtureTests {
    @Test func spinIsMeasuredFromConfidence200() throws {
        let vectors = try Vectors.shared
        let fixture = try #require(vectors.fixtures.first { $0.type == 0xEF })
        var spin = try MevoSpinResult.decode(vectors.payload(fixture.name))
        spin.pmSpinConfidence = 301
        #expect(spin.isMeasured)
        spin.pmSpinConfidence = 200
        #expect(spin.isMeasured)
        spin.pmSpinConfidence = 101
        #expect(!spin.isMeasured)
        spin.pmSpinConfidence = 0
        #expect(!spin.isMeasured)
    }

    func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    @Test func fixturesDecodeAsIronsightDoes() throws {
        let vectors = try Vectors.shared
        let expected = try Vectors.decodedFixtures()
        #expect(vectors.fixtures.count == 10)
        for fixture in vectors.fixtures {
            let p = vectors.payload(fixture.name)
            let reference = try #require(expected[fixture.name])
            let mine: Any
            switch fixture.type {
            case 0xD4: mine = try MevoFlightResult.decode(p)
            case 0xE8: mine = try MevoFlightResultV1.decode(p)
            case 0xED: mine = try MevoClubResult.decode(p)
            case 0xEF: mine = try MevoSpinResult.decode(p)
            default: Issue.record("type \(fixture.type)"); continue
            }
            let fields = flatten(Mirror(reflecting: mine))
            let referenceFields = flattenJSON(reference)
            #expect(
                fields.count == referenceFields.count,
                "\(fixture.name): \(fields.count) fields vs \(referenceFields.count)")
            for (key, value) in referenceFields {
                let swiftKey = Self.swiftName(key)
                guard let mineValue = fields[swiftKey] else {
                    Issue.record("\(fixture.name): no \(swiftKey) for \(key)")
                    continue
                }
                #expect(abs(mineValue - value) < 1e-9, "\(fixture.name).\(swiftKey): \(mineValue) vs \(value)")
            }
        }
    }

    /// serde's snake_case names → this port's: `launch_speed` → `launchSpeed`, `backspin_rpm` →
    /// `backspinRPM`, `antenna_data` → `antennas`, `num_club_prc_points` → `clubPRCPoints`.
    static func swiftName(_ key: String) -> String {
        let renames = [
            "antenna_data": "antennas", "num_club_prc_points": "clubPRCPoints", "poly_coeffs": "polyCoefficients",
            "spin_rpm": "spinRPM",
        ]
        var parts = key.split(separator: ".").map(String.init)
        parts = parts.map { part in
            if let renamed = renames[part] { return renamed }
            if Int(part) != nil { return part }
            let words = part.split(separator: "_")
            return words.enumerated().map { i, w in
                if w == "rpm" { return "RPM" }
                return i == 0 ? String(w) : w.prefix(1).uppercased() + w.dropFirst()
            }.joined()
        }
        return parts.joined(separator: ".")
    }

    func flatten(_ mirror: Mirror, prefix: String = "") -> [String: Double] {
        var out: [String: Double] = [:]
        for (index, child) in mirror.children.enumerated() {
            let name = prefix + (child.label ?? String(index))
            switch child.value {
            case let v as Double: out[name] = v
            case let v as Int32: out[name] = Double(v)
            case let v as Int16: out[name] = Double(v)
            case let v as UInt8: out[name] = Double(v)
            default:
                out.merge(flatten(Mirror(reflecting: child.value), prefix: name + "."), uniquingKeysWith: { a, _ in a })
            }
        }
        return out
    }

    func flattenJSON(_ value: Any, prefix: String = "") -> [String: Double] {
        var out: [String: Double] = [:]
        if let dict = value as? [String: Any] {
            for (k, v) in dict { out.merge(flattenJSON(v, prefix: prefix + k + "."), uniquingKeysWith: { a, _ in a }) }
        } else if let array = value as? [Any] {
            for (i, v) in array.enumerated() {
                out.merge(flattenJSON(v, prefix: prefix + "\(i)."), uniquingKeysWith: { a, _ in a })
            }
        } else if let number = value as? NSNumber {
            out[String(prefix.dropLast())] = number.doubleValue
        }
        return out
    }

    @Test func spotValues() throws {
        let f = try Vectors.shared
        let d4 = try MevoFlightResult.decode(f.payload("XI_SHOT_D4"))
        #expect((d4.backspinRPM, d4.sidespinRPM) == (7127, -652))
        #expect(
            close(d4.launchAzimuth, 8.141) && close(d4.landingPosition[0], 84.472)
                && close(d4.landingPosition[2], 10.756))
        let e8 = try MevoFlightResultV1.decode(f.payload("XI_SHOT_E8"))
        #expect(e8.backspinRPM == 7157 && close(e8.azimuth, 8.141) && close(e8.lateral, 12.059))
        let ed = try MevoClubResult.decode(f.payload("XI_SHOT_ED"))
        #expect(close(ed.strikeDirection, 11.4) && close(ed.faceAngle, 6.51) && close(ed.swingPlaneHorizontal, 22.29))
        let draw = try MevoFlightResult.decode(f.payload("XI_DRAW_D4"))
        #expect((draw.backspinRPM, draw.sidespinRPM) == (2756, 1464))
        let chip = try MevoFlightResultV1.decode(f.payload("XI_CHIP_E8"))
        #expect(!chip.isNoRead && chip.backspinRPM == 4037)
        #expect(try MevoFlightResultV1.decode(f.payload("XI_NO_READ_E8")).isNoRead)
    }

    @Test func resultPredicates() throws {
        let f = try Vectors.shared
        var d4 = try MevoFlightResult.decode(f.payload("XI_SHOT_D4"))
        #expect(!d4.isModelFailure)
        for speed in [0.0, -0.1, .nan] {
            d4.launchSpeed = speed
            #expect(d4.isModelFailure)
        }
        var raw = f.payload("XI_SHOT_D4")
        raw.replaceSubrange(16 ..< 19, with: [0, 0, 0])
        #expect(try MevoFlightResult.decode(raw).isModelFailure)
        #expect(throws: MevoWireError.payloadTooShort(message: "FlightResult", need: 157, got: 100)) {
            try MevoFlightResult.decode(Array(raw.prefix(100)))
        }
    }

    /// Positive sidespin curves left: the fade (−652) lands right of its launch line, the draw
    /// (+1464) left of it; lateral shares the azimuth's sign.
    @Test func signsFollowTheDevice() throws {
        let f = try Vectors.shared
        for (name, curvesLeft) in [("XI_SHOT_D4", false), ("XI_DRAW_D4", true)] {
            let d4 = try MevoFlightResult.decode(f.payload(name))
            let landing = atan2(d4.landingPosition[2] - d4.startPosition[2], d4.landingPosition[0]) * 180 / .pi
            #expect((landing > d4.launchAzimuth) == curvesLeft)
            #expect((d4.sidespinRPM > 0) == curvesLeft)
            #expect(d4.launchAzimuth > 0 && d4.landingPosition[2] > 0)
        }
        let ed = try MevoClubResult.decode(f.payload("XI_SHOT_ED"))
        let swingDirection = ed.strikeDirection - ed.attackAngle / tan(ed.swingPlaneVertical * .pi / 180)
        #expect(abs(swingDirection - ed.swingPlaneHorizontal) < 0.5)
        #expect(ed.faceAngle < ed.strikeDirection)
    }

    /// Swing H and Swing V, as FS Golf names them, are INT24 at payload bytes 29 and 32, in 0.01°.
    /// The Mevo+'s path is the swing plane's direction plus the attack angle over the tangent of the
    /// plane's tilt (here a club-only swing from a Mevo+ on AVR 0.39).
    @Test func swingPlaneIsSwingHAndV() throws {
        var p = [UInt8](repeating: 0, count: 167)
        p.replaceSubrange(29 ..< 32, with: [0xFF, 0xFB, 0xEB])  // −10.45°
        p.replaceSubrange(32 ..< 35, with: [0x00, 0x16, 0x6D])  // 57.41°
        let ed = try MevoClubResult.decode(p)
        #expect(ed.swingPlaneHorizontal == -10.45 && ed.swingPlaneVertical == 57.41)

        let swing = try MevoClubResult.decode(FakeShot.noBallED)
        let path = swing.swingPlaneHorizontal + swing.attackAngle / tan(swing.swingPlaneVertical * .pi / 180)
        #expect(swing.pathMeasured && abs(path - swing.strikeDirection) < 0.02)
    }
}

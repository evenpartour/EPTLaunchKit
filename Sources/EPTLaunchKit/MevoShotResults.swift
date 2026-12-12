// EPT LaunchKit: a Swift port of ironsight's Mevo+ client (https://github.com/divotmaker/ironsight,
// commit e03bca49). ironsight is (c) 2026 Eric Thill, MIT OR Apache-2.0; see NOTICE and
// THIRD-PARTY-ironsight.txt. Ported from src/protocol/shot.rs.
//
// Sign convention: values are as the device measures them, positive to the LEFT of the target line
// seen from behind the ball: lateral positions and velocities (the third element of
// [forward, vertical, lateral]), launch azimuth, sidespin (positive curves left), club path, face
// angle and swing plane direction. An app that shows positive right must negate them.

import Foundation

/// The full ball-flight result (0xD4), one or more a shot. Distances m, speeds m/s, angles °.
public struct MevoFlightResult: Equatable, Sendable, Codable {
    /// The device's shot counter.
    public var total: Int32
    public var trackTime: Double
    public var startPosition: [Double]
    public var launchSpeed: Double
    /// Positive left.
    public var launchAzimuth: Double
    public var launchElevation: Double
    public var carryDistance: Double
    public var flightTime: Double
    public var maxHeight: Double
    /// [forward, vertical, lateral], lateral positive left.
    public var landingPosition: [Double]
    public var backspinRPM: Int32
    /// Positive curves left.
    public var sidespinRPM: Int32
    public var riflespinRPM: Int32
    public var landingSpinRPM: [Int32]
    public var landingVelocity: [Double]
    /// Not populated by the DSP.
    public var totalDistance: Double
    /// Not populated by the DSP.
    public var rollDistance: Double
    public var finalPosition: [Double]
    public var clubheadSpeed: Double
    public var clubStrikeDirection: Double
    public var clubAttackAngle: Double
    public var clubheadSpeedPost: Double
    public var clubSwingPlaneTilt: Double
    public var clubSwingPlaneRotation: Double
    public var clubEffectiveLoft: Double
    public var clubFaceAngle: Double
    public var polyScale: Int32
    /// Trajectory polynomial coefficients (5th order), already divided by the scale.
    public var polyX: [Double]
    public var polyY: [Double]
    public var polyZ: [Double]

    /// The device's "distance model failed" result: launch speed 0 or not a number. Its E8 may
    /// still stand.
    public var isModelFailure: Bool { launchSpeed.isNaN || launchSpeed <= 0 }

    /// Decodes a 0xD4 payload.
    public static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoFlightResult {
        try MevoCodec.check(p, 0, 157, "FlightResult")
        func s(_ o: Int) throws(MevoWireError) -> Double { try MevoCodec.int24(p, o, scale: 1000) }
        func i(_ o: Int) throws(MevoWireError) -> Int32 { try MevoCodec.int24(p, o) }
        let polyScale = try i(109)
        let ps = polyScale == 0 ? 1 : Double(polyScale)
        var x: [Double] = []
        var y: [Double] = []
        var z: [Double] = []
        for k in 0 ..< 5 {
            x.append(Double(try i(112 + k * 3)) / ps)
            y.append(Double(try i(127 + k * 3)) / ps)
            z.append(Double(try i(142 + k * 3)) / ps)
        }
        return MevoFlightResult(
            total: try i(1), trackTime: try s(4), startPosition: [try s(7), try s(10), try s(13)],
            launchSpeed: try s(16), launchAzimuth: try s(19), launchElevation: try s(22), carryDistance: try s(25),
            flightTime: try s(28), maxHeight: try s(31), landingPosition: [try s(34), try s(37), try s(40)],
            backspinRPM: try i(43), sidespinRPM: try i(46), riflespinRPM: try i(49),
            landingSpinRPM: [try i(52), try i(55), try i(58)], landingVelocity: [try s(61), try s(64), try s(67)],
            totalDistance: try s(70), rollDistance: try s(73), finalPosition: [try s(76), try s(79), try s(82)],
            clubheadSpeed: try s(85), clubStrikeDirection: try s(88), clubAttackAngle: try s(91),
            clubheadSpeedPost: try s(94),
            clubSwingPlaneTilt: try s(97), clubSwingPlaneRotation: try s(100), clubEffectiveLoft: try s(103),
            clubFaceAngle: try s(106), polyScale: polyScale, polyX: x, polyY: y, polyZ: z)
    }
}

/// The early flight result (0xE8), sent before the D4: an estimate that later results revise.
public struct MevoFlightResultV1: Equatable, Sendable, Codable {
    public var total: Int32
    public var clubVelocity: Double
    public var ballVelocity: Double
    public var flightTime: Double
    public var distance: Double
    public var height: Double
    /// Positive left.
    public var lateral: Double
    public var elevation: Double
    /// Positive left.
    public var azimuth: Double
    public var trackedTime: Double
    public var drag: Double
    public var backspinRPM: Int32
    public var sidespinRPM: Int32
    public var acceleration: Double
    public var clubStrikeDirection: Double
    public var polyScale: Int32
    public var polyX: [Double]
    public var polyY: [Double]
    public var polyZ: [Double]

    /// Triggered but tracked no ball: ball velocity 0 or not a number.
    public var isNoRead: Bool { ballVelocity.isNaN || ballVelocity <= 0 }

    /// Decodes a 0xE8 payload.
    public static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoFlightResultV1 {
        try MevoCodec.check(p, 0, 94, "FlightResultV1")
        func s(_ o: Int) throws(MevoWireError) -> Double { try MevoCodec.int24(p, o, scale: 1000) }
        func i(_ o: Int) throws(MevoWireError) -> Int32 { try MevoCodec.int24(p, o) }
        let polyScale = try i(46)
        let ps = polyScale == 0 ? 1 : max(Double(polyScale), 1)
        var x: [Double] = []
        var y: [Double] = []
        var z: [Double] = []
        for k in 0 ..< 5 {
            x.append(Double(try i(49 + k * 3)) / ps)
            y.append(Double(try i(64 + k * 3)) / ps)
            z.append(Double(try i(79 + k * 3)) / ps)
        }
        return MevoFlightResultV1(
            total: try i(1), clubVelocity: try s(4), ballVelocity: try s(7), flightTime: try s(10), distance: try s(13),
            height: try s(16), lateral: try s(19), elevation: try s(22), azimuth: try s(25), trackedTime: try s(28),
            drag: try MevoCodec.int24(p, 31, scale: 1_000_000), backspinRPM: try i(34), sidespinRPM: try i(37),
            acceleration: try s(40), clubStrikeDirection: try s(43), polyScale: polyScale, polyX: x, polyY: y, polyZ: z)
    }
}

/// The club result (0xED), sent during the shot and again for the 0x6D request.
public struct MevoClubResult: Equatable, Sendable, Codable {
    public var clubPRCPoints: UInt8
    /// Bit 0x2000: the club's path and attack angle were measured (``pathMeasured``).
    public var flags: Int32
    public var preClubSpeed: Double
    public var postClubSpeed: Double
    /// Club path, positive left. On a Mevo+ it is ``swingPlaneHorizontal`` + ``attackAngle`` ÷
    /// tan(``swingPlaneVertical``): within 0.03° on 95% of 484 club results with a measured path
    /// (``pathMeasured``), 0.3° at worst.
    public var strikeDirection: Double
    public var attackAngle: Double
    /// Positive left.
    public var faceAngle: Double
    public var dynamicLoft: Double
    public var smashFactor: Double
    public var dispersionCorrection: Double
    /// The swing plane's direction, degrees, positive left: FS Golf's "Swing H" (INT24 at payload
    /// byte 29, in 0.01°). For a swing with no ball FS Golf shows it as it is, to 0.05°; with a ball
    /// and the Raw Fusion camera tracking the shot, FS Golf shows a value of its own instead.
    public var swingPlaneHorizontal: Double
    /// The swing plane's tilt from the ground, degrees: FS Golf's "Swing V" (INT24 at payload byte
    /// 32, in 0.01°), shown by FS Golf as ``swingPlaneHorizontal`` is.
    public var swingPlaneVertical: Double
    public var clubAzimuth: Double
    public var clubElevation: Double
    public var clubOffset: Double
    public var clubHeight: Double
    public var polyScale: Int32
    /// Twelve 3-coefficient club polynomials, divided by the scale: pre/post v, x, y, z, YX, ZX.
    public var polyCoefficients: [[Double]]
    public var preImpactTime: Double
    public var postImpactTime: Double
    public var clubToBallTime: Double

    /// Decodes a 0xED payload.
    public static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoClubResult {
        try MevoCodec.check(p, 0, 167, "ClubResult")
        func c(_ o: Int) throws(MevoWireError) -> Double { try MevoCodec.int24(p, o, scale: 100) }
        func m(_ o: Int) throws(MevoWireError) -> Double { try MevoCodec.int24(p, o, scale: 1000) }
        let polyScale = try MevoCodec.int24(p, 47)
        let ps = polyScale == 0 ? 1 : Double(polyScale)
        var coefficients: [[Double]] = []
        for array in 0 ..< 12 {
            var row: [Double] = []
            for k in 0 ..< 3 { row.append(Double(try MevoCodec.int24(p, 50 + array * 9 + k * 3)) / ps) }
            coefficients.append(row)
        }
        return MevoClubResult(
            clubPRCPoints: p[1], flags: try MevoCodec.int24(p, 2), preClubSpeed: try c(5), postClubSpeed: try c(8),
            strikeDirection: try c(11), attackAngle: try c(14), faceAngle: try c(17), dynamicLoft: try c(20),
            smashFactor: try m(23), dispersionCorrection: try m(26), swingPlaneHorizontal: try c(29),
            swingPlaneVertical: try c(32), clubAzimuth: try c(35), clubElevation: try c(38), clubOffset: try m(41),
            clubHeight: try m(44), polyScale: polyScale, polyCoefficients: coefficients,
            preImpactTime: try c(158), postImpactTime: try c(161), clubToBallTime: try c(164))
    }
}

/// The spin result (0xEF). Spin axis is positive left like the other directions (an axis of 13.6°
/// came with D4 sidespin +948 rpm on a Mevo+ on AVR firmware 0.39).
public struct MevoSpinResult: Equatable, Sendable, Codable {
    /// One antenna group's spin estimate in one range bin.
    public struct Antenna: Equatable, Sendable, Codable {
        public var spinRPM: Int16
        public var peak: Double
        public var snr: Int16
    }

    public var version: UInt8
    /// 5 antenna groups × 3 range bins.
    public var antennas: [[Antenna]]
    public var pmSpinRaw: Int16
    /// The device's total spin as measured from the radar's spin signal.
    public var pmSpinFinal: Int16
    /// How sure the device is of ``pmSpinFinal``. Read from data, not documented: at 200 or more
    /// the spin the device reports is ``pmSpinFinal``; at 100–101 (or 0) it reports ``launchSpin``
    /// instead. See ``isMeasured``.
    public var pmSpinConfidence: Int16
    public var liftSpin: Int16
    public var spinValidateExpected: Int16
    public var spinValidateLow: Int16
    public var spinValidateHigh: Int16
    public var spinValidateScaling: Int16
    public var spinMethod: UInt8
    public var spinFlags: Int32
    /// A spin estimated from launch conditions; what the device reports when it couldn't measure
    /// spin (``isMeasured`` false). On chips it ran at about 101 rpm per mph of ball speed.
    public var launchSpin: Int16
    public var amSpin: Int16
    public var pmSpin: Int16
    /// Degrees, positive left.
    public var spinAxis: Double
    public var aodSpin: Int16
    public var pllSpin: Int16

    /// Whether the device measured this spin (``pmSpinConfidence`` 200 or more) rather than
    /// estimating it from launch (``launchSpin``). On one Mevo+ indoors in limited flight, 16 of
    /// 92 shots were measured, 2 of 20 chips among them; every chip with a spin axis of exactly 0
    /// was estimated. Treat an estimated spin, and its axis, as a guess.
    public var isMeasured: Bool { pmSpinConfidence >= 200 }

    /// Decodes a 0xEF payload.
    public static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoSpinResult {
        try MevoCodec.check(p, 0, 138, "SpinResult")
        func h(_ o: Int) throws(MevoWireError) -> Int16 { try MevoCodec.int16(p, o) }
        var antennas: [[Antenna]] = []
        for group in 0 ..< 5 {
            var bins: [Antenna] = []
            for bin in 0 ..< 3 {
                let base = 1 + (group * 3 + bin) * 7
                bins.append(
                    Antenna(
                        spinRPM: try h(base), peak: try MevoCodec.int24(p, base + 2, scale: 1000), snr: try h(base + 5))
                )
            }
            antennas.append(bins)
        }
        return MevoSpinResult(
            version: p[0], antennas: antennas, pmSpinRaw: try h(106), pmSpinFinal: try h(108),
            pmSpinConfidence: try h(110),
            liftSpin: try h(112), spinValidateExpected: try h(114), spinValidateLow: try h(116),
            spinValidateHigh: try h(118),
            spinValidateScaling: try h(120), spinMethod: p[122], spinFlags: try MevoCodec.int24(p, 123),
            launchSpin: try h(126),
            amSpin: try h(128), pmSpin: try h(130), spinAxis: try MevoCodec.int16(p, 132, scale: 10),
            aodSpin: try h(134),
            pllSpin: try h(136))
    }
}

extension String {
    var isBallTrigger: Bool { contains("BALL TRIGGER") }
    /// "CLUB TRIGGER": a swing with no ball, in a mode with the club trigger on (`MevoMode.clubOnly`).
    var isClubTrigger: Bool { contains("CLUB TRIGGER") }
    var isTrigger: Bool { isBallTrigger || isClubTrigger }
    var isProcessed: Bool { contains("PROCESSED") }
    var isIdle: Bool { contains("IDLE") }
    /// An "ARMED…" text that is not "ARMED CANCELLED".
    var isArmedText: Bool { contains("ARMED") && !contains("CANCELLED") }
}

extension MevoClubResult {
    /// The club's path and attack angle were measured: flag bit 0x2000. Without it both read 0
    /// and mean nothing (FS Golf shows "-"); the face angle and dynamic loft can still be measured
    /// (an Xi's camera reads them on a chip). On a Mevo+ the bit was set on every shot with a
    /// path and clear on every slow chip without one (142 shots, two sessions).
    public var pathMeasured: Bool { flags & 0x2000 != 0 }
}

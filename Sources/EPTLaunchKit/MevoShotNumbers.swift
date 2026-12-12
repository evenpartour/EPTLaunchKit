import Foundation

/// The numbers a golfer reads for a shot, from its results, in the units and signs FlightScope's
/// FS Golf shows: mph, yards, feet, seconds, rpm and degrees.
///
/// **Directions are positive to the RIGHT** of the target line seen from behind the ball, as FS
/// Golf shows them: launch direction, lateral, curve, spin axis, club path, face angles and the
/// swing plane direction. The device's, and the rest of this package's, are positive to the left,
/// so those values are negated here.
///
/// A value the device didn't measure is nil, never 0: no ball numbers for a swing with no ball, no
/// carry for a ball that didn't fly, no face for a club result without one.
public struct MevoShotNumbers: Equatable, Sendable, Codable {
    /// Ball speed, mph.
    public var ballSpeedMPH: Double?
    /// Vertical launch angle, degrees up.
    public var launchVertical: Double?
    /// Horizontal launch angle, degrees, positive right.
    public var launchHorizontal: Double?
    /// Carry, yards: the straight-line distance to where the ball lands.
    public var carryYards: Double?
    /// The flight's highest point, feet.
    public var heightFeet: Double?
    /// Impact to landing, seconds.
    public var flightTimeSeconds: Double?
    /// Where the ball lands, yards right of the target line.
    public var lateralYards: Double?
    /// How far the ball curved off its start line by landing, yards, positive right: the lateral
    /// less where the launch direction alone would have taken it.
    public var curveYards: Double?
    /// The ball's angle of descent at landing, degrees below level.
    public var descentAngle: Double?
    /// Total spin, rpm, from the back spin and side spin of the full result.
    public var spinRPM: Double?
    /// Spin axis, degrees, positive right (the ball curves right).
    public var spinAxis: Double?
    /// Club speed before impact, mph.
    public var clubSpeedMPH: Double?
    /// Ball speed ÷ club speed, as the device reports it.
    public var smashFactor: Double?
    /// Attack angle, degrees, positive up.
    public var attackAngle: Double?
    /// Club path, degrees, positive right (in to out for a right-handed golfer).
    public var clubPath: Double?
    /// Face angle to the target line at impact, degrees, positive right (open for a right-handed
    /// golfer).
    public var faceToTarget: Double?
    /// Face angle to the club path, degrees, positive right: ``faceToTarget`` − ``clubPath``.
    public var faceToPath: Double?
    /// The loft the face presented at impact, degrees.
    public var dynamicLoft: Double?
    /// Spin loft, degrees: the 3D angle between the club's travel and the face
    /// (``spinLoft(attackAngle:clubPath:dynamicLoft:faceAngle:)``).
    public var spinLoft: Double?
    /// The swing plane's direction, degrees, positive right: FS Golf's "Swing H" for a swing with
    /// no ball (``MevoClubResult/swingPlaneHorizontal``).
    public var swingPlaneHorizontal: Double?
    /// The swing plane's tilt from the ground, degrees: FS Golf's "Swing V" for a swing with no ball.
    public var swingPlaneVertical: Double?
    /// Only the early estimate (0xE8) was there, no usable full result (0xD4): the ball numbers are
    /// the device's first guess, and there is no spin, curve or descent.
    public var isEstimated: Bool

    /// The numbers from a shot's results. A full result that is a model failure
    /// (``MevoFlightResult/isModelFailure``) is not used; then the early estimate gives the ball
    /// numbers, unless it is a no-read (``MevoFlightResultV1/isNoRead``).
    ///
    /// The club numbers need a club speed. The path, attack angle and swing plane are given only
    /// when the device says it measured them (``MevoClubResult/pathMeasured``); the face angle and
    /// dynamic loft only when they aren't both 0 (a swing with no ball has a path but no face);
    /// face to path and spin loft only with both. The swing plane is also left out when it is 0.
    public init(flight: MevoFlightResult?, club: MevoClubResult?, early: MevoFlightResultV1? = nil) {
        let usable = flight.flatMap { $0.isModelFailure ? nil : $0 }
        isEstimated = usable == nil && early != nil
        if let f = usable, f.launchSpeed > 0 {
            setBall(f)
        } else if usable == nil, let e = early, !e.isNoRead {
            setEstimate(e)
        }
        if let c = club, c.preClubSpeed > 0 { setClub(c) }
    }

    /// Metres per second to mph.
    static let mph = 2.236_936_29
    /// Metres to yards.
    static let yards = 1.093_613_3
    /// Metres to feet.
    static let feet = 3.280_839_9

    /// A finite value, or nil.
    private static func finite(_ value: Double) -> Double? { value.isFinite ? value : nil }

    /// An element of a [forward, vertical, lateral] triple, or NaN (so no value) if it is short.
    private static func element(_ index: Int, of triple: [Double]) -> Double {
        index < triple.count ? triple[index] : .nan
    }

    private mutating func setBall(_ f: MevoFlightResult) {
        let flew = [f.carryDistance, f.flightTime, f.maxHeight].allSatisfy { $0.isFinite && $0 > 0 }
        ballSpeedMPH = Self.finite(f.launchSpeed * Self.mph)
        launchVertical = Self.finite(f.launchElevation)
        launchHorizontal = Self.finite(-f.launchAzimuth)
        if flew {
            let carry = f.carryDistance * Self.yards
            let lateral = -Self.element(2, of: f.landingPosition) * Self.yards
            carryYards = Self.finite(carry)
            heightFeet = Self.finite(f.maxHeight * Self.feet)
            flightTimeSeconds = Self.finite(f.flightTime)
            lateralYards = Self.finite(lateral)
            curveYards = Self.finite(lateral - carry * sin(-f.launchAzimuth * .pi / 180))
            let v = f.landingVelocity
            let (forward, vertical, side) = (Self.element(0, of: v), Self.element(1, of: v), Self.element(2, of: v))
            if vertical < 0 { descentAngle = Self.finite(atan2(-vertical, hypot(forward, side)) * 180 / .pi) }
        }
        // A launch-only result (the launch tracked, not the flight) has no carry, flight time or
        // height and no spin, so it gives the launch numbers alone.
        if f.backspinRPM != 0 || f.sidespinRPM != 0 {
            let back = Double(f.backspinRPM)
            let side = -Double(f.sidespinRPM)  // positive right
            spinRPM = Self.finite(hypot(back, side).rounded())
            spinAxis = Self.finite(atan2(side, back) * 180 / .pi)
        }
    }

    private mutating func setEstimate(_ e: MevoFlightResultV1) {
        ballSpeedMPH = Self.finite(e.ballVelocity * Self.mph)
        launchVertical = Self.finite(e.elevation)
        launchHorizontal = Self.finite(-e.azimuth)
        if [e.distance, e.flightTime, e.height].allSatisfy({ $0.isFinite && $0 > 0 }) {
            carryYards = Self.finite(e.distance * Self.yards)
            heightFeet = Self.finite(e.height * Self.feet)
            flightTimeSeconds = Self.finite(e.flightTime)
            lateralYards = Self.finite(-e.lateral * Self.yards)
        }
    }

    private mutating func setClub(_ c: MevoClubResult) {
        clubSpeedMPH = Self.finite(c.preClubSpeed * Self.mph)
        if c.smashFactor > 0 { smashFactor = Self.finite(c.smashFactor) }
        // A shot can come with a club speed but no path (FS Golf shows "-"): the device says so
        // in its flags. With no ball there is no face: a face angle and dynamic loft of exactly 0.
        let pathMeasured = c.pathMeasured
        let faceMeasured = c.faceAngle != 0 || c.dynamicLoft != 0
        let path = -c.strikeDirection
        let face = -c.faceAngle
        if pathMeasured {
            attackAngle = Self.finite(c.attackAngle)
            clubPath = Self.finite(path)
        }
        if faceMeasured {
            faceToTarget = Self.finite(face)
            dynamicLoft = Self.finite(c.dynamicLoft)
        }
        if pathMeasured, faceMeasured {
            faceToPath = Self.finite(face - path)
            spinLoft = Self.finite(
                Self.spinLoft(attackAngle: c.attackAngle, clubPath: path, dynamicLoft: c.dynamicLoft, faceAngle: face))
        }
        if pathMeasured, c.swingPlaneVertical != 0 || c.swingPlaneHorizontal != 0 {
            swingPlaneHorizontal = Self.finite(-c.swingPlaneHorizontal)
            swingPlaneVertical = Self.finite(c.swingPlaneVertical)
        }
    }

    /// Spin loft, degrees: the 3D angle between the club's direction of travel (attack angle up,
    /// path sideways) and the face's normal (dynamic loft up, face angle sideways). The path and
    /// face angle must share one sign convention, either. It matched FS Golf's Spin Loft within
    /// 0.12° on 232 real shots, where dynamic loft − attack angle was off by up to 2°.
    public static func spinLoft(attackAngle: Double, clubPath: Double, dynamicLoft: Double, faceAngle: Double)
        -> Double
    {
        func direction(up: Double, side: Double) -> (Double, Double, Double) {
            let u = up * .pi / 180
            let s = side * .pi / 180
            return (cos(u) * cos(s), sin(u), cos(u) * sin(s))
        }
        let a = direction(up: attackAngle, side: clubPath)
        let b = direction(up: dynamicLoft, side: faceAngle)
        let dot = max(-1, min(1, a.0 * b.0 + a.1 * b.1 + a.2 * b.2))
        return acos(dot) * 180 / .pi
    }
}

extension MevoShotRecord {
    /// The shot's numbers as a golfer reads them, from the latest of each result, directions
    /// positive right. See ``MevoShotNumbers``.
    public var numbers: MevoShotNumbers { MevoShotNumbers(flight: flight, club: club, early: early) }
}

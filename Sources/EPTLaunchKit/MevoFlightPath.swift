import Foundation

/// A ball's flight as the Mevo+ measured it: where the ball is over time, from the trajectory
/// polynomials each full result (0xD4) carries. The carry only: roll is not in it.
///
/// Each axis is a polynomial in seconds since impact, `c₀ + c₁t + c₂t² + …`, in metres: the
/// result's `polyX`, `polyY` and `polyZ` as decoded (already divided by `polyScale`).
///
/// **The side is positive to the RIGHT** of the target line seen from behind the ball. The
/// device's lateral, and the rest of this package's, is positive to the left, so `polyZ` is
/// negated.
///
/// On one Mevo+ (AVR 0.39, limited flight), evaluated at the flight time every path landed within
/// 3 cm of the device's own landing spot, and its highest point was the device's maximum height
/// within 9 cm.
public struct MevoFlightPath: Equatable, Sendable, Codable {
    /// Downrange coefficients, metres (`c₀` first).
    public var forward: [Double]
    /// Height coefficients, metres up (`c₀` first).
    public var height: [Double]
    /// Side coefficients, metres, positive right (`c₀` first).
    public var side: [Double]
    /// Impact to landing, seconds.
    public var duration: Double

    /// A path from its coefficients, metres, side positive right, and its duration, seconds.
    public init(forward: [Double], height: [Double], side: [Double], duration: Double) {
        self.forward = forward
        self.height = height
        self.side = side
        self.duration = duration
    }

    /// The path of a full result. Nil for a model failure
    /// (``MevoFlightResult/isModelFailure``), a ball that didn't fly (no carry or flight time, as
    /// for a swing with no ball), polynomials that are missing, of different lengths or not
    /// finite, or a path that doesn't land within the larger of 1 m and 5% of the result's carry
    /// (the straight-line distance to the landing spot).
    public init?(_ flight: MevoFlightResult) {
        guard !flight.isModelFailure,
            flight.carryDistance.isFinite, flight.carryDistance > 0,
            flight.flightTime.isFinite, flight.flightTime > 0,
            !flight.polyX.isEmpty, flight.polyY.count == flight.polyX.count,
            flight.polyZ.count == flight.polyX.count,
            (flight.polyX + flight.polyY + flight.polyZ).allSatisfy(\.isFinite)
        else { return nil }
        self.init(
            forward: flight.polyX, height: flight.polyY, side: flight.polyZ.map { -$0 },
            duration: flight.flightTime)
        let landing = self.landing
        guard abs(hypot(landing.forward, landing.side) - flight.carryDistance) < max(1, flight.carryDistance * 0.05)
        else { return nil }
    }

    /// A point of the flight, metres.
    public struct Point: Equatable, Sendable, Codable {
        /// Downrange.
        public var forward: Double
        /// Up.
        public var height: Double
        /// Right of the target line (positive right).
        public var side: Double

        /// A point, metres: downrange, up, right.
        public init(forward: Double, height: Double, side: Double) {
            self.forward = forward
            self.height = height
            self.side = side
        }
    }

    /// Where the ball is `t` seconds after impact, clamped to the flight.
    public func position(at t: Double) -> Point {
        let t = min(max(t, 0), duration)
        return Point(
            forward: Self.evaluate(forward, t), height: Self.evaluate(height, t), side: Self.evaluate(side, t))
    }

    /// Where it lands: its position at ``duration``.
    public var landing: Point { position(at: duration) }

    /// Its highest point, sampled at 241 even steps in time.
    public var apex: Point { points(count: 241).max { $0.height < $1.height } ?? landing }

    /// `count` points evenly spaced in time, impact to landing; just the landing for fewer than 2.
    public func points(count: Int) -> [Point] {
        guard count > 1 else { return [landing] }
        return (0 ..< count).map { position(at: duration * Double($0) / Double(count - 1)) }
    }

    /// How far downrange it has come at `t` seconds, as a fraction of the carry: 0 at impact, 1
    /// landed. A ball slows, so it runs ahead of the fraction of the flight time.
    public func forwardFraction(at t: Double) -> Double {
        let carry = landing.forward
        guard carry > 0 else { return t >= duration ? 1 : 0 }
        return min(1, max(0, position(at: t).forward / carry))
    }

    /// A polynomial's value at `t`, coefficients `c₀` first.
    static func evaluate(_ coefficients: [Double], _ t: Double) -> Double {
        coefficients.reversed().reduce(0) { $0 * t + $1 }
    }
}

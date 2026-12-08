import Foundation

/// The swing's low point, which the Mevo+ doesn't send: inches from the ball to the bottom of the
/// swing arc, positive after the ball (the club still coming down at impact), negative before it.
///
/// It treats the swing as a circle of radius `R` tilted at the vertical swing plane, so the attack
/// angle within that plane is AOA ÷ sin(plane), and the bottom of the circle sits
/// −R × sin(that angle) from the ball. FlightScope's FS Golf export fits this formula: with
/// R = 0.5 × club length + 23.4 in, 156 low points from one session matched to a median 0.08 in.
public enum MevoLowPoint {
    /// The swing radius for a club of this length, inches.
    public static func radius(clubLengthInches length: Double) -> Double { 0.5 * length + 23.4 }

    /// Inches from the ball to the low point, positive after it. Nil when the vertical swing plane is
    /// outside 20–90°: real swings read 40–70°, and a plane of a few degrees is a misread.
    public static func inches(attackAngle: Double, swingPlaneVertical: Double, radius: Double) -> Double? {
        guard swingPlaneVertical >= 20, swingPlaneVertical <= 90 else { return nil }
        return -radius * sin(attackAngle * .pi / 180 / sin(swingPlaneVertical * .pi / 180))
    }
}

extension MevoClubResult {
    /// The swing's low point for a club this long, inches, positive after the ball; nil when the
    /// swing plane is a misread. See ``MevoLowPoint``.
    public func lowPoint(clubLengthInches length: Double) -> Double? {
        guard length > 20 else { return nil }
        return MevoLowPoint.inches(
            attackAngle: attackAngle, swingPlaneVertical: swingPlaneVertical,
            radius: MevoLowPoint.radius(clubLengthInches: length))
    }
}

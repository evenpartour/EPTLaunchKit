import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Low point") struct MevoLowPointTests {
    @Test func radiusFromLength() {
        #expect(abs(MevoLowPoint.radius(clubLengthInches: 38) - 42.4) < 1e-9)
        #expect(abs(MevoLowPoint.radius(clubLengthInches: 45.5) - 46.15) < 1e-9)
    }

    /// A descending 5-iron bottoms out after the ball, a rising driver before it: the signs and sizes
    /// FS Golf shows (a good 5-iron about +3 in, a good driver about −3 in).
    @Test func ironAfterBallDriverBefore() throws {
        let iron = try #require(MevoLowPoint.inches(attackAngle: -3, swingPlaneVertical: 57, radius: 42.4))
        #expect(abs(iron - 2.645) < 0.01)
        let driver = try #require(MevoLowPoint.inches(attackAngle: 4, swingPlaneVertical: 48, radius: 46.15))
        #expect(driver < -4 && driver > -5)
    }

    @Test func misreadPlaneGivesNothing() {
        #expect(MevoLowPoint.inches(attackAngle: -3, swingPlaneVertical: 2.5, radius: 42.4) == nil)
        #expect(MevoLowPoint.inches(attackAngle: -3, swingPlaneVertical: 91, radius: 42.4) == nil)
    }

    @Test func fromARecordedClubResult() throws {
        let club = try MevoClubResult.decode(try Vectors.shared.payload("XI_SHOT_ED"))
        let expected = MevoLowPoint.inches(
            attackAngle: club.attackAngle, swingPlaneVertical: club.swingPlaneVertical, radius: 42.4)
        #expect(club.lowPoint(clubLengthInches: 38) == expected)
        #expect(club.lowPoint(clubLengthInches: 10) == nil)
    }
}

// Telling when the camera stops tracking, from hand-made camera port messages (made-up GUIDs and
// times, laid out as a Mevo+ on GVP 1.25 sends them).

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Camera tracking") struct MevoCameraTrackingTests {
    static func guid(_ n: Int) -> String { String(format: "{00000000-0000-4000-8000-%012d}", n) }

    static func trigger(_ n: Int) -> MevoGVPTrigger {
        MevoGVPTrigger(guid: guid(n), epochTime: 1_797_000_000 + Double(n))
    }

    static func result(_ n: Int) -> MevoGVPMessage {
        MevoGVPMessage.decode(
            #"{"cameraCalibration":{"cx":0,"cy":0,"distCoeffs":[0,0,0,0,0,0,0,0],"fx":0,"fy":0,"height":0,"position":[0,0,0],"rotation":[0,0,0],"width":0},"guid":"\#(guid(n))","tracks":[],"type":"RESULT","version":1}"#
        )
    }

    static let tooFew = MevoGVPMessage.decode(
        #"{"level":0,"message":"[GVP][2026-01-01 14:00:00.000][370.7/744.8MB][SHMBuffer (0x1)] Too few RAW files found","type":"LOG","version":1}"#
    )

    static let found = MevoGVPMessage.decode(
        #"{"level":1,"message":"[GVP][2026-01-01 14:00:00.000][370.7/744.8MB][SimpleObjectTracker] Found 12 ball points","type":"LOG","version":1}"#
    )

    /// A RESULT about 2 s after the TRIGGER: tracked, and nothing overdue after.
    @Test func resultMeansTracked() {
        var monitor = MevoCameraTrackingMonitor()
        #expect(monitor.isTracking == nil)
        monitor.triggerSent(Self.trigger(1), at: .seconds(10))
        #expect(monitor.nextDeadline == .seconds(16))
        #expect(monitor.received(Self.found, at: .seconds(11)) == [])
        #expect(monitor.received(Self.result(1), at: .seconds(12)) == [.init(guid: Self.guid(1), outcome: .tracked)])
        #expect(monitor.isTracking == true && monitor.waitingShots.isEmpty)
        #expect(monitor.poll(at: .seconds(30)) == [])
    }

    /// "Too few RAW files found" a second after the TRIGGER: that shot is untracked at once, and its
    /// missing RESULT isn't reported again.
    @Test func tooFewRawFilesMeansNotTracked() {
        var monitor = MevoCameraTrackingMonitor()
        #expect(Self.tooFew != .other(type: "LOG"))
        monitor.triggerSent(Self.trigger(1), at: .seconds(10))
        let reports = monitor.received(Self.tooFew, at: .seconds(11))
        #expect(reports == [.init(guid: Self.guid(1), outcome: .tooFewRawFiles)])
        #expect(reports.first?.isTracked == false && monitor.isTracking == false)
        #expect(monitor.poll(at: .seconds(30)) == [])
        // With no shot waiting, the line reports nothing.
        #expect(monitor.received(Self.tooFew, at: .seconds(31)) == [])
    }

    /// No RESULT and no log: the shot is reported when its RESULT is overdue, not before.
    @Test func noResultIsReportedWhenOverdue() {
        var monitor = MevoCameraTrackingMonitor()
        monitor.triggerSent(Self.trigger(1), at: .seconds(10))
        #expect(monitor.poll(at: .milliseconds(15_999)) == [])
        #expect(monitor.poll(at: .seconds(16)) == [.init(guid: Self.guid(1), outcome: .noResult)])
        #expect(monitor.isTracking == false && monitor.nextDeadline == nil)
        // A RESULT that comes later still says the camera tracks again, but reports nothing twice.
        #expect(monitor.received(Self.result(1), at: .seconds(17)) == [])
        #expect(monitor.isTracking == true)
    }

    /// The camera stops and comes back: each shot is reported on its own, the too-few line going to
    /// the oldest waiting shot.
    @Test func outageAndRecovery() {
        var monitor = MevoCameraTrackingMonitor()
        monitor.triggerSent(Self.trigger(1), at: .seconds(0))
        monitor.triggerSent(Self.trigger(2), at: .milliseconds(500))
        #expect(monitor.waitingShots == [Self.guid(1), Self.guid(2)])
        #expect(monitor.received(Self.tooFew, at: .seconds(1)) == [.init(guid: Self.guid(1), outcome: .tooFewRawFiles)])
        #expect(monitor.received(Self.tooFew, at: .seconds(2)) == [.init(guid: Self.guid(2), outcome: .tooFewRawFiles)])
        #expect(monitor.isTracking == false)
        monitor.triggerSent(Self.trigger(3), at: .seconds(60))
        #expect(monitor.received(Self.result(3), at: .seconds(62)) == [.init(guid: Self.guid(3), outcome: .tracked)])
        #expect(monitor.isTracking == true)
    }
}

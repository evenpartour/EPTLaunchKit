// The camera port's (1258) messages, from hand-made examples laid out as FS Golf and a Mevo+ (AVR
// 0.39, GVP 1.25) exchanged them. GUIDs, times and points are made up.

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Camera port messages") struct MevoGVPMessageTests {
    static let guid = "{00000000-0000-4000-8000-000000000001}"

    static func string(_ wire: [UInt8]) -> String { String(decoding: wire.dropLast(), as: UTF8.self) }

    /// The camera's side of a shot: STATUS, LOG, RESULT and MT_VIDEO_AVAILABLE, each with what it
    /// carries.
    @Test func decodesWhatTheCameraSends() throws {
        let status = #"{"bufferStatus":[{"bufferIndex":0,"status":"PROCESSING"}],"type":"STATUS","version":1}"#
        guard case .status(let s) = MevoGVPMessage.decode(status) else { Issue.record("no status"); return }
        #expect(s.bufferStatus.map(\.status) == ["PROCESSING"])

        let log =
            #"{"level":1,"message":"[GVP][2026-01-01 12:00:00.000][402.9/744.8MB][SimpleObjectTracker] Found 12 ball points","type":"LOG","version":1}"#
        guard case .log(let l) = MevoGVPMessage.decode(log) else { Issue.record("no log"); return }
        #expect(l.level == 1 && l.text == "Found 12 ball points" && l.component == "SimpleObjectTracker")
        #expect(l.memoryUsedMB == 402.9)

        let result = """
            {"cameraCalibration":{"cx":0,"cy":0,"distCoeffs":[0,0,0,0,0,0,0,0],"fx":0,"fy":0,"height":0,\
            "position":[0,0,0],"rotation":[0,0,0],"width":0},"guid":"\(Self.guid)","tracks":[\
            {"circularityFactor":[0.8,0.9],"frameNumber":[22,24],"radius":[12.5,11.0],"shutterTime_ms":[1,1],\
            "timestamp":[1797000000.52,1797000000.531],"trackId":0,"u":[370.0,365.5],"v":[300.0,290.25]},\
            {"circularityFactor":[40.0],"frameNumber":[18],"radius":[50.0],"shutterTime_ms":[1],\
            "timestamp":[1797000000.497],"trackId":1,"u":[330.0],"v":[160.0]},\
            {"circularityFactor":[],"frameNumber":[],"radius":[],"shutterTime_ms":[],"timestamp":[],\
            "trackId":5,"u":[],"v":[]}],"type":"RESULT","version":1}
            """
        let decoded = MevoGVPMessage.decode(result)
        guard case .result(let r) = decoded else { Issue.record("no result"); return }
        #expect(decoded.guid == Self.guid && r.cameraCalibration == MevoGVPCalibration())
        #expect(r.ball?.count == 2 && r.club?.count == 1 && r.track(5)?.count == 0 && r.track(2) == nil)
        #expect(r.ball?.v == [300.0, 290.25] && r.ball?.timestamp.last == 1_797_000_000.531)
        #expect(r.club?.shutterTimeMS == [1])

        let video =
            #"{"absolutePath":"/home/ftp/backup/\#(Self.guid)/video.mp4","guid":"\#(Self.guid)","relativePath":"/\#(Self.guid)/video.mp4","type":"MT_VIDEO_AVAILABLE","version":1}"#
        guard case .videoAvailable(let v) = MevoGVPMessage.decode(video) else { Issue.record("no video"); return }
        #expect(v.guid == Self.guid && v.absolutePath.hasSuffix("/video.mp4"))
    }

    /// TRIGGER as FS Golf sends it: the epoch of the radar's trigger text in seconds, the GUID as the
    /// save path, the keys sorted.
    @Test func triggerFromTheTriggerText() throws {
        let text = "BALL TRIGGER: 111 ms back, at Epoch 1797000000500000 us (TrigIndex)"
        let trigger = try #require(MevoGVPTrigger(guid: Self.guid, triggerText: text))
        #expect(trigger.epochTime == 1_797_000_000.5)
        #expect(
            Self.string(trigger.wire)
                == #"{"epochTime":1797000000.5,"frameNumber":0,"guid":"\#(Self.guid)","reprocessPath":"","savePath":"\#(Self.guid)","skipTracking":false,"triggerTimeOffset":0,"type":"TRIGGER","version":6}"#
        )
        #expect(trigger.wire.last == 0)
        #expect(MevoGVPMessage.decode(Self.string(trigger.wire)) == .trigger(trigger))
        #expect(MevoGVPTrigger(triggerText: "BALL TRIGGER: 63 ms") == nil)
        let fresh = MevoGVPTrigger.newGUID()
        #expect(fresh.count == 38 && fresh.first == "{" && fresh.last == "}" && fresh == fresh.lowercased())
    }

    /// The CONFIG FS Golf sends with each TRIGGER in Raw Fusion, field for field.
    @Test func configAsFSGolfSendsIt() {
        let fsGolf = """
            {"bufferConfiguration":{"bufferSizePostTrigger":0,"bufferSizePreTrigger":0},"cameraCalibration":\
            {"cx":0,"cy":0,"distCoeffs":[0,0,0,0,0,0,0,0],"fx":0,"fy":0,"height":0,"position":[0,0,0],\
            "rotation":[0,0,0],"width":0},"cameraConfiguration":{"ROI_height":480,"ROI_maxHeight":0,\
            "ROI_maxWidth":0,"ROI_width":640,"ROI_x":0,"ROI_y":0,"isFreeRun":true,"rotationDegCW":0},\
            "frameNumberInfoEnabled":true,"livePreviewProcessingConfiguration":{"ROI_center_u":0,\
            "ROI_center_v":0,"ROI_height":0,"ROI_width":0,"enabled":false,"rotationDegCW":0},\
            "loggingEnabled":true,"saveVideosEnabled":true,"type":"CONFIG","version":5}
            """
        #expect(Self.string(MevoGVPConfig.rawFusion.wire) == fsGolf)
        #expect(MevoGVPMessage.decode(fsGolf) == .config(.rawFusion))
    }

    /// The two expected tracks differ only in their type.
    @Test func expectedTracksRoundTrip() {
        let ball = MevoGVPExpectedTrack(
            .ball, guid: Self.guid, startTime: 0.03, duration: 0.025, polyU: [364.5, -800, 6000, 0, 0],
            polyV: [324.25, -5000, 40000, 0, 0], polyRadius: [1, 50, 2.4, 0, 0])
        let club = MevoGVPExpectedTrack(
            .club, guid: Self.guid, startTime: 0.03, duration: 0.05, polyU: ball.polyU, polyV: ball.polyV,
            polyRadius: ball.polyRadius)
        #expect(Self.string(ball.wire).contains(#""type":"MT_GOLF_EXPECTED_TRACK""#))
        #expect(Self.string(club.wire).contains(#""type":"MT_GOLF_EXPECTED_CLUB_TRACK""#))
        #expect(MevoGVPMessage.decode(Self.string(ball.wire)) == .expectedTrack(ball))
        #expect(MevoGVPMessage.decode(Self.string(club.wire)) == .expectedTrack(club))
        #expect(MevoGVPMessage.decode(Self.string(club.wire)).guid == Self.guid)
    }

    /// Anything else keeps its type, if it has one.
    @Test func otherMessages() {
        #expect(MevoGVPMessage.decode(#"{"type":"CONFIG_REQUEST","version":1}"#) == .configRequest)
        #expect(MevoGVPMessage.decode(#"{"type":"SOMETHING_NEW","version":1}"#) == .other(type: "SOMETHING_NEW"))
        #expect(MevoGVPMessage.decode(#"{"type":"RESULT","version":1}"#) == .other(type: "RESULT"))
        #expect(MevoGVPMessage.decode("not json") == .other(type: nil))
    }
}

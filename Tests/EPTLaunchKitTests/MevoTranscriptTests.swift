// Differential tests against ironsight ((c) 2026 Eric Thill, MIT; see THIRD-PARTY-ironsight.txt).
// Each transcript is the Rust client run against its FakeDevice::mevo_plus(), recorded poll by
// poll: the frame it received, the frames it sent and the event it returned. The Swift client is
// fed the same frames at the same polls and times, and must send the same bytes and return the
// same events. Only the time sync's epoch (the host clock) differs and is masked, and the
// transcripts in `departures` are not replayed.

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Mevo+ client against ironsight transcripts") struct MevoTranscriptTests {
    /// The settings ironsight's recorded sessions configured: its defaults, the hitting surface
    /// 25 mm above the device (this package's default is 0).
    static let ironsightSettings = MevoSettings(radarCal: MevoRadarCal(rangeMM: 2438, heightMM: 25))

    static let names = [
        "full_session", "armed_on_connect", "pi_first_armed", "arm_refused", "startup_repoll",
        "camera_readback_ignored", "camera_start_refused", "missing_idle", "slow_idle", "watchdog",
        "revised_d4", "unsolicited_during_shot", "mode_change",
    ]

    /// Transcripts the client departs from on purpose, with the reason and the test that covers it
    /// instead.
    static let departures = [
        "arm_refused": "ironsight re-arms at once after a refused arm; this client waits "
            + "MevoSeq.armRetryInterval (about 100 refusals in a few seconds on a Mevo+): "
            + "MevoClientTests.armRefusalsRestartFromTheDspPoll"
    ]

    @Test func everyTranscriptIsCovered() throws {
        #expect(try Vectors.shared.transcripts.map(\.name) == Self.names)
    }

    @Test(arguments: names.filter { departures[$0] == nil }) func replays(_ name: String) throws {
        let transcript = try Vectors.shared.transcript(name)
        var client = MevoClient(epoch: { 1_765_000_000 })
        var steps = transcript.steps.makeIterator()
        var nextStep = steps.next()
        var t = 0
        for poll in 0 ..< transcript.polls {
            for op in transcript.ops where op.poll == poll {
                switch op.op {
                case "handshake": client.handshake()
                case "configureMevo": client.configure(Self.ironsightSettings)
                case "configureCamWarmup": client.configureCamera(.warmup)
                case "configureModeOnly": client.configureMode(op.mode!)
                case "arm": client.arm()
                default: Issue.record("op \(op.op)")
                }
            }
            let step = nextStep?.poll == poll ? nextStep : nil
            if let step {
                nextStep = steps.next()
                #expect(step.tMs == t, "\(name) poll \(poll): time \(t) ms, ironsight \(step.tMs) ms")
                if let recv = step.recv { client.receive(wire: [UInt8](mevoHex: recv)!, at: .milliseconds(t)) }
            }
            var event: MevoClientEvent?
            do {
                event = try client.poll(at: .milliseconds(t))
            } catch {
                #expect(step?.error == "Timeout" && error == .timeout, "\(name) poll \(poll): \(error)")
                return finish(transcript, thrown: "Timeout")
            }
            let sent = client.outbox.map(Self.masked)
            client.outbox.removeAll()
            let expectedSent = (step?.sent ?? []).map { Self.masked(try! MevoFrame(wire: [UInt8](mevoHex: $0)!)) }
            #expect(
                sent == expectedSent,
                "\(name) poll \(poll) at \(t) ms: sent \(sent.map(Self.describe)) vs \(expectedSent.map(Self.describe))"
            )
            #expect(
                event.map(Self.name) == step?.event,
                "\(name) poll \(poll): event \(event.map(Self.name) ?? "none") vs \(step?.event ?? "none")")
            if sent != expectedSent || event.map(Self.name) != step?.event { return }
            if event == nil { t += 1 }
        }
        #expect(nextStep == nil, "\(name): ironsight has steps left")
        #expect(transcript.result == "ok")
    }

    private func finish(_ transcript: Vectors.Transcript, thrown: String) {
        #expect(transcript.result == thrown)
    }

    /// The time sync's epoch is the host clock: compare it as zero.
    static func masked(_ frame: MevoFrame) -> MevoFrame {
        guard frame.type == MevoType.timeSync, frame.payload.count >= 6 else { return frame }
        var f = frame
        f.payload.replaceSubrange(2 ..< 6, with: [0, 0, 0, 0])
        return f
    }

    static func describe(_ frame: MevoFrame) -> String {
        String(format: "%@ 0x%02X %@", frame.destination.description, frame.type, frame.payload.mevoHex)
    }

    /// ironsight's event names as the harness writes them.
    static func name(_ event: MevoClientEvent) -> String {
        switch event {
        case .handshake: "handshake"
        case .disarmed: "disarmed"
        case .configured, .cameraConfigured: "configured"
        case .armed: "armed"
        case .trigger: "trigger"
        case .shotDatum(.flight): "datum:D4"
        case .shotDatum(.early): "datum:E8"
        case .shotDatum(.club): "datum:ED"
        case .shotDatum(.spin): "datum:EF"
        case .shotComplete(let data):
            "shotComplete:" + (data.flight != nil ? "D4" : "") + (data.club != nil ? "ED" : "")
                + (data.spin != nil ? "EF" : "")
        case .keepalive: "keepalive"
        case .cameraSetupUnfinished(let step, _, let refused): "cameraUnfinished:\(step):\(refused)"
        case .message(let env): String(format: "message:%02X", env.type)
        }
    }
}

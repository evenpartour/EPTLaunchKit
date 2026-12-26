import Foundation
import Testing

@testable import EPTLaunchKit

/// The device test modes: any detection mode (club-only for speed training with no ball), the
/// Fusion camera modes after the warm-up, and nothing the device sends ever dropped. Virtual time
/// (the Bench) for the client; a short warm-up over loopback for the connection.
@Suite("Mevo+ test modes") struct MevoTestModesTests {
    static func clubResult() throws -> [UInt8] { try Vectors.shared.payload("XI_SHOT_ED") }

    // MARK: Detection modes

    @Test func modeNamesAndNumbers() {
        #expect(MevoMode.named("club-only") == 12 && MevoMode.named("limited") == 9 && MevoMode.named("outdoor") == 8)
        #expect(MevoMode.named("indoor") == 1 && MevoMode.named("putting") == 3 && MevoMode.named("chipping") == 5)
        #expect(MevoMode.named("13") == 13 && MevoMode.named("Club-Only") == 12 && MevoMode.named("fast") == nil)
        #expect(MevoMode.describe(12) == "club-only (12)" && MevoMode.describe(13) == "mode 13")
    }

    /// Club-only mode goes to the device as A5 [02 00 0C].
    @Test func clubOnlyModeIsConfigured() throws {
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        bench.client.configure(MevoSettings(mode: MevoMode.clubOnly))
        bench.client.configureCamera()
        bench.client.arm()
        try bench.until(within: .seconds(40)) { $0 == .armed }
        #expect(bench.sent().contains("AVR A5 02000c"))
    }

    /// A no-ball swing as a Mevo+ sends it in club-only mode: "CLUB TRIGGER" opens a club-only shot
    /// that completes like a ball shot, with the club result and no ball flight; the 0x36 before
    /// it is unattached.
    @Test func clubTriggerIsAClubOnlyShot() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let firstEvent = bench.events.count
        bench.device.push(shot: FakeShot.noBallSwing())
        try bench.until { $0.isShotComplete }
        let kinds = bench.events.dropFirst(firstEvent).map(MevoTranscriptTests.name).filter { $0 != "keepalive" }
        #expect(kinds.first == "message:36" && kinds.contains("trigger"))

        let shot = try #require(bench.records.last)
        #expect(shot.state == .complete && shot.isClubOnly && shot.triggerText.contains("CLUB TRIGGER"))
        #expect(shot.messages.first?.type == 0xE5 && bench.unattached.contains { $0.type == 0x36 })
        // The device's own signs (directions positive left).
        let club = try #require(shot.club)
        #expect(abs(club.preClubSpeed * 2.236_936_29 - 98.0) < 0.1)
        #expect(abs(club.strikeDirection + 8.44) < 0.01 && abs(club.attackAngle - 3.37) < 0.01)
        #expect(abs(club.swingPlaneHorizontal + 10.57) < 0.01 && abs(club.swingPlaneVertical - 57.77) < 0.01)
        #expect(club.faceAngle == 0 && club.dynamicLoft == 0)
        #expect((shot.flight?.launchSpeed ?? 0) == 0)
    }

    // MARK: Club-only swings and unattached messages

    /// A swing with no ball: club data (ED, EE) with no BALL TRIGGER becomes a club-only shot whose
    /// trigger is the first club message; it settles 3 s after the last club message. Every message
    /// the client decoded is in a shot or unattached: none is dropped.
    @Test func ballLessSwingIsAClubOnlyShot() throws {
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        bench.client.configure(MevoSettings(mode: MevoMode.clubOnly))
        bench.client.configureCamera()
        bench.client.arm()
        try bench.until(within: .seconds(40)) { $0 == .armed }
        #expect(!bench.unattached.isEmpty, "the handshake's replies came outside any shot")

        bench.assembler.settings = MevoSettings(mode: MevoMode.clubOnly)
        bench.device.push(.avr, 0xE3, Array("System State 5\0".utf8))
        try bench.run(for: .milliseconds(50))
        let swingAt = bench.t
        bench.device.push(.avr, 0xED, try Self.clubResult())
        bench.device.push(.avr, 0xEE, [0x05, 1, 2, 3, 4, 5])
        try bench.run(for: .seconds(1))

        let first = try #require(bench.records.first)
        #expect(first.isClubOnly && first.trigger == .club && first.triggerText.isEmpty)
        #expect(first.triggered == swingAt && first.club != nil && first.flight == nil)
        #expect(bench.unattached.contains { $0.type == 0xE3 })

        // Nothing more: it settles.
        #expect(bench.assembler.tick(now: bench.t) == nil)
        let settling = bench.assembler.tick(now: bench.t + MevoShotAssembler.clubOnlySettle)
        let settled = try #require(settling)
        #expect(settled.state == .settled && settled.id == first.id)
        #expect(settled.messages.map(\.type).prefix(2) == [0xED, 0xEE])

        // None dropped: each decoded message is in the shot or unattached.
        let kept = settled.messages.count + bench.unattached.count + bench.assembler.unattached.count
        #expect(kept == bench.receivedCount)

        // The mode it was configured with is kept with it.
        #expect(settled.settings?.mode == MevoMode.clubOnly)
    }

    /// A club result just after a ball shot ended is that shot's late message (unattached), not a
    /// new club-only swing.
    @Test func lateClubDataAfterABallShotIsUnattached() throws {
        var bench = Bench()
        try bench.connectAndArm()
        bench.device.push(shot: try FakeShot.fullSwing())
        try bench.until { $0.isShotComplete }
        bench.device.push(.avr, 0xED, try Self.clubResult())
        try bench.run(for: .milliseconds(200))
        #expect(!bench.records.contains { $0.isClubOnly })
        #expect(bench.unattached.last?.type == 0xED)
    }

    // MARK: Fusion

    /// The Raw Fusion configuration FS Golf sends a Mevo+ (AVR 0.39) is ironsight's preset, byte for
    /// byte (docs/protocol-notes.md).
    @Test func rawFusionPresetIsWhatFSGolfSends() {
        #expect(
            MevoCamConfig.rawFusion.payload.mevoHex
                == "3301028001e00000fffb00b400006400c807010001400000ffffffffffffffff00800001f4ffffffffffff0001c00000ffffffff"
        )
    }

    /// Connects, configures and arms with the warm-up followed by `followUp` after 15 s.
    static func armedWithWarmup(then followUp: MevoCamConfig) throws -> (Bench, configuredAt: Duration) {
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        let configuredAt = bench.t
        bench.client.configure(MevoSettings())
        bench.client.configureCamera(.warmup, then: followUp, after: MevoCameraMode.warmup)
        bench.client.arm()
        try bench.until(within: .seconds(40)) { $0 == .armed }
        return (bench, configuredAt)
    }

    /// The warm-up, then 15 s later (between shots) a disarm, the Fusion preset with its readback,
    /// camera start, and a re-arm. Both Fusion presets; a shot open at the due time
    /// holds the configuration until it is done.
    @Test(arguments: [MevoCamConfig.fusion, MevoCamConfig.rawFusion])
    func fusionFollowsTheWarmup(_ preset: MevoCamConfig) throws {
        var (bench, configuredAt) = try Self.armedWithWarmup(then: preset)
        let presetFrame = "PI 82 " + preset.payload.mevoHex
        let due = try #require(bench.client.pendingCameraDue)
        #expect(due >= configuredAt + MevoCameraMode.warmup && due < configuredAt + MevoCameraMode.warmup + .seconds(1))
        #expect(!bench.sent().contains(presetFrame))

        // A shot just before it is due: the Fusion configuration waits for its end.
        try bench.run(for: due - bench.t - .milliseconds(20))
        #expect(!bench.sent().contains(presetFrame))
        bench.device.push(shot: try FakeShot.fullSwing())
        try bench.until { $0.isShotComplete }
        let afterShot = bench.device.sent.count
        let event = try bench.until(within: .seconds(10)) { if case .cameraConfigured = $0 { true } else { false } }
        #expect(event == .cameraConfigured(fusion: true))
        try bench.until(within: .seconds(40)) { $0 == .armed }
        #expect(bench.client.isArmed && bench.client.pendingCameraDue == nil)

        let sent = bench.sent(from: afterShot).filter { !$0.contains(" AA ") }
        // Raw Fusion as a camera restart: stopped three times over, configured, started. One arm either way.
        let raw = preset == .rawFusion
        let expected =
            ["AVR B0 0100"] + (raw ? Array(repeating: "PI 81 0100", count: 3) : [])
            + [presetFrame, "PI 83 020105"] + (raw ? ["PI 81 0103"] : ["PI 81 0101", "PI BF 0600000200000a"]) + [
                "AVR B0 0101"
            ]
        #expect(sent == expected)
        #expect(bench.device.camConfig == preset.payload)
        #expect(bench.sent().filter { $0 == presetFrame }.count == 1)
    }

    /// A camera that refuses to stop still gets Raw Fusion after the warm-up: the restart goes on to the
    /// configuration and camera start, and the Mevo+ arms in it. An explicit restart still stops there.
    @Test func rawFusionFollowsTheWarmupPastARefusedStop() throws {
        var (bench, _) = try Self.armedWithWarmup(then: .rawFusion)
        bench.device.cameraFault = .refuseStop
        let due = try #require(bench.client.pendingCameraDue)
        let before = bench.device.sent.count
        try bench.run(for: due - bench.t)
        let event = try bench.until(within: .seconds(10)) {
            if case .cameraConfigured = $0 { true } else { $0.isCameraUnfinished }
        }
        #expect(event == .cameraConfigured(fusion: true))
        try bench.until(within: .seconds(40)) { $0 == .armed }
        let sent = bench.sent(from: before).filter { !$0.contains(" AA ") }
        #expect(sent.filter { $0 == "PI 81 0100" }.count == 1, "one stop, refused, and no more")
        #expect(bench.device.camConfig == MevoCamConfig.rawFusion.payload && sent.last == "AVR B0 0101")
        #expect(bench.client.isArmed)
    }

    @Test func presetsMatchIronsight() throws {
        let raw = MevoCamConfig.rawFusion
        #expect(raw.payload.count == 52 && MevoCamConfig.fusion.payload.count == 52)
        #expect(raw.isFusion && MevoCamConfig.fusion.isFusion && !MevoCamConfig.warmup.isFusion)
        // Raw Fusion: 640x480, EV -5, 180 fps, raw mode 7, fusion on, x offset 128, preview 500 ms.
        #expect(Array(raw.payload.prefix(19)).mevoHex == "3301028001e00000fffb00b400006400c80701")
        #expect(Array(raw.payload[32 ..< 37]).mevoHex == "00800001f4")
        #expect(try MevoCamConfig.decode(raw.payload) == raw)
        #expect(try MevoCamConfig.decode(MevoCamConfig.fusion.payload) == .fusion)
    }

    /// A Fusion configuration the device refuses, or leaves unanswered, is a warning: the session
    /// re-arms, takes shots, and the Fusion preset is not sent again.
    @Test func refusedOrUnfinishedFusionStillArms() throws {
        for (fault, step, refused) in [
            (FakeMevo.CameraFault.refuse(0x82), "camera config ack", true),
            (.ignore(0x81), "camera start ack", false),
        ] {
            var (bench, _) = try Self.armedWithWarmup(then: .fusion)
            bench.device.cameraFault = fault
            let event = try bench.until(within: .seconds(30)) { $0.isCameraUnfinished }
            #expect(event == .cameraSetupUnfinished(step: step, fusion: true, refused: refused))
            try bench.until(within: .seconds(40)) { $0 == .armed }
            #expect(bench.client.isArmed && bench.client.pendingCameraDue == nil)
            bench.device.cameraFault = nil
            bench.device.push(shot: try FakeShot.fullSwing())
            try bench.until { $0.isShotComplete }
            #expect(bench.sent().filter { $0.hasPrefix("PI 82 " + MevoCamConfig.fusion.payload.mevoHex) }.count == 1)
        }
    }

    // MARK: Raw frames and the camera notice

    @Test func rawFramesRedactIdentityAndDecode() throws {
        var serial = [UInt8](repeating: 0, count: 76)
        serial.replaceSubrange(28 ..< 41, with: Array("SERIAL-123456".utf8))
        let identity = MevoRawFrame(
            wire: MevoFrame(destination: .app, source: .dsp, type: 0xE7, payload: serial).wire,
            received: .zero, receivedAt: .now)
        #expect(identity.withheld && identity.payload.isEmpty && identity.length == 76)
        #expect(!identity.line.contains("SERIAL"))

        let club = MevoRawFrame(
            wire: MevoFrame(destination: .app, source: .avr, type: 0xED, payload: try Self.clubResult()).wire,
            received: .zero, receivedAt: .now)
        #expect(
            !club.withheld && club.error == nil && club.line.hasPrefix("AVR 0xED") && club.summary.hasPrefix("club "))

        let broken = MevoRawFrame(wire: [0xF0, 0x10, 0x30, 0xED, 0x00, 0xF1], received: .zero, receivedAt: .now)
        #expect(broken.error != nil && broken.payload.isEmpty)
    }

    @Test func camImageAvailableDecodes() throws {
        var long = [UInt8](repeating: 0, count: 67)
        long[0] = 0x42
        long[1] = 1
        long[2] = 3
        long.replaceSubrange(3 ..< 26, with: Array("2026.12.06T10.11.12.345".utf8))
        let notice = try #require(MevoCamImageAvailable.decode(long))
        #expect(
            notice.streaming && notice.fusion && notice.video && notice.streamingTimestamp == "2026.12.06T10.11.12.345"
                && notice.fusionTimestamp == nil)
        let short = try #require(MevoCamImageAvailable.decode([0x01, 0x01]))
        #expect(short.streaming && !short.fusion && !short.video)
        let frame = MevoRawFrame(
            wire: MevoFrame(destination: .app, source: .pi, type: 0x84, payload: long).wire, received: .zero,
            receivedAt: .now)
        #expect(frame.summary.hasPrefix("camera image available: streaming yes, Fusion yes, video yes"))
    }

    // MARK: Camera side services (parsing only)

    @Test func gvpMessagesSplitOnNul() {
        var splitter = MevoGVPSplitter()
        let status = #"{"type":"STATUS","version":1,"bufferStatus":[{"bufferIndex":0,"status":"IDLE"}]}"#
        let config = #"{"type":"CONFIG","version":5,"saveVideosEnabled":true}"#
        let video =
            #"{"type":"MT_VIDEO_AVAILABLE","version":1,"guid":"{g1}","absolutePath":"/home/ftp/backup/{g1}/video.mp4","relativePath":"/{g1}/video.mp4"}"#
        let bytes = Array((status + "\0" + config + "\0" + video + "\0").utf8)
        // Two in one read, one across reads.
        #expect(
            splitter.feed(Array(bytes[..<(status.utf8.count + 1 + config.utf8.count + 1 + 10)])) == [status, config])
        #expect(splitter.feed([]) == [])
        #expect(splitter.feed(Array(bytes[(status.utf8.count + 1 + config.utf8.count + 1 + 10)...])) == [video])
        #expect(MevoGVPSplitter.type(of: status) == "STATUS" && MevoGVPSplitter.type(of: "not json") == nil)
        let found = MevoGVPSplitter.videoAvailable(video)
        #expect(
            found?.guid == "{g1}" && found?.absolutePath == "/home/ftp/backup/{g1}/video.mp4"
                && found?.relativePath == "/{g1}/video.mp4")
        #expect(MevoGVPSplitter.videoAvailable(status) == nil)
        #expect(
            MevoGVPSplitter.configRequest.last == 0
                && MevoGVPSplitter.type(of: String(decoding: MevoGVPSplitter.configRequest.dropLast(), as: UTF8.self))
                    == "CONFIG_REQUEST"
        )
    }

    /// A tiny JPEG: SOI, a SOF0 with the size, EOI.
    static func jpeg(width: Int, height: Int, fill: UInt8) -> [UInt8] {
        [
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, fill, fill,
            0xFF, 0xC0, 0x00, 0x0B, 0x08, UInt8(height >> 8), UInt8(height & 0xFF), UInt8(width >> 8),
            UInt8(width & 0xFF), 0x01, 0x01, 0x11, 0x00,
            0xFF, 0xDA, 0x00, 0x02, fill, fill, 0xFF, 0xD9,
        ]
    }

    @Test func mjpegPartsSplitAcrossReads() {
        let head =
            "HTTP/1.0 200 OK\r\nServer: test\r\nContent-Type: multipart/x-mixed-replace; boundary=--frame\r\n\r\n"
        var body: [UInt8] = []
        let frames = [
            Self.jpeg(width: 1024, height: 768, fill: 1), Self.jpeg(width: 1024, height: 768, fill: 2),
            Self.jpeg(width: 1024, height: 768, fill: 3),
        ]
        for frame in frames {
            body +=
                Array("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(frame.count)\r\n\r\n".utf8) + frame + [
                    13, 10,
                ]
        }
        let all = Array(head.utf8) + body
        var parser = MevoMJPEGParser()
        var got: [[UInt8]] = []
        var i = 0
        while i < all.count {
            got += parser.feed(Array(all[i ..< min(i + 13, all.count)]))
            i += 13
        }
        #expect(got == frames)
        #expect(
            parser.statusLine == "HTTP/1.0 200 OK" && parser.boundary == "frame"
                && parser.contentType?.hasPrefix("multipart/x-mixed-replace") == true)
        #expect(MevoMJPEGParser.size(ofJPEG: frames[0]).map { [$0.width, $0.height] } == [1024, 768])
        #expect(MevoMJPEGParser.size(ofJPEG: [0xFF, 0xD8, 0xFF, 0xD9]) == nil)
        #expect(
            String(decoding: MevoMJPEGParser.request(host: "192.0.2.10"), as: UTF8.self).hasPrefix(
                "GET / HTTP/1.1\r\nHost: 192.0.2.10:8080\r\n"))
    }

    // MARK: Settings

    @Test func settingsDecodeWithoutCamera() throws {
        let old =
            #"{"mode":9,"ballType":0,"trackFraction":1,"teeHeightM":0.0381,"radarCal":{"rangeMM":2438,"heightMM":0}}"#
        let decoded = try JSONDecoder().decode(MevoSettings.self, from: Data(old.utf8))
        #expect(decoded == MevoSettings())
        // The hitting surface defaults to level with the device, not ironsight's 25 mm.
        #expect(MevoSettings().radarCal.heightMM == 0)
        var fusion = MevoSettings(mode: MevoMode.clubOnly)
        fusion.camera = .rawFusion
        #expect(try JSONDecoder().decode(MevoSettings.self, from: JSONEncoder().encode(fusion)) == fusion)
        // Settings saved before the club class have none; one saved with it keeps it.
        #expect(decoded.clubClass == nil)
        var wedge = MevoSettings()
        wedge.clubClass = .wedge
        #expect(try JSONDecoder().decode(MevoSettings.self, from: JSONEncoder().encode(wedge)) == wedge)

    }
}

/// The connection with a short warm-up: the Fusion preset follows, its setup is reported by
/// name, and a refused one is a warning while the session stays armed.
@Suite("Mevo+ Fusion over loopback", .serialized, .timeLimit(.minutes(1)))
struct MevoFusionLoopbackTests {
    static func policy() -> MevoConnectionPolicy {
        var policy = MevoLoopbackTests.fastPolicy
        policy.cameraWarmup = .milliseconds(200)
        return policy
    }

    @Test func fusionSetupIsReported() async throws {
        let device = try LoopbackMevo()
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.policy(), armMemory: MevoVolatileArmMemory())
        let events = Collected(connection.events)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure(MevoSettings(camera: .rawFusion))
        try await connection.arm()
        try await events.wait { $0.contains(.cameraSetup(MevoCameraSetup(preset: "Raw Fusion", finished: true))) }
        try await events.wait { list in
            let fusion =
                list.firstIndex(of: .cameraSetup(MevoCameraSetup(preset: "Raw Fusion", finished: true)))
                ?? list.endIndex
            return list[fusion...].contains(.armed)
        }
        #expect(events.all.contains(.cameraSetup(MevoCameraSetup(preset: "warm-up (standard)", finished: true))))
        #expect(device.sent.contains { $0.type == 0x82 && $0.payload == MevoCamConfig.rawFusion.payload })
        #expect(await connection.isArmed)
        await connection.disarm()
    }

    @Test func refusedFusionIsAWarning() async throws {
        // Every camera configuration refused: the warm-up's and the Fusion one.
        let device = try LoopbackMevo { $0.cameraFault = .refuse(0x82) }
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.policy(), armMemory: MevoVolatileArmMemory())
        let events = Collected(connection.events)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure(MevoSettings(camera: .fusion))
        try await connection.arm()
        try await events.wait {
            $0.contains(
                .cameraSetup(
                    MevoCameraSetup(
                        preset: "warm-up (standard)", finished: false, step: "camera config ack", refused: true)))
        }
        let refused = MevoCameraSetup(preset: "Fusion", finished: false, step: "camera config ack", refused: true)
        try await events.wait { list in
            list.firstIndex(of: .cameraSetup(refused)).map { list[$0...].contains(.armed) } ?? false
        }
        #expect(refused.description == "Fusion camera setup unfinished at camera config ack (refused by the device)")
        #expect(await connection.isArmed)
        await connection.disarm()
    }
}

@Suite("Trigger timing") struct MevoTriggerTimingTests {
    @Test func theLeadComesFromEitherForm() {
        #expect(MevoShotRecord.lead(in: "BALL TRIGGER: 36 ms back, at Epoch 1796662498970579 us") == .milliseconds(36))
        #expect(MevoShotRecord.lead(in: "CLUB TRIGGER: 2 ms back, at Epoch 1 us (TrigIndex)") == .milliseconds(2))
        #expect(MevoShotRecord.lead(in: "BALL TRIGGER: 63 ms") == .milliseconds(63))
        #expect(MevoShotRecord.lead(in: "BALL TRIGGER") == nil)
        #expect(MevoShotRecord.lead(in: "") == nil)
        #expect(MevoShotRecord.lead(in: "BALL TRIGGER: 9999 ms") == nil)
    }

    @Test func theImpactIsTheArrivalLessTheLead() throws {
        let arrived = Date(timeIntervalSince1970: 1_800_000_000)
        var assembler = MevoShotAssembler(wallClock: { _ in arrived })
        let text = "BALL TRIGGER: 36 ms back, at Epoch 1796662498970579 us"
        let envelope = MevoEnvelope(
            source: .avr, type: 0xE5, payload: FakeMevo.shotText(text), message: .shotText(text), received: .zero)
        let shot = try #require(assembler.observe(envelope, event: .trigger).first)
        #expect(shot.triggeredAt == arrived)
        let impact = try #require(shot.impactAt)
        #expect(abs(shot.triggeredAt.timeIntervalSince(impact) - 0.036) < 1e-6)
    }
}

@Suite("Ack text") struct MevoAckTextTests {
    /// The device clears the command type's top bit in an ack or refusal (`[02 bus command & 0x7F]`);
    /// the text shows the type that was sent, so a refused arm (0xB0) doesn't read as 0x30.
    @Test func ackAndRefusalNameTheTypeSent() {
        let ack = MevoAck(bus: 0x10, command: 0x30)
        #expect(
            MevoRawFrame.describe(type: MevoType.configAck, message: .configAck(ack), payload: [], withheld: false)
                .contains("ack of 0xB0"))
        #expect(
            MevoRawFrame.describe(type: MevoType.configNack, message: .configNack(ack), payload: [], withheld: false)
                .contains("refused 0xB0"))
    }
}

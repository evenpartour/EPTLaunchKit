// Scenarios of ironsight's client, seq and testing tests ((c) 2026 Eric Thill, MIT; see
// THIRD-PARTY-ironsight.txt), run on the Swift client against the Swift FakeMevo in virtual time.

import Foundation
import Testing

@testable import EPTLaunchKit

/// The client and a FakeMevo in virtual time: a poll that brings nothing moves the clock 1 ms.
struct Bench {
    var client = MevoClient(epoch: { 1_765_000_000 })
    var device = FakeMevo()
    var splitter = MevoFrameSplitter()
    var t: Duration = .zero
    var events: [MevoClientEvent] = []
    var assembler = MevoShotAssembler(wallClock: { Date(timeIntervalSince1970: 1_765_000_000 + $0.seconds) })
    var records: [MevoShotRecord] = []
    /// Every envelope the client decoded, and those the assembler kept outside any shot.
    var receivedCount = 0
    var unattached: [MevoShotMessage] = []

    @discardableResult
    mutating func step() throws(MevoClientError) -> MevoClientEvent? {
        for wire in splitter.feed(device.read()) { client.receive(wire: wire, at: t) }
        let event = try client.poll(at: t)
        for frame in client.outbox { device.write(frame.wire) }
        client.outbox.removeAll()
        let received = client.received
        client.received.removeAll()
        receivedCount += received.count
        records += assembler.observe(received.first, event: event)
        unattached += assembler.takeUnattached()
        if let event { events.append(event) } else { t += .milliseconds(1) }
        return event
    }

    @discardableResult
    mutating func until(within limit: Duration = .seconds(10), _ match: (MevoClientEvent) -> Bool) throws
        -> MevoClientEvent
    {
        let end = t + limit
        while t < end {
            if let event = try step(), match(event) { return event }
        }
        throw BenchError.noEvent
    }

    mutating func run(for duration: Duration) throws {
        let end = t + duration
        while t < end { try step() }
    }

    mutating func connectAndArm() throws {
        client.handshake()
        try until { if case .handshake = $0 { true } else { false } }
        client.configure(MevoSettings())
        client.configureCamera()
        client.arm()
        try until(within: .seconds(40)) { $0 == .armed }
    }

    /// The frames the client sent since `from`, as "DEST TYPE payload".
    func sent(from: Int = 0) -> [String] {
        device.sent.dropFirst(from).map {
            String(format: "%@ %02X %@", $0.destination.description, $0.type, $0.payload.mevoHex)
        }
    }
}

enum BenchError: Error { case noEvent }

extension MevoClientEvent {
    var isHandshake: Bool { if case .handshake = self { true } else { false } }
    var isShotComplete: Bool { if case .shotComplete = self { true } else { false } }
    var isCameraUnfinished: Bool { if case .cameraSetupUnfinished = self { true } else { false } }
}

@Suite("Mevo+ client scenarios") struct MevoClientTests {
    /// The whole connect: DSP, AVR and PI sync; the configuration with its gates and commits; the
    /// camera warmup with its readback; the arm with its DSP and AVR polls.
    @Test func handshakeConfigureAndArm() throws {
        var bench = Bench()
        bench.client.handshake()
        let handshake = try bench.until { $0.isHandshake }
        guard case .handshake(let h) = handshake else { return }
        #expect(h.modelName == "Mevo+" && !h.wasArmed)
        #expect(h.avr.devInfo.version == "1.23" && h.avr.configVersion == 1 && h.dsp.status.batteryPercent == 87)
        // Neither the made-up serial nor the Wi-Fi name or password survives the handshake.
        let text = "\(h)"
        #expect(!text.contains("TEST-SERIAL") && !text.contains("TEST-PASS") && !text.contains("M2-TEST01"))
        #expect(
            bench.sent() == [
                "DSP AA 0101", "DSP 48 ", "DSP 67 ", "DSP FD 0100", "DSP FD 0108", "DSP FD 0109", "DSP 21 ",
                "AVR AA 0101", "AVR AA 0101", "AVR 67 ", "AVR 67 ", "AVR BE 0300000c", "AVR BE 0300000d", "AVR 21 ",
                "AVR D2 090000030000000000a5", "AVR D0 020008", "AVR 23 ", "AVR BE 03000064",
                "AVR 9B 08006933c340000001",
                "PI AA 0103", "PI 67 ", "PI BE 0300000a", "PI 83 020105", "PI 83 020105", "PI DE 0100", "PI DE 0108",
                "PI BE 03000001", "PI BE 03000007", "PI BE 03000008", "PI BE 03000009", "PI BE 03000006",
                "PI BE 0300000b",
                "PI BE 03000003", "PI BE 03000004", "PI BE 03000005",
            ])
        let before = bench.device.sent.count
        bench.client.configure(MevoSettings())
        bench.client.configureCamera()
        bench.client.arm()
        try bench.until(within: .seconds(40)) { $0 == .armed }
        var tee: [UInt8] = []
        MevoCodec.append(float40: 0.0381, to: &tee)
        #expect(
            bench.sent(from: before) == [
                "AVR B0 0100", "AVR BF 06000006000000", "AVR B0 0100", "AVR BF 0800000f0001400000", "AVR B0 0100",
                "AVR BF 08000026" + tee.mevoHex, "AVR B0 0100", "AVR A5 020009", "AVR B0 0100", "AVR A4 06098600000000",
                "AVR B0 0100",
                "PI 82 " + MevoCamConfig.warmup.payload.mevoHex, "PI 83 020105", "PI 81 0101", "PI BF 0600000200000a",
                "DSP AA 0101", "AVR AA 0101", "AVR B0 0101", "PI AA 0103",
            ])
        #expect(bench.events.filter { $0 == .configured }.count == 1)
        #expect(bench.events.filter { $0 == .cameraConfigured(fusion: false) }.count == 1)
        #expect(bench.client.isArmed)
    }

    /// Extra params go out after the usual three, in id order, each committed like them, and before
    /// the mode and radar cal.
    @Test func extraParamsAreWrittenAfterTheUsualOnes() throws {
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        let before = bench.device.sent.count
        var settings = MevoSettings()
        settings.extraParams = [0x08: 1, 0x07: -2]
        bench.client.configure(settings)
        try bench.until(within: .seconds(10)) { $0 == .configured }
        let sent = bench.sent(from: before)
        let tee = try #require(sent.firstIndex { $0.hasPrefix("AVR BF 08000026") })
        #expect(
            Array(sent[(tee + 1)...].prefix(5)) == [
                "AVR B0 0100", "AVR BF 06000007fffffe", "AVR B0 0100", "AVR BF 06000008000001", "AVR B0 0100",
            ])
        #expect(sent.firstIndex { $0.hasPrefix("AVR A5") }! > tee + 4)
    }

    /// A club class in the settings is param 0x16, INT24, after the usual three and before the extra
    /// params; FS Golf's training club is −1. Without one nothing is written.
    @Test func clubClassIsWrittenWithTheSettings() throws {
        for (clubClass, payload) in [(MevoClubClass.wedge, "06000016000002"), (.trainingClub, "06000016ffffff")] {
            var bench = Bench()
            bench.client.handshake()
            try bench.until { $0.isHandshake }
            let before = bench.device.sent.count
            var settings = MevoSettings()
            settings.clubClass = clubClass
            settings.extraParams = [0x08: 1]
            bench.client.configure(settings)
            try bench.until(within: .seconds(10)) { $0 == .configured }
            let sent = bench.sent(from: before)
            let tee = try #require(sent.firstIndex { $0.hasPrefix("AVR BF 08000026") })
            #expect(
                Array(sent[(tee + 1)...].prefix(5)) == [
                    "AVR B0 0100", "AVR BF " + payload, "AVR B0 0100", "AVR BF 06000008000001", "AVR B0 0100",
                ])
        }
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        bench.client.configure(MevoSettings())
        try bench.until(within: .seconds(10)) { $0 == .configured }
        #expect(!bench.sent().contains { $0.hasPrefix("AVR BF 06000016") })
    }

    /// The club class alone, as FS Golf changes it: disarm, then the gate, the param and its commit
    /// with no mode or radar cal, then the arm again.
    @Test func clubClassAloneDisarmsWritesAndReArms() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let before = bench.device.sent.count
        let firstEvent = bench.events.count
        bench.client.configureClubClass(.iron)
        try bench.until(within: .seconds(40)) { $0 == .armed }
        #expect(
            bench.sent(from: before).filter { !$0.contains(" AA ") } == [
                "AVR B0 0100", "AVR B0 0100", "AVR BF 06000016000001", "AVR B0 0100", "AVR B0 0101",
            ])
        let events = bench.events.dropFirst(firstEvent).filter { $0 == .disarmed || $0 == .configured || $0 == .armed }
        #expect(events == [.disarmed, .configured, .armed])
        #expect(bench.client.isArmed)

        // Disarmed already: the write alone, and no arm.
        var idle = Bench()
        idle.client.handshake()
        try idle.until { $0.isHandshake }
        let start = idle.device.sent.count
        idle.client.configureClubClass(.wood)
        try idle.until(within: .seconds(10)) { $0 == .configured }
        try idle.run(for: .seconds(2))
        #expect(
            idle.sent(from: start).filter { !$0.contains(" AA ") } == [
                "AVR B0 0100", "AVR BF 06000016000000", "AVR B0 0100",
            ])
        #expect(!idle.client.isArmed)
    }

    /// A club change asked for between a shot's trigger and its PROCESSED waits for the shot: the
    /// shot completes and re-arms, then the disarm, the write and the arm again.
    @Test func clubClassWaitsForTheShotInProgress() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let before = bench.device.sent.count
        bench.device.push(shot: try FakeShot.fullSwing())
        try bench.until { $0 == .trigger }
        let firstEvent = bench.events.count
        bench.client.configureClubClass(.iron)
        try bench.until { $0.isShotComplete }
        try bench.until(within: .seconds(40)) { $0 == .armed }
        #expect(
            bench.sent(from: before).filter { !$0.contains(" AA ") } == [
                "AVR 69 ", "AVR 69 ", "AVR 6D ", "AVR B0 0101",
                "AVR B0 0100", "AVR B0 0100", "AVR BF 06000016000001", "AVR B0 0100", "AVR B0 0101",
            ])
        let events = bench.events.dropFirst(firstEvent).filter {
            $0.isShotComplete || $0 == .disarmed || $0 == .configured || $0 == .armed
        }
        #expect(events.count == 4 && events.first?.isShotComplete == true)
        #expect(Array(events.dropFirst()) == [.disarmed, .configured, .armed])
        #expect(bench.client.isArmed)
    }

    /// Firmware BM17.04 sends the ARMED text before the PI status (FakeMevo's order); older
    /// firmware sends the PI status first. Either arms.
    @Test func armsInEitherOrder() throws {
        var textFirst = Bench()
        try textFirst.connectAndArm()

        var piFirst = Bench()
        piFirst.device.rule = { request, replies, state in
            if request.type == 0xB0, request.payload == [0x01, 0x01] {
                state.held = replies.filter { $0.type == 0xE3 }
                return replies.filter { $0.type != 0xE3 }
            }
            if request.destination == .pi, request.type == 0xAA {
                defer { state.held = [] }
                return replies + state.held
            }
            return replies
        }
        try piFirst.connectAndArm()
        #expect(piFirst.client.isArmed)
    }

    /// The ARMED text alone, or the PI status alone, does not arm; "ARMED CANCELLED" never does.
    @Test func armWaitsForBoth() {
        var arm = MevoArmSequencer.start().0
        func env(_ source: MevoBus, _ message: MevoMessage) -> MevoEnvelope {
            MevoEnvelope(source: source, type: 0, payload: [], message: message, received: .zero)
        }
        _ = arm.feed(env(.dsp, .dspStatus(MevoDspStatus(version: 0x80, state: 0))), .zero)
        _ = arm.feed(env(.avr, .avrStatus(MevoAvrStatus(state: 0, temperature: 0, tilt: 0, roll: 0))), .zero)
        #expect(
            arm.feed(env(.avr, .configAck(MevoAck(bus: 0x30, command: 0x30))), .zero).map(\.command) == [
                .statusPoll(pi: true)
            ])
        _ = arm.feed(env(.avr, .text("ARMED CANCELLED")), .zero)
        _ = arm.feed(env(.pi, .piStatus), .zero)
        #expect(!arm.isComplete)
        _ = arm.feed(env(.avr, .text("ARMED DetectionMode=9")), .zero)
        #expect(arm.isComplete)
    }

    /// A refused arm (0x94) restarts from the DSP poll half a second later, as many times as it
    /// takes: three refusals take at least 1.5 s, not a burst of polls.
    @Test func armRefusalsRestartFromTheDspPoll() throws {
        var bench = Bench()
        bench.device.rule = { request, replies, state in
            if request.type == 0xB0, request.payload == [0x01, 0x01], state.count < 3 {
                state.count += 1
                return [MevoFrame(destination: .app, source: .avr, type: 0x94, payload: [0x02, 0x30, 0x30])]
            }
            return replies
        }
        try bench.connectAndArm()
        let armTail = bench.sent().drop { $0 != "DSP AA 0101" || false }.suffix(13)
        #expect(
            Array(armTail) == ["DSP AA 0101", "AVR AA 0101", "AVR B0 0101"] + [
                "DSP AA 0101", "AVR AA 0101", "AVR B0 0101",
            ]
                + ["DSP AA 0101", "AVR AA 0101", "AVR B0 0101"] + [
                    "DSP AA 0101", "AVR AA 0101", "AVR B0 0101", "PI AA 0103",
                ])
        #expect(bench.t >= MevoSeq.armRetryInterval * 3)
    }

    /// A starting AVR refuses status polls (0x94 [02 30 2A]); each refusal is re-polled a second
    /// later until it answers.
    @Test func startingAvrIsRepolled() throws {
        var bench = Bench()
        bench.device.rule = { request, replies, state in
            if request.destination == .avr, request.type == 0xAA, state.count < 2 {
                state.count += 1
                return [MevoFrame(destination: .app, source: .avr, type: 0x94, payload: [0x02, 0x30, 0x2A])]
            }
            return replies
        }
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        #expect(bench.sent().filter { $0 == "AVR AA 0101" }.count == 4)
        #expect(bench.t >= .seconds(2) && bench.t < .seconds(3))
    }

    /// A camera step the Pi never answers ends after 8 s; a refused one at once. Both are a
    /// warning, and the queued arm still runs.
    @Test func unfinishedCameraSetupStillArms() throws {
        for (fault, step, refused) in [
            (FakeMevo.CameraFault.ignore(0x83), "camera config readback", false),
            (.refuse(0x81), "camera start ack", true),
        ] {
            var bench = Bench()
            bench.client.handshake()
            try bench.until { $0.isHandshake }
            bench.device.cameraFault = fault
            bench.client.configure(MevoSettings())
            bench.client.configureCamera()
            bench.client.arm()
            let start = bench.t
            let event = try bench.until(within: .seconds(20)) { $0.isCameraUnfinished }
            #expect(event == .cameraSetupUnfinished(step: step, fusion: false, refused: refused))
            if refused { #expect(bench.t - start < .seconds(1)) } else { #expect(bench.t - start >= .seconds(8)) }
            try bench.until(within: .seconds(40)) { $0 == .armed }
        }
    }

    /// A shot: trigger, the results as they come, then 0x69 ×2, 0x6D, the re-arm and ARMED; twice.
    @Test func shotCycleReArms() throws {
        var bench = Bench()
        try bench.connectAndArm()
        for _ in 0 ..< 2 {
            let before = bench.device.sent.count
            let firstEvent = bench.events.count
            bench.device.push(shot: try FakeShot.fullSwing())
            try bench.until { $0.isShotComplete }
            let kinds = bench.events.dropFirst(firstEvent).map(MevoTranscriptTests.name).filter { $0 != "keepalive" }
            #expect(kinds == ["trigger", "datum:E8", "datum:D4", "datum:ED", "datum:EF", "shotComplete:D4EDEF"])
            #expect(
                bench.sent(from: before).filter { !$0.contains(" AA ") } == [
                    "AVR 69 ", "AVR 69 ", "AVR 6D ", "AVR B0 0101",
                ])
            #expect(bench.client.isArmed)
        }
        #expect(bench.records.filter { $0.state == .complete }.map(\.number) == [1, 2])
    }

    /// Some firmware omits IDLE: a D4 during the drain starts a 3 s timer, then the re-arm goes out
    /// without the 0x6D.
    @Test func missingIdleReArmsAfterThreeSeconds() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let v = try Vectors.shared
        var shot = FakeShot(results: [(0xE8, v.payload("XI_SHOT_E8"))], clubReply: v.payload("XI_SHOT_ED"), idle: false)
        shot.frames += [(0xD4, "XI_SHOT_D4"), (0xED, "XI_SHOT_ED"), (0xEF, "XI_SHOT_EF")].map {
            MevoFrame(destination: .app, source: .avr, type: $0.0, payload: v.payload($0.1))
        }
        let before = bench.device.sent.count
        bench.device.push(shot: shot)
        try bench.until { $0 == .shotDatum(.flight(try! MevoFlightResult.decode(v.payload("XI_SHOT_D4")))) }
        let d4At = bench.t
        try bench.until { $0.isShotComplete }
        #expect(bench.t - d4At >= .seconds(3) && bench.t - d4At < .milliseconds(3100))
        #expect(!bench.sent(from: before).contains("AVR 6D "))
    }

    /// TRIGGER and nothing more: no keepalives meanwhile, and the 30 s watchdog ends the session.
    @Test func triggerWatchdogEndsTheSessionAfter30Seconds() throws {
        var bench = Bench()
        try bench.connectAndArm()
        bench.device.push(.avr, 0xE5, FakeMevo.shotText("BALL TRIGGER: 63 ms"))
        try bench.until { $0 == .trigger }
        let triggered = bench.t
        let before = bench.device.sent.count
        #expect(throws: MevoClientError.timeout) { try bench.run(for: .seconds(40)) }
        #expect(bench.t - triggered == .seconds(30))
        #expect(bench.device.sent.count == before)
    }

    /// Keepalives poll DSP, AVR and PI together once a second after the arm. Unsolicited DSP status
    /// frames are taken when idle, fed to a keepalive in flight, and kept in a shot's record.
    @Test func keepalivesAndUnsolicitedStatus() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let before = bench.device.sent.count
        try bench.run(for: .milliseconds(2500))
        #expect(
            bench.sent(from: before) == [
                "DSP AA 0101", "AVR AA 0101", "PI AA 0103", "DSP AA 0101", "AVR AA 0101", "PI AA 0103",
            ])
        bench.device.push(.dsp, 0xAA, FakeMevo.dspStatus(battery: 50, temperature: 30, externalPower: true))
        let event = try bench.until { if case .message = $0 { true } else { false } }
        guard case .message(let env) = event, case .dspStatus(let status) = env.message else {
            Issue.record("\(event)"); return
        }
        #expect(status.batteryPercent == 50 && env.payload.isEmpty)
        #expect(bench.client.status.dsp?.batteryPercent == 50)

        var shot = try FakeShot.fullSwing()
        shot.frames.insert(
            MevoFrame(
                destination: .app, source: .dsp, type: 0xAA,
                payload: FakeMevo.dspStatus(battery: 49, temperature: 30, externalPower: true)), at: 2)
        bench.device.push(shot: shot)
        try bench.until { $0.isShotComplete }
        let record = try #require(bench.records.last)
        #expect(record.messages.contains { $0.type == 0xAA && $0.source == .dsp && $0.payload.isEmpty })
    }

    /// A device armed by another session reports it, and a configuration then disarms first.
    @Test func armedOnConnectIsReported() throws {
        var bench = Bench()
        bench.device.dspStatus = FakeMevo.dspStatus(battery: 87, temperature: 31, externalPower: false, state: 6)
        bench.client.handshake()
        guard case .handshake(let h) = try bench.until(\.isHandshake) else { return }
        #expect(h.wasArmed && bench.client.isArmed)
    }

    /// Seen on real hardware: the Mevo+ sends more than one result for a shot and the numbers change.
    /// The record keeps every message in order (E8, D4, the revised D4, ED, EF, an unknown type),
    /// publishes a revision for each result under the same shot ID, and its current values are
    /// the latest of each kind.
    @Test func revisedResultsAreAllKept() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let v = try Vectors.shared
        var revised = v.payload("XI_SHOT_D4")
        revised.replaceSubrange(16 ..< 19, with: [0x00, 0x9C, 0x40])  // launch speed 40.000 m/s
        revised.replaceSubrange(25 ..< 28, with: [0x01, 0x5F, 0x90])  // carry 90.000 m
        let shot = FakeShot(
            results: [
                (0xE8, v.payload("XI_SHOT_E8")), (0xD4, v.payload("XI_SHOT_D4")), (0xD4, revised),
                (0xED, v.payload("XI_SHOT_ED")), (0xEF, v.payload("XI_SHOT_EF")), (0x7E, [0x03, 0x01, 0x02, 0x03]),
            ],
            clubReply: v.payload("XI_SHOT_ED"))
        bench.device.push(shot: shot)
        try bench.until { $0.isShotComplete }

        let snapshots = bench.records
        #expect(Set(snapshots.map(\.id)).count == 1)
        #expect(snapshots.map(\.revision) == [0, 1, 2, 3, 4, 5, 6, 6])
        #expect(snapshots.first?.state == .open && snapshots.last?.state == .complete)
        let first = try #require(snapshots.first { $0.flight != nil })
        #expect(abs(try #require(first.flight).launchSpeed - 35.368) < 0.001)

        let record = try #require(snapshots.last)
        let types = record.messages.map(\.type)
        // Then PROCESSED, IDLE, the mode ack, the club result asked for with 0x6D, the re-arm ack and ARMED.
        #expect(types == [0xE5, 0xE8, 0xD4, 0xD4, 0xED, 0xEF, 0x7E, 0xE5, 0xE5, 0xB1, 0xED, 0x95, 0xE3])
        #expect(record.results.map(\.type) == [0xE8, 0xD4, 0xD4, 0xED, 0xEF, 0xED])
        let unknown = try #require(record.messages.first { $0.type == 0x7E })
        #expect(unknown.isUnknown && unknown.payload == [0x03, 0x01, 0x02, 0x03] && unknown.source == .avr)
        #expect(
            unknown.wire
                == MevoFrame(destination: .app, source: .avr, type: 0x7E, payload: [0x03, 0x01, 0x02, 0x03]).wire)
        // Current values: the revised D4.
        #expect(record.flight?.launchSpeed == 40 && record.flight?.carryDistance == 90)
        #expect(record.early != nil && record.club != nil && record.spin != nil)
        // The first D4 is still there, untouched.
        let d4s = record.messages.compactMap { if case .flightResult(let r) = $0.message { r } else { nil } }
        #expect(d4s.map(\.launchSpeed) == [35.368, 40])
        // Receipt times never go back.
        #expect(zip(record.messages, record.messages.dropFirst()).allSatisfy { $0.received <= $1.received })
    }

    /// A trigger before the device finished the open shot ends that shot (ironsight's driver rule);
    /// a dropped connection ends it as lost.
    @Test func shotEndings() throws {
        var assembler = MevoShotAssembler(wallClock: { _ in Date() })
        func shotText(_ text: String, _ t: Int) -> MevoEnvelope {
            MevoEnvelope(
                source: .avr, type: 0xE5, payload: FakeMevo.shotText(text), message: .shotText(text),
                received: .milliseconds(t))
        }
        #expect(assembler.observe(shotText("BALL TRIGGER: 1 ms", 0), event: .trigger).map(\.state) == [.open])
        #expect(
            assembler.observe(shotText("BALL TRIGGER: 2 ms", 10), event: nil).map(\.state) == [
                .endedByNextTrigger, .open,
            ])
        #expect(assembler.connectionLost()?.state == .connectionLost)
        #expect(assembler.connectionLost() == nil)
        // Messages outside a shot belong to none.
        #expect(assembler.observe(shotText("IDLE", 20), event: nil).isEmpty)
    }
}

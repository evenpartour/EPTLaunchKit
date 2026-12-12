// The camera state sent on its own (0x81) and the camera restart, FS Golf's cold start of the
// camera: on the client in virtual time, and on the connection over loopback.

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Camera state and restart") struct MevoCameraRestartTests {
    /// The frames sent since `from` that are not status polls.
    static func commands(_ bench: Bench, from: Int) -> [String] {
        bench.sent(from: from).filter { !$0.contains(" AA ") }
    }

    /// A disarm, an arm or the end of a camera configuration.
    static func isStep(_ event: MevoClientEvent) -> Bool {
        switch event {
        case .disarmed, .armed, .cameraConfigured, .cameraSetupUnfinished: true
        default: false
        }
    }

    /// The disarms, arms and camera outcomes since event `from`.
    static func steps(_ bench: Bench, from: Int) -> [MevoClientEvent] {
        bench.events.dropFirst(from).filter(isStep)
    }

    /// Steps until `match`, noting the time each frame the client sent went out.
    static func until(
        _ bench: inout Bench, within limit: Duration = .seconds(40), _ match: (MevoClientEvent) -> Bool
    ) throws -> [(t: Duration, frame: String)] {
        var timed: [(t: Duration, frame: String)] = []
        let end = bench.t + limit
        while bench.t < end {
            let before = bench.device.sent.count
            let event = try bench.step()
            timed += bench.sent(from: before).map { (bench.t, $0) }
            if let event, match(event) { return timed }
        }
        throw BenchError.noEvent
    }

    /// A camera state on its own: 0x81 `[01 NN]` to the Pi, with no disarm, and the device stays
    /// armed. It reports no event; the Pi's ack and its own camera state come back as messages.
    @Test func cameraStateIsSentAlone() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let before = bench.device.sent.count
        let firstEvent = bench.events.count
        let answers = bench.unattached.filter { $0.source == .pi && $0.type == 0x81 }.count
        bench.client.sendCameraState(.zero)
        bench.client.sendCameraState(.three)
        bench.client.sendCameraState(MevoCameraState(rawValue: 7))
        try bench.run(for: .seconds(2))
        #expect(Self.commands(bench, from: before) == ["PI 81 0100", "PI 81 0103", "PI 81 0107"])
        #expect(Self.steps(bench, from: firstEvent).isEmpty)
        #expect(bench.client.isArmed)
        #expect(bench.unattached.filter { $0.source == .pi && $0.type == 0x81 }.count == answers + 3)
    }

    /// A camera state the Pi refuses ends at once, and one it never answers after 2 s; either way
    /// the next operation runs and the device stays armed.
    @Test func refusedOrUnansweredCameraStateMovesOn() throws {
        for (fault, limit) in [
            (FakeMevo.CameraFault.refuse(0x81), Duration.milliseconds(50)), (.ignore(0x81), .seconds(3)),
        ] {
            var bench = Bench()
            try bench.connectAndArm()
            bench.device.cameraFault = fault
            let before = bench.device.sent.count
            let start = bench.t
            bench.client.sendCameraState(.zero)
            bench.client.configureClubClass(.iron)
            try bench.until(within: .seconds(10)) { $0 == .configured }
            #expect(bench.t - start < limit)
            if case .ignore = fault { #expect(bench.t - start >= MevoSeq.timeout) }
            #expect(Self.commands(bench, from: before).prefix(2) == ["PI 81 0100", "AVR B0 0100"])
            try bench.until(within: .seconds(10)) { $0 == .armed }
        }
    }

    /// FS Golf's cold start, replayed on an armed device: the disarm, camera state 0 three times a
    /// second apart, the configuration with its readback, camera state 3, then the arm again.
    @Test(arguments: [MevoCamConfig.rawFusion, MevoCamConfig.warmup])
    func restartReplaysTheColdStart(_ config: MevoCamConfig) throws {
        var bench = Bench()
        try bench.connectAndArm()
        let firstEvent = bench.events.count
        bench.client.restartCamera(config)
        let timed = try Self.until(&bench) { $0 == .armed }.filter { !$0.frame.contains(" AA ") }
        #expect(
            timed.map(\.frame) == [
                "AVR B0 0100", "PI 81 0100", "PI 81 0100", "PI 81 0100", "PI 82 " + config.payload.mevoHex,
                "PI 83 020105", "PI 81 0103", "AVR B0 0101",
            ])
        let stops = timed.filter { $0.frame == "PI 81 0100" }.map(\.t)
        for (earlier, later) in zip(stops, stops.dropFirst()) {
            #expect(later - earlier >= .seconds(1) && later - earlier < .milliseconds(1100))
        }
        #expect(Self.steps(bench, from: firstEvent) == [.disarmed, .cameraConfigured(fusion: config.isFusion), .armed])
        #expect(bench.client.isArmed)
    }

    /// Not armed: the restart alone, with no disarm and no arm.
    @Test func restartWhenDisarmedDoesNotArm() throws {
        var bench = Bench()
        bench.client.handshake()
        try bench.until { $0.isHandshake }
        let before = bench.device.sent.count
        bench.client.restartCamera(.warmup)
        try bench.until { $0 == .cameraConfigured(fusion: false) }
        try bench.run(for: .seconds(2))
        #expect(
            Self.commands(bench, from: before) == [
                "PI 81 0100", "PI 81 0100", "PI 81 0100", "PI 82 " + MevoCamConfig.warmup.payload.mevoHex,
                "PI 83 020105", "PI 81 0103",
            ])
        #expect(!bench.client.isArmed)
    }

    /// A step the Pi refuses stops the restart there at once, and one it never answers when the time
    /// is up. Either way it is a warning, as a camera configuration's is, and the re-arm still runs.
    @Test func refusedOrUnansweredRestartStillReArms() throws {
        for (fault, step, refused) in [
            (FakeMevo.CameraFault.refuse(0x81), "camera state 0 ack (1 of 3)", true),
            (.refuse(0x82), "camera config ack", true),
            (.ignore(0x83), "camera config readback", false),
        ] {
            var bench = Bench()
            try bench.connectAndArm()
            bench.device.cameraFault = fault
            bench.client.restartCamera(.rawFusion)
            try bench.until { $0 == .disarmed }
            let start = bench.t
            let event = try bench.until(within: .seconds(20)) { $0.isCameraUnfinished }
            #expect(event == .cameraSetupUnfinished(step: step, fusion: true, refused: refused))
            if refused {
                #expect(bench.t - start < .seconds(3))
            } else {
                #expect(bench.t - start >= MevoClient.cameraSetupTimeout + .seconds(2))
            }
            try bench.until(within: .seconds(40)) { $0 == .armed }
            #expect(bench.client.isArmed)
        }
    }

    /// Asked for after a shot's trigger, the restart and a camera state wait until the shot is done
    /// and the device re-armed: the shot completes, and only then the disarm and the camera states.
    @Test func restartWaitsForTheShotInProgress() throws {
        var bench = Bench()
        try bench.connectAndArm()
        let before = bench.device.sent.count
        bench.device.push(shot: try FakeShot.fullSwing())
        try bench.until { $0 == .trigger }
        bench.client.sendCameraState(.zero)
        bench.client.restartCamera(.rawFusion)
        let firstEvent = bench.events.count
        try bench.until { $0.isShotComplete }
        try bench.until(within: .seconds(40)) { $0 == .armed }
        let sent = Self.commands(bench, from: before)
        #expect(Array(sent.prefix(6)) == ["AVR 69 ", "AVR 69 ", "AVR 6D ", "AVR B0 0101", "PI 81 0100", "AVR B0 0100"])
        let steps = bench.events.dropFirst(firstEvent).filter { $0.isShotComplete || Self.isStep($0) }
        #expect(steps.count == 4 && steps.first?.isShotComplete == true)
        #expect(Array(steps.dropFirst()) == [.disarmed, .cameraConfigured(fusion: true), .armed])
    }
}

/// The connection's camera restart and camera state over loopback.
@Suite("Camera restart over loopback", .serialized, .timeLimit(.minutes(1)))
struct MevoCameraRestartLoopbackTests {
    /// A Raw Fusion session restarts its camera with the Raw Fusion configuration, returns the
    /// camera's outcome, and is armed again.
    @Test func restartUsesTheSessionsPresetAndReArms() async throws {
        let device = try LoopbackMevo(chunk: 64)
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: MevoFusionLoopbackTests.policy(), armMemory: MevoVolatileArmMemory())
        let events = Collected(connection.events)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure(MevoSettings(camera: .rawFusion))
        try await connection.arm()
        let rawFusion = MevoConnectionEvent.cameraSetup(MevoCameraSetup(preset: "Raw Fusion", finished: true))
        try await events.wait { list in list.firstIndex(of: rawFusion).map { list[$0...].contains(.armed) } ?? false }
        let before = device.sent.count

        let setup = try await connection.restartCamera()
        #expect(setup == MevoCameraSetup(preset: "Raw Fusion", finished: true))
        try await events.wait { $0.filter { $0 == .armed }.count == 3 }
        let camera = device.sent.dropFirst(before).filter { $0.destination == .pi && $0.type != 0xAA }
        #expect(
            camera.map { [$0.type] + $0.payload } == [
                [0x81, 0x01, 0x00], [0x81, 0x01, 0x00], [0x81, 0x01, 0x00], [0x82] + MevoCamConfig.rawFusion.payload,
                [0x83, 0x02, 0x01, 0x05], [0x81, 0x01, 0x03],
            ])
        #expect(device.armed)
        #expect(await connection.isArmed)
        await connection.disarm()
    }

    /// A camera state goes out with no disarm; the Pi's ack and its answer arrive on `unattached`.
    @Test func cameraStateAnswersAreUnattached() async throws {
        let device = try LoopbackMevo(chunk: 64)
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: MevoLoopbackTests.fastPolicy, armMemory: MevoVolatileArmMemory())
        let unattached = Collected(connection.unattached)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure()
        try await connection.arm()
        // The Pi's ack of a camera state, and its own camera state, as many as have arrived.
        @Sendable func answers(_ list: [MevoShotMessage]) -> (acks: Int, states: Int) {
            let pi = list.filter { $0.source == .pi }
            return (
                pi.filter { $0.message == .configAck(MevoAck(bus: 0x12, command: 0x01)) }.count,
                pi.filter { $0.message == .camState(0x01) }.count
            )
        }
        // The configuration's camera start was answered once.
        try await unattached.wait { answers($0) == (1, 1) }
        let before = device.sent.count
        try await connection.sendCameraState(.zero)
        try await unattached.wait { answers($0) == (2, 2) }
        let sent = device.sent.dropFirst(before).filter { $0.type != 0xAA }
        #expect(sent.map { [$0.type] + $0.payload } == [[0x81, 0x01, 0x00]])
        #expect(await connection.isArmed)
        await connection.disarm()
        await #expect(throws: MevoConnectionError.notConnected) { try await connection.sendCameraState(.zero) }
        await #expect(throws: MevoConnectionError.notConnected) { try await connection.restartCamera() }
    }
}

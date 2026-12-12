import Foundation
import Network
import Synchronization
import Testing

@testable import EPTLaunchKit

/// FakeMevo behind a real TCP listener on localhost, so `MevoConnection` runs over
/// Network.framework as it does against the device. Replies go out a few bytes per send, so frames
/// arrive split at arbitrary points.
final class LoopbackMevo: Sendable {
    private struct State {
        var device = FakeMevo()
        var connections: [NWConnection] = []
        var accepted = 0
    }

    private let listener: NWListener
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "LoopbackMevo")
    /// Bytes per send.
    let chunk: Int

    init(chunk: Int = 7, configure: (inout FakeMevo) -> Void = { _ in }) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.chunk = chunk
        state.withLock { configure(&$0.device) }
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            state.withLock {
                $0.connections.append(connection)
                $0.accepted += 1
            }
            connection.start(queue: queue)
            receive(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Mutex(false)
            listener.stateUpdateHandler = { [listener] newState in
                switch newState {
                case .ready:
                    if once.withLock({
                        let done = $0; $0 = true; return !done
                    }) {
                        continuation.resume(returning: listener.port!.rawValue)
                    }
                case .failed(let error):
                    if once.withLock({
                        let done = $0; $0 = true; return !done
                    }) {
                        continuation.resume(throwing: error)
                    }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, complete, error in
            if let data, !data.isEmpty {
                let out = state.withLock { s -> [UInt8] in
                    s.device.write([UInt8](data))
                    return s.device.read()
                }
                send(out, on: connection)
            }
            if !complete, error == nil { receive(connection) }
        }
    }

    private func send(_ bytes: [UInt8], on connection: NWConnection) {
        var index = 0
        while index < bytes.count {
            let end = min(index + chunk, bytes.count)
            connection.send(content: Data(bytes[index ..< end]), completion: .contentProcessed { _ in })
            index = end
        }
    }

    /// Changes the device and sends whatever that queued to the newest connection.
    func device(_ change: (inout FakeMevo) -> Void) {
        let (out, connection) = state.withLock { s -> ([UInt8], NWConnection?) in
            change(&s.device)
            return (s.device.read(), s.connections.last)
        }
        if let connection { send(out, on: connection) }
    }

    /// Drops every connection, as a device that walks out of Wi-Fi range would.
    func dropConnections() {
        let connections = state.withLock { s -> [NWConnection] in
            defer { s.connections.removeAll() }
            return s.connections
        }
        for connection in connections { connection.cancel() }
    }

    var accepted: Int { state.withLock { $0.accepted } }
    var armed: Bool { state.withLock { $0.device.armed } }
    var sent: [MevoFrame] { state.withLock { $0.device.sent } }

    func stop() {
        dropConnections()
        listener.cancel()
    }
}

/// Collects a stream's elements for polling.
final class Collected<Element: Sendable>: Sendable {
    private let items = Mutex<[Element]>([])
    private let task = Mutex<Task<Void, Never>?>(nil)

    init(_ stream: AsyncStream<Element>) {
        let t = Task { [weak self] in
            for await item in stream { self?.items.withLock { $0.append(item) } }
        }
        task.withLock { $0 = t }
    }

    var all: [Element] { items.withLock { $0 } }

    /// Waits (real time, briefly) until the condition holds.
    func wait(until condition: ([Element]) -> Bool, timeout: Duration = .seconds(10)) async throws {
        let clock = ContinuousClock()
        let end = clock.now + timeout
        while !condition(all) {
            guard clock.now < end else { throw LoopbackError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    deinit { task.withLock { $0?.cancel() } }
}

enum LoopbackError: Error { case timedOut }

@Suite("Mevo+ connection over loopback", .serialized, .timeLimit(.minutes(1)))
struct MevoLoopbackTests {
    static var fastPolicy: MevoConnectionPolicy {
        var policy = MevoConnectionPolicy()
        policy.tick = .milliseconds(10)
        policy.firstBackoff = .milliseconds(50)
        policy.backoffStep = .milliseconds(50)
        policy.connectTimeout = .seconds(2)
        return policy
    }

    /// Connect, configure and arm over TCP with every reply split into 7-byte sends; a shot comes
    /// through with its revisions; disarm sends B0 [01 00] and closes.
    @Test func armsAndReadsAShotFromSplitReads() async throws {
        let device = try LoopbackMevo(chunk: 7)
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory())
        let shots = Collected(connection.shots)
        let handshake = try await connection.connect(host: "127.0.0.1", port: port)
        #expect(handshake.modelName == "Mevo+" && !handshake.wasArmed)
        try await connection.configure()
        try await connection.arm()
        #expect(await connection.isArmed)

        device.device { $0.push(shot: try! FakeShot.fullSwing()) }
        try await shots.wait { $0.last?.state == .complete }
        let snapshots = shots.all
        #expect(Set(snapshots.map(\.id)).count == 1)
        #expect(snapshots.map(\.revision) == Array(0 ... 5) + [5])
        let record = try #require(snapshots.last)
        #expect(record.results.map(\.type) == [0xE8, 0xD4, 0xED, 0xEF, 0xED])
        #expect(record.flight != nil && record.club != nil && record.spin != nil && record.early != nil)

        await connection.disarm()
        #expect(device.sent.last.map { ($0.type, $0.payload) } ?? (0, []) == (0xB0, [0x01, 0x00]))
        #expect(await connection.waitUntilEnded() == .stopped)
    }

    /// A club change while armed: the connection writes param 0x16 alone and the device is armed
    /// again after.
    @Test func clubClassChangeReArms() async throws {
        let device = try LoopbackMevo(chunk: 64)
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory())
        let events = Collected(connection.events)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure()
        try await connection.arm()
        try await connection.configureClubClass(.wedge)
        try await events.wait { $0.filter { $0 == .armed }.count == 2 }
        let clubClass = device.sent.filter { $0.type == 0xBF && $0.payload.count > 3 && $0.payload[3] == 0x16 }
        #expect(clubClass.map(\.payload) == [[0x06, 0x00, 0x00, 0x16, 0x00, 0x00, 0x02]])
        let armed = await connection.isArmed
        #expect(device.armed && armed)
        await connection.disarm()
    }

    /// The device vanishes mid-shot: the open shot is published as lost with what had arrived, and
    /// `run` reconnects, configures and arms again.
    @Test func dropMidShotThenReconnects() async throws {
        let device = try LoopbackMevo(chunk: 64)
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory())
        let shots = Collected(connection.shots)
        let events = Collected(connection.events)
        let running = Task { await connection.run(host: "127.0.0.1", port: port) }
        try await events.wait { $0.contains(.armed) }

        let v = try Vectors.shared
        device.device {
            $0.push(.avr, 0xE5, FakeMevo.shotText("BALL TRIGGER: 63 ms"))
            $0.push(.avr, 0xE8, v.payload("XI_SHOT_E8"))
        }
        try await shots.wait { $0.last?.early != nil }
        device.dropConnections()
        try await shots.wait { $0.last?.state == .connectionLost }
        let lost = try #require(shots.all.last)
        #expect(lost.messages.map(\.type) == [0xE5, 0xE8])

        try await events.wait { $0.filter { $0 == .armed }.count >= 2 }
        // The device stayed armed through the drop; it is taken back as ours.
        #expect(device.accepted == 2)
        #expect(events.all.contains(.takingOver(remembered: true)))
        #expect(events.all.contains { if case .disconnected(.closedByDevice) = $0 { true } else { false } })
        #expect(events.all.contains { if case .waiting = $0 { true } else { false } })

        await connection.stop()
        await running.value
    }

    /// A device already armed (another app is using it) is left alone: no configuration, no arm,
    /// no disarm; the connection closes and says why.
    @Test func alreadyArmedDeviceIsLeftAlone() async throws {
        let device = try LoopbackMevo {
            $0.armed = true
        }
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory())
        await #expect(throws: MevoConnectionError.inUseByAnotherApp) {
            try await connection.connect(host: "127.0.0.1", port: port)
        }
        let written = device.sent.filter { [0xB0, 0xBF, 0xA5, 0xA4, 0x82, 0x81].contains($0.type) }
        #expect(written.isEmpty)
        #expect(device.armed)
        #expect(await connection.waitUntilEnded() == .inUseByAnotherApp)
    }

    /// Asked to take over, a device armed by another app is disarmed, configured and armed again.
    @Test func takeOverDisarmsAndReconfigures() async throws {
        let device = try LoopbackMevo { $0.armed = true }
        defer { device.stop() }
        let port = try await device.start()
        let memory = MevoVolatileArmMemory()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: memory)
        let events = Collected(connection.events)
        let handshake = try await connection.connect(host: "127.0.0.1", port: port, takeOver: true)
        #expect(handshake.wasArmed)
        try await connection.configure()
        try await connection.arm()
        try await events.wait { $0.contains(.armed) }
        #expect(events.all.contains(.takingOver(remembered: false)))
        // The disarm comes first, before any setting is written.
        let writes = device.sent.filter { [0xB0, 0xBF].contains($0.type) }.map { "\($0.type) \($0.payload.mevoHex)" }
        #expect(writes.first == "176 0100")
        #expect(writes.last == "176 0101")
        #expect(device.armed && memory.armedByUs(host: "127.0.0.1"))
        await connection.stop()
    }

    /// A device this app armed last and never disarmed (the app was killed) is taken back without
    /// being asked.
    @Test func rememberedDeviceIsTakenBack() async throws {
        let device = try LoopbackMevo { $0.armed = true }
        defer { device.stop() }
        let port = try await device.start()
        let connection = MevoConnection(
            policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory(armedByUs: ["127.0.0.1"]))
        let events = Collected(connection.events)
        try await connection.connect(host: "127.0.0.1", port: port)
        try await connection.configure()
        try await connection.arm()
        try await events.wait { $0.contains(.armed) }
        #expect(events.all.contains(.takingOver(remembered: true)))
        await connection.stop()
    }

    /// Stopping disarms the device (B0 [01 00], confirmed) and forgets that we armed it, so the
    /// next connect finds it free; a session that was armed marks it as ours meanwhile.
    @Test func stopDisarmsCleanly() async throws {
        let device = try LoopbackMevo()
        defer { device.stop() }
        let port = try await device.start()
        let memory = MevoVolatileArmMemory()
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: memory)
        let events = Collected(connection.events)
        let running = Task { await connection.run(host: "127.0.0.1", port: port) }
        try await events.wait { $0.contains(.armed) }
        #expect(memory.armedByUs(host: "127.0.0.1"))
        await connection.stop()
        await running.value
        #expect(!device.armed)
        #expect(device.sent.last.map { "\($0.type) \($0.payload.mevoHex)" } == "176 0100")
        #expect(!memory.armedByUs(host: "127.0.0.1"))
        #expect(events.all.contains(.disconnected(.stopped)))
    }

    @Test func defaultsMemoryPersistsPerHost() {
        let suite = "EPTLaunchKitTests.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let memory = MevoDefaultsArmMemory(suiteName: suite)
        memory.setArmedByUs(true, host: "192.0.2.1")
        #expect(MevoDefaultsArmMemory(suiteName: suite).armedByUs(host: "192.0.2.1"))
        #expect(!memory.armedByUs(host: "192.0.2.2"))
        memory.setArmedByUs(false, host: "192.0.2.1")
        #expect(!memory.armedByUs(host: "192.0.2.1"))
    }

    /// Nothing listening: the connect fails quickly with a reason.
    @Test func refusedConnectFails() async throws {
        let device = try LoopbackMevo()
        let port = try await device.start()
        device.stop()
        try await Task.sleep(for: .milliseconds(50))
        let connection = MevoConnection(policy: Self.fastPolicy, armMemory: MevoVolatileArmMemory())
        await #expect(throws: MevoConnectionError.self) { try await connection.connect(host: "127.0.0.1", port: port) }
    }

    /// The back-off: 1 s, +1 s per failure, at most 15 s.
    @Test func backoff() {
        let policy = MevoConnectionPolicy.standard
        #expect(
            (0 ..< 17).map { policy.backoff(afterFailures: $0) }.suffix(3) == [
                .seconds(15), .seconds(15), .seconds(15),
            ])
        #expect(policy.backoff(afterFailures: 0) == .seconds(1) && policy.backoff(afterFailures: 4) == .seconds(5))
    }
}

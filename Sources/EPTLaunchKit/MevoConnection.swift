// EPT LaunchKit: the network side. Replaces ironsight's src/conn.rs (a blocking TCP stream) with
// Network.framework, and takes the session rules of its FRP driver (src/driver/mod.rs: 5 s
// connect timeout, a session ends after 10 s without a frame, decode errors are logged and the
// session carries on) and the reconnect back-off of flightrelay's host (1 s, +1 s per failure, at
// most 15 s, reset after a session of 10 s or more). ironsight is (c) 2026 Eric Thill,
// MIT OR Apache-2.0; see NOTICE and THIRD-PARTY-ironsight.txt.
//
// This library's own rule: a device that is already armed when we connect is in use by another app (FS
// Golf) and is left alone, not reconfigured, unless this app armed it last (`MevoArmMemory`) or
// the caller asks to take it over.

import Foundation
import Network
import os

/// A monotonic clock, injectable for tests.
public protocol MevoClock: Sendable {
    /// Time since an arbitrary origin; never goes back.
    func now() -> Duration
    func sleep(for duration: Duration) async throws
}

/// The system's monotonic clock, from the moment it was made.
public struct MevoContinuousClock: MevoClock {
    private let origin = ContinuousClock.now

    public init() {}

    public func now() -> Duration { origin.duration(to: .now) }
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// Timings of a connection. `standard` is ironsight's.
public struct MevoConnectionPolicy: Sendable, Equatable {
    /// How long the TCP connection may take to open.
    public var connectTimeout: Duration = .seconds(5)
    /// A session with no frame for this long has ended.
    public var silenceTimeout: Duration = .seconds(10)
    /// Keepalive interval once armed (ironsight's driver uses 3 s).
    public var keepaliveInterval: Duration = .seconds(3)
    /// Time limit of each client operation (`MevoClient.operationTimeout`).
    public var operationTimeout: Duration = MevoClient.defaultOperationTimeout
    /// Time limit of a camera configuration (`MevoClient.cameraTimeout`).
    public var cameraTimeout: Duration = MevoClient.cameraSetupTimeout
    /// How long the camera runs in standard mode before a Fusion configuration is sent. Zero sends
    /// it as soon as the standard one finishes, closer to FS Golf, which sends Raw Fusion directly
    /// or a fraction of a second after a standard configuration (docs/protocol-notes.md).
    public var cameraWarmup: Duration = MevoCameraMode.warmup
    /// How often timers run between frames.
    public var tick: Duration = .milliseconds(100)
    /// Send the handshake's time sync at the start of a whole second (``MevoClient/timeSyncWallClock``),
    /// so the device's clock starts within the link's latency of this device's instead of up to a
    /// second behind. Off by default: ironsight sends it at once.
    public var alignsTimeSyncToSecond = false
    /// Wait before reconnecting after `failures` failures in a row: 1 s + 1 s each, at most 15 s.
    public var firstBackoff: Duration = .seconds(1)
    /// Added to the wait for each failure in a row.
    public var backoffStep: Duration = .seconds(1)
    /// The longest wait between attempts (unless the device is in use or long unreachable).
    public var maxBackoff: Duration = .seconds(15)
    /// A session at least this long resets the back-off.
    public var resetAfter: Duration = .seconds(10)
    /// Wait before trying again a device that another app was using.
    public var inUseBackoff: Duration = .seconds(300)
    /// A device not reached for this long (switched off, out of range) is tried only every
    /// `slowRetry`, so the reader doesn't knock every 15 s all day. A new `run` (a settings
    /// change, live reading turned off and on) starts again at once.
    public var slowAfter: Duration = .seconds(300)
    /// The wait between attempts once the device has been unreachable for `slowAfter`.
    public var slowRetry: Duration = .seconds(60)

    /// ironsight's timings.
    public static let standard = MevoConnectionPolicy()

    public init() {}

    /// The wait before the next attempt after `failures` failures in a row.
    public func backoff(afterFailures failures: Int) -> Duration {
        min(firstBackoff + backoffStep * failures, maxBackoff)
    }

    /// The wait before the next attempt, after `failures` in a row that ended for `reason`, with
    /// the device last reached (or the run started) `unreached` ago.
    public func delay(after reason: MevoConnectionError, failures: Int, unreached: Duration) -> Duration {
        if reason == .inUseByAnotherApp { return inUseBackoff }
        if reason.isUnreachable, unreached >= slowAfter { return max(slowRetry, backoff(afterFailures: failures)) }
        return backoff(afterFailures: failures)
    }
}

/// Why a connection or session ended.
public enum MevoConnectionError: Error, Equatable, Sendable, CustomStringConvertible {
    case connectFailed(String)
    case connectTimedOut
    /// The device was armed when we connected: another app is using it. Nothing was changed.
    case inUseByAnotherApp
    /// An operation went unanswered, or a triggered shot never finished.
    case timeout
    /// Nothing arrived for the silence timeout.
    case silent
    case closedByDevice
    case unsupportedDevice
    case notConnected
    case stopped

    /// Nothing answered at the address: the device is off, asleep or elsewhere.
    public var isUnreachable: Bool {
        switch self {
        case .connectFailed, .connectTimedOut: true
        default: false
        }
    }

    public var description: String {
        switch self {
        case .connectFailed(let why): "could not connect: \(why)"
        case .connectTimedOut: "could not connect in time"
        case .inUseByAnotherApp: "in use by another app (already armed)"
        case .timeout: "the device stopped answering"
        case .silent: "nothing heard from the device"
        case .closedByDevice: "the device closed the connection"
        case .unsupportedDevice: "not a Mevo+"
        case .notConnected: "not connected"
        case .stopped: "stopped"
        }
    }
}

/// How a camera configuration ended.
public struct MevoCameraSetup: Equatable, Sendable {
    /// "warm-up (standard)", "Fusion" or "Raw Fusion".
    public var preset: String
    /// The device finished every step (config ack, readback, start ack, parameter ack).
    public var finished: Bool
    /// The step it stopped at, when unfinished.
    public var step: String?
    /// The device refused the step (0x94) rather than not answering it.
    public var refused: Bool

    public init(preset: String, finished: Bool, step: String? = nil, refused: Bool = false) {
        self.preset = preset
        self.finished = finished
        self.step = step
        self.refused = refused
    }

    /// "Fusion camera setup finished", "Raw Fusion camera setup unfinished at camera config ack
    /// (refused by the device)".
    public var description: String {
        if finished { return "\(preset) camera setup finished" }
        return
            "\(preset) camera setup unfinished at \(step ?? "?") (\(refused ? "refused by the device" : "no answer"))"
    }
}

/// What a connection reports besides shots.
public enum MevoConnectionEvent: Equatable, Sendable {
    case connecting(host: String, port: UInt16)
    case connected(MevoHandshake)
    case configured
    /// A camera configuration finished or stopped unfinished (refused or unanswered); either way
    /// the session goes on.
    case cameraSetup(MevoCameraSetup)
    case armed
    case triggered
    case status(MevoStatusSnapshot)
    case disconnected(MevoConnectionError)
    /// Waiting before the next attempt.
    case waiting(Duration)
    /// The device was armed on connect and is being taken: back, because this app armed it last
    /// (`remembered`), or over, because the caller asked to.
    case takingOver(remembered: Bool)
    /// A line for the log. Never carries identity payloads, the Wi-Fi frame or the serial.
    case log(String)
}

/// A Mevo+ on TCP port 5100. Connect, configure and arm one step at a time, or let `run` keep a
/// session going (with reconnects). Shots come on `shots`, one snapshot per revision.
public actor MevoConnection {
    /// Shots: a snapshot at the trigger, one per result revision, and one when the shot ends.
    public nonisolated let shots: AsyncStream<MevoShotRecord>
    /// Connection progress, statuses and log lines.
    public nonisolated let events: AsyncStream<MevoConnectionEvent>
    /// Every message that arrived outside a shot, so none is dropped (identity payloads empty).
    public nonisolated let unattached: AsyncStream<MevoShotMessage>
    /// Every frame as received, when made with `captureFrames` (else nothing comes).
    public nonisolated let frames: AsyncStream<MevoRawFrame>
    private let shotSink: AsyncStream<MevoShotRecord>.Continuation
    private let eventSink: AsyncStream<MevoConnectionEvent>.Continuation
    private let unattachedSink: AsyncStream<MevoShotMessage>.Continuation
    private let frameSink: AsyncStream<MevoRawFrame>.Continuation
    private let captureFrames: Bool
    private let wallClock: @Sendable (Duration) -> Date

    /// The connection's timings.
    public let policy: MevoConnectionPolicy
    private let clock: any MevoClock
    private let epoch: @Sendable () -> UInt32
    /// Who armed each host last.
    public nonisolated let armMemory: any MevoArmMemory
    private var host: String?
    private static let log = Logger(subsystem: "EPTLaunchKit", category: "connection")

    private var connection: NWConnection?
    private var generation = 0
    private var client: MevoClient
    private var splitter = MevoFrameSplitter()
    private var assembler: MevoShotAssembler
    private var lastHeard: Duration = .zero
    private var sessionStart: Duration = .zero
    private var tickTask: Task<Void, Never>?
    /// Wakes the client exactly when its aligned time sync is due (the tick is too coarse).
    private var timeSyncTask: Task<Void, Never>?
    private var readyWaiter: CheckedContinuation<Void, any Error>?
    private var waiters: [Waiter] = []
    private var endWaiters: [CheckedContinuation<MevoConnectionError, Never>] = []
    private var ended: MevoConnectionError?
    private var stopped = false
    private var settings: MevoSettings?

    private struct Waiter {
        let id: Int
        let match: @Sendable (MevoClientEvent) -> Bool
        let continuation: CheckedContinuation<MevoClientEvent, any Error>
    }
    private var nextWaiterID = 0
    /// Events no step was waiting for yet.
    private var unclaimed: [MevoClientEvent] = []

    /// - Parameters:
    ///   - policy: Timings: timeouts, keepalives, back-off.
    ///   - clock: The monotonic clock; injectable for tests.
    ///   - armMemory: Remembers which hosts this app armed last (see `connect`).
    ///   - captureFrames: Publish every received frame on `frames` (identity payloads withheld).
    ///   - epoch: Unix seconds for the handshake's time sync.
    public init(
        policy: MevoConnectionPolicy = .standard, clock: any MevoClock = MevoContinuousClock(),
        armMemory: any MevoArmMemory = MevoDefaultsArmMemory(), captureFrames: Bool = false,
        epoch: @escaping @Sendable () -> UInt32 = { UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)) }
    ) {
        self.policy = policy
        self.captureFrames = captureFrames
        self.armMemory = armMemory
        self.clock = clock
        self.epoch = epoch
        (shots, shotSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        (events, eventSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(256))
        // Unbounded: nothing is dropped. Their readers keep up (one line each).
        (unattached, unattachedSink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        (frames, frameSink) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        client = MevoClient(
            keepaliveInterval: policy.keepaliveInterval, operationTimeout: policy.operationTimeout,
            cameraTimeout: policy.cameraTimeout, epoch: epoch)
        let wallOrigin = Date()
        let monoOrigin = clock.now()
        let wallClock: @Sendable (Duration) -> Date = { wallOrigin.addingTimeInterval(($0 - monoOrigin).seconds) }
        self.wallClock = wallClock
        assembler = MevoShotAssembler(wallClock: wallClock)
    }

    // MARK: Step by step

    /// Opens the connection and runs the handshake.
    ///
    /// A device found armed is normally another app's (FS Golf's) and is left alone: the
    /// connection closes and this throws `inUseByAnotherApp`. Two exceptions, both of which make
    /// the next `configure` disarm the device first:
    /// - this app armed it last and never disarmed it cleanly (`armMemory`): it is taken back;
    /// - `takeOver` is true: it is taken over whoever armed it. The other app loses the Mevo+
    ///   (FS Golf stops getting shots) until it connects again. For a user's explicit "Take over
    ///   the Mevo+".
    @discardableResult
    public func connect(host: String, port: UInt16 = 5100, takeOver: Bool = false) async throws -> MevoHandshake {
        close(.stopped, report: false)
        stopped = false
        ended = nil
        generation += 1
        let gen = generation
        client = MevoClient(
            keepaliveInterval: policy.keepaliveInterval, operationTimeout: policy.operationTimeout,
            cameraTimeout: policy.cameraTimeout, epoch: epoch)
        if policy.alignsTimeSyncToSecond {
            let wallClock = self.wallClock
            client.timeSyncWallClock = { wallClock($0).timeIntervalSince1970 }
        }
        splitter = MevoFrameSplitter()
        unclaimed.removeAll()
        self.host = host
        emit(.connecting(host: host, port: port))
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw MevoConnectionError.connectFailed("port \(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.stateChanged(state, gen) }
        }
        connection.start(queue: DispatchQueue(label: "EPTLaunchKit.connection"))
        let timeout = Task { [clock, policy] in
            try? await clock.sleep(for: policy.connectTimeout)
            self.connectTimedOut(gen)
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { readyWaiter = $0 }
        sessionStart = clock.now()
        lastHeard = sessionStart
        receive(on: connection, gen)
        tickTask = Task { [clock, policy] in
            while !Task.isCancelled {
                try? await clock.sleep(for: policy.tick)
                self.tick(gen)
            }
        }
        client.handshake()
        pump()
        guard case .handshake(let handshake) = try await wait(for: { if case .handshake = $0 { true } else { false } })
        else {
            throw MevoConnectionError.notConnected
        }
        if handshake.wasArmed {
            let remembered = armMemory.armedByUs(host: host)
            guard remembered || takeOver else {
                emit(.log("device already armed on connect: in use by another app, left alone"))
                close(.inUseByAnotherApp, report: true)
                throw MevoConnectionError.inUseByAnotherApp
            }
            emit(
                .log(
                    remembered
                        ? "device still armed by this app: taking it back"
                        : "device armed by another app: taking it over as asked"))
            emit(.takingOver(remembered: remembered))
        }
        emit(.connected(handshake))
        Self.log.info(
            "connected: \(handshake.modelName, privacy: .public) AVR \(handshake.avrVersion ?? "unknown", privacy: .public) DSP tag \(handshake.dspTag ?? "unknown", privacy: .public)"
        )
        return handshake
    }

    /// Writes the settings and starts the camera in standard mode (the warm-up). For a Fusion
    /// camera mode the Fusion preset follows `policy.cameraWarmup` later, between shots, with a
    /// disarm before and an arm after. A camera that does not finish its setup is a warning
    /// (`cameraSetup` unfinished), not an error.
    public func configure(_ settings: MevoSettings = MevoSettings()) async throws {
        guard connection != nil, ended == nil else { throw MevoConnectionError.notConnected }
        self.settings = settings
        assembler.settings = settings
        client.configure(settings)
        client.configureCamera(.warmup, then: settings.camera.preset, after: policy.cameraWarmup)
        if settings.camera != .standard {
            emit(
                .log(
                    "camera warm-up in standard mode; the \(settings.camera.title) configuration follows in \(policy.cameraWarmup)"
                ))
        }
        pump()
        _ = try await wait(for: { $0 == .configured })
        _ = try await wait(for: Self.isCameraSetup)
    }

    /// Writes the club class alone (``MevoClient/configureClubClass(_:)``), as FS Golf does when the
    /// golfer picks another club. A shot in progress finishes first. An armed device is disarmed
    /// first; it is armed again after this returns (`events` reports `armed`), and may refuse the
    /// arm for a few seconds, as it does for FS Golf. The club class is kept for the reconnects of
    /// a `run`.
    public func configureClubClass(_ clubClass: MevoClubClass) async throws {
        guard connection != nil, ended == nil else { throw MevoConnectionError.notConnected }
        settings?.clubClass = clubClass
        assembler.settings = settings
        // A `configured` no step waited for is not this write's.
        unclaimed.removeAll { $0 == .configured }
        client.configureClubClass(clubClass)
        pump()
        _ = try await wait(for: { $0 == .configured })
    }

    /// Sends camera state `state` to the Pi (0x81 `[01 NN]`, ``MevoClient/sendCameraState(_:)``),
    /// between shots, and returns without waiting for it. The Pi's ack (0x95), or its refusal
    /// (0x94), and its own camera state arrive on `unattached`. What the states mean isn't known
    /// (``MevoCameraState``).
    public func sendCameraState(_ state: MevoCameraState) async throws {
        guard connection != nil, ended == nil else { throw MevoConnectionError.notConnected }
        client.sendCameraState(state)
        pump()
    }

    /// Restarts the camera as FS Golf's cold start did when it brought back a camera that had stopped
    /// tracking shots (``MevoClient/restartCamera(_:)``): after any shot in progress, a disarm; camera
    /// state 0 three times, a second apart; the session's camera configuration (the Fusion preset, or
    /// the standard one before the warm-up is over); camera state 3; then the arm again (`events`
    /// reports `armed` after this returns, and the device may refuse the arm for a few seconds first).
    /// Returns how the camera's part ended, also reported on `events` as `cameraSetup`; a refused or
    /// unanswered step is a warning, and the arm still follows.
    ///
    /// This replays one observed recovery (docs/protocol-notes.md, "Why the camera matters for club
    /// data"). It isn't proven to bring a camera back, and what the camera states mean isn't known.
    @discardableResult
    public func restartCamera() async throws -> MevoCameraSetup {
        guard connection != nil, ended == nil else { throw MevoConnectionError.notConnected }
        let config = client.pendingCameraDue == nil ? (settings?.camera.preset ?? .warmup) : .warmup
        // A camera event no step waited for (a Fusion preset after the warm-up) is not this one's.
        unclaimed.removeAll(where: Self.isCameraSetup)
        client.restartCamera(config)
        emit(.log("restarting the camera"))
        pump()
        let event = try await wait(for: Self.isCameraSetup)
        guard let setup = cameraSetup(for: event) else { throw MevoConnectionError.notConnected }
        return setup
    }

    /// Arms the device. After a full configuration the Mevo+ may refuse for up to ~30 s; the arm
    /// retries until the operation timeout.
    public func arm() async throws {
        guard connection != nil, ended == nil else { throw MevoConnectionError.notConnected }
        client.arm()
        pump()
        _ = try await wait(for: { $0 == .armed })
    }

    /// Disarms an armed device (B0 `[01 00]`, waiting briefly for the device to confirm) and
    /// closes the connection. There is no connected-but-disarmed state: keepalives stop with the
    /// disarm and the device would go quiet.
    public func disarm() async {
        if connection != nil, ended == nil, client.isArmed {
            // A take-over's first disarm left its confirmation unclaimed: wait for this one's.
            unclaimed.removeAll { $0 == .disarmed }
            client.disarm()
            pump()
            let gen = generation
            let timer = Task { [clock] in
                try? await clock.sleep(for: .seconds(2))
                self.close(.stopped, report: true, ifGeneration: gen)
            }
            _ = try? await wait(for: { $0 == .disarmed })
            timer.cancel()
        }
        close(.stopped, report: true)
    }

    /// Waits until the current session ends and returns why.
    public func waitUntilEnded() async -> MevoConnectionError {
        if let ended { return ended }
        if connection == nil { return .notConnected }
        return await withCheckedContinuation { endWaiters.append($0) }
    }

    /// The device is armed.
    public var isArmed: Bool { client.isArmed }

    // MARK: Supervised

    /// Keeps a session going until `stop()` or cancellation: connect, configure, arm, read shots,
    /// and after any loss reconnect with back-off. A device found in use by another app is retried
    /// only after `policy.inUseBackoff`; with `takeOver` it is taken over instead (see `connect`).
    /// A device this app armed and lost (a dropped connection) is always taken back.
    public func run(host: String, port: UInt16 = 5100, settings: MevoSettings = MevoSettings(), takeOver: Bool = false)
        async
    {
        stopped = false
        var settings = settings
        var failures = 0
        // When the device last answered; the run's start counts as the first.
        var reached = clock.now()
        while !stopped, !Task.isCancelled {
            let started = clock.now()
            var reason: MevoConnectionError
            do {
                try await connect(host: host, port: port, takeOver: takeOver)
                reached = clock.now()
                try await configure(settings)
                try await arm()
                reason = await waitUntilEnded()
            } catch let error as MevoConnectionError {
                reason = error
                close(error, report: true)
            } catch {
                reason = .connectFailed("\(error)")
                close(reason, report: true)
            }
            if stopped || Task.isCancelled { break }
            // A club class set during the session (`configureClubClass`) outlives it.
            if let clubClass = self.settings?.clubClass { settings.clubClass = clubClass }
            if clock.now() - started >= policy.resetAfter { failures = 0 }
            if !reason.isUnreachable { reached = clock.now() }
            let delay = policy.delay(after: reason, failures: failures, unreached: clock.now() - reached)
            failures += 1
            emit(.waiting(delay))
            try? await clock.sleep(for: delay)
        }
    }

    /// Ends `run` and closes the connection, disarming an armed device first.
    public func stop() async {
        stopped = true
        await disarm()
    }

    /// Ends `shots` and `events` for good, so their readers finish once they have taken what is
    /// already queued. For an owner that is done with this connection, after `stop()`.
    public func finish() {
        shotSink.finish()
        eventSink.finish()
        unattachedSink.finish()
        frameSink.finish()
    }

    // MARK: Network

    private func stateChanged(_ state: NWConnection.State, _ gen: Int) {
        guard gen == generation else { return }
        switch state {
        case .ready:
            readyWaiter?.resume()
            readyWaiter = nil
        case .failed(let error), .waiting(let error):
            if let waiter = readyWaiter {
                readyWaiter = nil
                waiter.resume(throwing: MevoConnectionError.connectFailed("\(error)"))
                close(.connectFailed("\(error)"), report: true)
            } else {
                close(.closedByDevice, report: true)
            }
        case .cancelled, .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func connectTimedOut(_ gen: Int) {
        guard gen == generation, let waiter = readyWaiter else { return }
        readyWaiter = nil
        waiter.resume(throwing: MevoConnectionError.connectTimedOut)
        close(.connectTimedOut, report: true)
    }

    private nonisolated func receive(on connection: NWConnection, _ gen: Int) {
        let clock = self.clock
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            // Stamp receipt here, before any hop.
            let received = clock.now()
            let bytes = data.map { [UInt8]($0) } ?? []
            let failed = error != nil
            Task { await self?.received(bytes, at: received, complete: isComplete, failed: failed, gen, connection) }
        }
    }

    private func received(
        _ bytes: [UInt8], at time: Duration, complete: Bool, failed: Bool, _ gen: Int, _ connection: NWConnection
    ) {
        guard gen == generation, ended == nil else { return }
        if !bytes.isEmpty {
            lastHeard = time
            for wire in splitter.feed(bytes) {
                if captureFrames {
                    frameSink.yield(MevoRawFrame(wire: wire, received: time, receivedAt: wallClock(time)))
                }
                client.receive(wire: wire, at: time)
            }
            pump(at: time)
        }
        if complete || failed {
            close(.closedByDevice, report: true)
            return
        }
        receive(on: connection, gen)
    }

    private func tick(_ gen: Int) {
        guard gen == generation, ended == nil, connection != nil else { return }
        let now = clock.now()
        if now - lastHeard >= policy.silenceTimeout {
            emit(.log("nothing heard for \(policy.silenceTimeout): ending the session"))
            close(.silent, report: true)
            return
        }
        pump(at: now)
        if let shot = assembler.tick(now: now) { shotSink.yield(shot) }
    }

    /// Schedules a wake for the client's aligned time sync, if it is waiting for one.
    private func scheduleTimeSync() {
        guard timeSyncTask == nil, let due = client.timeSyncDue else { return }
        let gen = generation
        timeSyncTask = Task { [clock] in
            try? await clock.sleep(for: max(.zero, due - clock.now()))
            self.timeSyncWake(gen)
        }
    }

    private func timeSyncWake(_ gen: Int) {
        timeSyncTask = nil
        guard gen == generation, ended == nil, connection != nil else { return }
        pump(at: clock.now())
    }

    /// Polls the client until it has nothing more to do now, sends what it queued and publishes
    /// what it produced.
    private func pump(at time: Duration? = nil) {
        guard ended == nil else { return }
        let now = max(time ?? clock.now(), clock.now())
        while ended == nil {
            let event: MevoClientEvent?
            do {
                event = try client.poll(at: now)
            } catch {
                switch error {
                case .wire(let wire):
                    // As ironsight's driver: log it and carry on.
                    emit(.log("could not read a frame: \(wire)"))
                    flush()
                    takeReceived(event: nil)
                    continue
                case .timeout:
                    flush()
                    close(.timeout, report: true)
                case .unsupportedDevice:
                    close(.unsupportedDevice, report: true)
                }
                return
            }
            flush()
            takeReceived(event: event)
            if let event { handle(event) }
            if event == nil, !client.hasInbound { break }
        }
        scheduleTimeSync()
    }

    private func takeReceived(event: MevoClientEvent?) {
        let envelopes = client.received
        client.received.removeAll(keepingCapacity: true)
        if envelopes.isEmpty {
            publish(assembler.observe(nil, event: event))
        }
        for (index, env) in envelopes.enumerated() {
            if case .unknown(let type) = env.message {
                emit(
                    .log(
                        String(
                            format: "unknown message type 0x%02X from %@, %d bytes", type, env.source.description,
                            env.payload.count)))
            }
            publish(assembler.observe(env, event: index == envelopes.count - 1 ? event : nil))
        }
        for message in assembler.takeUnattached() { unattachedSink.yield(message) }
    }

    private func publish(_ shots: [MevoShotRecord]) {
        for shot in shots { shotSink.yield(shot) }
    }

    private func handle(_ event: MevoClientEvent) {
        switch event {
        case .configured: emit(.configured)
        case .cameraConfigured:
            if let setup = cameraSetup(for: event) { emit(.cameraSetup(setup)) }
        case .cameraSetupUnfinished:
            if let setup = cameraSetup(for: event) {
                emit(.cameraSetup(setup))
                emit(.log("\(setup.description), continuing"))
            }
        case .armed:
            if let host { armMemory.setArmedByUs(true, host: host) }
            emit(.armed)
        case .disarmed:
            // Disarmed cleanly: no longer ours to take back.
            if let host { armMemory.setArmedByUs(false, host: host) }
        case .trigger: emit(.triggered)
        case .keepalive(let status): emit(.status(status))
        case .shotComplete: emit(.armed)
        default: break
        }
        if let index = waiters.firstIndex(where: { $0.match(event) }) {
            waiters.remove(at: index).continuation.resume(returning: event)
        } else {
            // Kept for a step that starts waiting after the event came.
            unclaimed.append(event)
            if unclaimed.count > 64 { unclaimed.removeFirst() }
        }
    }

    /// The event ends a camera configuration, finished or not.
    private static func isCameraSetup(_ event: MevoClientEvent) -> Bool {
        switch event {
        case .cameraConfigured, .cameraSetupUnfinished: true
        default: false
        }
    }

    /// How a camera configuration ended, from its event; nil for any other event.
    private func cameraSetup(for event: MevoClientEvent) -> MevoCameraSetup? {
        switch event {
        case .cameraConfigured(let fusion):
            MevoCameraSetup(preset: cameraPreset(fusion: fusion), finished: true)
        case .cameraSetupUnfinished(let step, let fusion, let refused):
            MevoCameraSetup(preset: cameraPreset(fusion: fusion), finished: false, step: step, refused: refused)
        default:
            nil
        }
    }

    /// The name of the preset a camera event is about: the warm-up, or the session's Fusion mode.
    private func cameraPreset(fusion: Bool) -> String {
        fusion ? (settings?.camera ?? .fusion).title : "warm-up (standard)"
    }

    private func flush() {
        guard !client.outbox.isEmpty else { return }
        let bytes = client.outbox.flatMap(\.wire)
        client.outbox.removeAll(keepingCapacity: true)
        connection?.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func wait(for match: @escaping @Sendable (MevoClientEvent) -> Bool) async throws -> MevoClientEvent {
        if let index = unclaimed.firstIndex(where: match) {
            let event = unclaimed[index]
            unclaimed.removeFirst(index + 1)
            return event
        }
        if let ended { throw ended }
        nextWaiterID += 1
        let id = nextWaiterID
        return try await withCheckedThrowingContinuation {
            waiters.append(Waiter(id: id, match: match, continuation: $0))
        }
    }

    private func close(_ reason: MevoConnectionError, report: Bool, ifGeneration gen: Int) {
        guard gen == generation else { return }
        close(reason, report: report)
    }

    private func close(_ reason: MevoConnectionError, report: Bool) {
        guard let connection else { return }
        flush()
        self.connection = nil
        ended = reason
        tickTask?.cancel()
        tickTask = nil
        timeSyncTask?.cancel()
        timeSyncTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        readyWaiter?.resume(throwing: reason)
        readyWaiter = nil
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(throwing: reason) }
        let enders = endWaiters
        endWaiters.removeAll()
        for ender in enders { ender.resume(returning: reason) }
        if let shot = assembler.connectionLost() { shotSink.yield(shot) }
        if report {
            emit(.disconnected(reason))
            Self.log.info("disconnected: \(reason.description, privacy: .public)")
        }
    }

    private func emit(_ event: MevoConnectionEvent) {
        if case .log(let line) = event { Self.log.debug("\(line, privacy: .public)") }
        eventSink.yield(event)
    }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

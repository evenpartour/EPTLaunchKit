// EPT LaunchKit: a Swift port of ironsight's Mevo+ client (https://github.com/divotmaker/ironsight,
// commit e03bca49). ironsight is (c) 2026 Eric Thill, MIT OR Apache-2.0; see NOTICE and
// THIRD-PARTY-ironsight.txt. Ported from src/client.rs (`BinaryClient::poll_at`).
//
// The client is a synchronous state machine with no I/O and no clock: received frames go into its
// inbox (`receive`), each `poll(at:)` handles at most one of them and the timers due, exactly in
// the order ironsight's `poll_at` does, and the frames to send collect in `outbox`. Tests drive it
// in virtual time; `MevoConnection` drives it from the network.

import Foundation

/// What a poll of the client produced.
public enum MevoClientEvent: Equatable, Sendable {
    /// DSP, AVR and PI sync done.
    case handshake(MevoHandshake)
    /// The device was disarmed (before a reconfiguration, or by `disarm`).
    case disarmed
    /// The AVR configuration was applied.
    case configured
    /// The camera configuration finished (config ack, readback, start ack, parameter ack);
    /// `fusion` for a Fusion preset.
    case cameraConfigured(fusion: Bool)
    /// Armed and waiting for a shot.
    case armed
    /// "BALL TRIGGER" or "CLUB TRIGGER".
    case trigger
    /// A shot result as it arrived, between `trigger` and `shotComplete`.
    case shotDatum(MevoShotDatum)
    /// Shot handled and the device re-armed; the latest result of each kind.
    case shotComplete(MevoShotData)
    /// A keepalive round trip finished; the latest statuses.
    case keepalive(MevoStatusSnapshot)
    /// The camera configuration stopped unfinished: refused (0x94) or unanswered within the camera
    /// timeout. A warning only: the next queued operation (the arm) still runs.
    case cameraSetupUnfinished(step: String, fusion: Bool, refused: Bool)
    /// A message no operation took.
    case message(MevoEnvelope)
}

/// What the handshake learned. Never the Wi-Fi name or password, nor the serial number.
public struct MevoHandshake: Equatable, Sendable {
    /// What the DSP (radar core) reported.
    public var dsp: MevoDspSync
    /// What the AVR (radar I/O, battery, shot results) reported.
    public var avr: MevoAvrSync
    /// What the Pi (camera processor) reported.
    public var pi: MevoPiSync

    /// The device was armed when we connected (DSP state 6): another app is probably using it.
    public var wasArmed: Bool { dsp.status.isArmed }
    /// "Mevo+" for DSP type 0x80, "Mevo Gen2" for 0xC0.
    public var modelName: String {
        switch dsp.dspType {
        case 0x80: "Mevo+"
        case 0xC0: "Mevo Gen2"
        default: dsp.devInfo.model ?? "Mevo"
        }
    }
    /// The tag in the DSP's device info, e.g. "BM17.03": a DSP/hardware tag, not the firmware
    /// version (a Mevo+ on AVR firmware 0.39 reports "BM17.03" here).
    public var dspTag: String? { dsp.devInfo.firmwareTag }
    /// The AVR's version ("0.39"), the number FS Golf calls the firmware.
    public var avrVersion: String? { avr.devInfo.version }
}

/// The latest statuses from keepalives and other polls.
public struct MevoStatusSnapshot: Equatable, Sendable {
    /// The DSP's latest status.
    public var dsp: MevoDspStatus?
    /// The AVR's latest status.
    public var avr: MevoAvrStatus?
    /// The Pi has answered a status poll.
    public var piSeen: Bool = false
}

/// Why the session cannot go on.
public enum MevoClientError: Error, Equatable, Sendable {
    /// An operation got no answer within its timeout, or a triggered shot never finished (the
    /// 30 s trigger watchdog). ironsight ends the session and reconnects.
    case timeout
    /// Bytes that could not be read. ironsight's driver logs these and carries on.
    case wire(MevoWireError)
    /// Not a Mevo+ or Gen2 (an Xi): this port does not drive it.
    case unsupportedDevice
}

/// The Mevo+ protocol client: a synchronous state machine with no I/O and no clock.
///
/// Queue operations (`handshake()`, `configure(_:)`, `configureCamera(_:then:after:)`, `arm()`,
/// `disarm()`, `restartCamera(_:)`), feed it received frames with `receive(wire:at:)`, call
/// `poll(at:)` until it returns nil, and send the frames it leaves in `outbox`. Operations run one
/// at a time, in order. Once armed it sends keepalives and reports shots by itself.
/// `MevoConnection` drives it over TCP; tests drive it in virtual time.
public struct MevoClient: Sendable {
    // Timeouts, as ironsight sets them.
    /// How long an operation may take before the session ends (`MevoClientError.timeout`).
    public static let defaultOperationTimeout: Duration = .seconds(30)
    /// The keepalive interval once armed.
    public static let defaultKeepaliveInterval: Duration = .seconds(1)
    /// How long a keepalive may go unanswered before it is dropped (not an error).
    public static let keepaliveTimeout: Duration = .seconds(3)
    /// How long a camera configuration may take before it is reported unfinished.
    public static let cameraSetupTimeout: Duration = .seconds(8)
    /// How long after "BALL TRIGGER" the shot must reach "PROCESSED".
    public static let triggerTimeout: Duration = .seconds(30)

    enum QueuedOp: Sendable {
        case handshake
        case configureAvr(MevoAvrSettings)
        case configureCamera(MevoCamConfig, followUp: CameraFollowUp?)
        case arm
        case disarm
        case keepalive
        case cameraState(UInt8)
        /// `setup`: the configuration after the warm-up, sent as a restart; a refused stop doesn't end it.
        case restartCamera(MevoCamConfig, setup: Bool = false)

        /// Waits for a shot in progress (from its trigger to its re-arm) to finish before it starts.
        /// Started between the trigger and PROCESSED, the club class write or a camera operation
        /// would take PROCESSED for itself, and the shot would never finish.
        var waitsForShot: Bool {
            switch self {
            case .configureAvr(let settings): settings.rearms
            case .cameraState, .restartCamera: true
            default: false
            }
        }
    }

    struct CameraFollowUp: Sendable {
        var config: MevoCamConfig
        var after: Duration
    }

    enum HandshakePhase: Sendable {
        case dsp(MevoDspSequencer)
        case avr(MevoAvrSequencer, MevoDspSync)
        case pi(MevoPiSequencer, MevoDspSync, MevoAvrSync)
    }

    enum ActiveOp: Sendable {
        case handshake(HandshakePhase)
        case disarm(MevoDisarmSequencer)
        case configureAvr(MevoAvrConfigSequencer)
        case configureCamera(MevoCameraConfigSequencer)
        case arm(MevoArmSequencer)
        case shot(MevoShotSequencer)
        case keepalive(MevoKeepaliveSequencer)
        case cameraState(MevoCameraStateSequencer)
        case restartCamera(MevoCameraRestartSequencer)
    }

    private var inbox: [(wire: [UInt8], received: Duration)] = []
    private var inboxHead = 0
    /// Frames to send, in order. The caller takes them after each poll.
    public var outbox: [MevoFrame] = []
    /// Every frame received and decoded, in order, for the caller to take (shot records, logs).
    public var received: [MevoEnvelope] = []

    private var queue: [QueuedOp] = []
    private var active: ActiveOp?
    private var opDeadline: Duration?

    private var keepaliveEnabled = false
    private var keepaliveQueued = false
    private var lastKeepalive: Duration?
    /// Time between keepalives once armed.
    public var keepaliveInterval: Duration
    /// Time limit of each operation.
    public var operationTimeout: Duration
    /// Time limit of a camera configuration.
    public var cameraTimeout: Duration

    /// The latest statuses received.
    public private(set) var status = MevoStatusSnapshot()
    /// What the handshake learned, once it has finished.
    public private(set) var device: MevoHandshake?
    /// The device is armed (by this client, or found armed by the handshake).
    public private(set) var isArmed = false
    private var shotInProgress = false
    private var triggerTime: Duration?
    private var earlyShot = MevoShotData()
    private var readyEvent: MevoClientEvent?
    /// A camera configuration waiting for its time (a Fusion preset after the warm-up).
    private var pendingCamera: (config: MevoCamConfig, at: Duration)?
    private let epoch: @Sendable () -> UInt32
    /// Unix seconds, with the fraction, at a time on the clock `poll(at:)` is given. When set, the
    /// handshake's time sync waits for the start of the next whole second on it and is sent then,
    /// so the device's clock starts within the link's latency of this one instead of up to a
    /// second behind (the device takes whole seconds). `poll(at:)` must then be called by
    /// ``timeSyncDue`` (``MevoConnection`` does). Nil: sent at once, with `epoch`, as ironsight does.
    public var timeSyncWallClock: (@Sendable (Duration) -> Double)?

    /// When the handshake's aligned time sync is waiting to be sent; nil otherwise.
    public var timeSyncDue: Duration? {
        if case .handshake(.avr(let seq, _)) = active { return seq.timeSyncDue }
        return nil
    }

    /// - Parameter epoch: Unix seconds for the handshake's time sync.
    public init(
        keepaliveInterval: Duration = MevoClient.defaultKeepaliveInterval,
        operationTimeout: Duration = MevoClient.defaultOperationTimeout,
        cameraTimeout: Duration = MevoClient.cameraSetupTimeout,
        epoch: @escaping @Sendable () -> UInt32 = { UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)) }
    ) {
        self.keepaliveInterval = keepaliveInterval
        self.operationTimeout = operationTimeout
        self.cameraTimeout = cameraTimeout
        self.epoch = epoch
    }

    // MARK: Input

    /// Queues one wire frame received at `received`.
    public mutating func receive(wire: [UInt8], at received: Duration) {
        inbox.append((wire, received))
    }

    /// Received frames are waiting for `poll(at:)`.
    public var hasInbound: Bool { inboxHead < inbox.count }

    // MARK: Operations

    /// The DSP, AVR and Pi sync that must come first. Reports `.handshake`.
    public mutating func handshake() { queue.append(.handshake) }

    /// Full AVR configuration. An armed device is disarmed first.
    public mutating func configure(_ settings: MevoSettings) { queue.append(.configureAvr(settings.avr)) }

    /// The detection mode alone (a mode change). An armed device is disarmed first.
    public mutating func configureMode(_ mode: UInt8) { queue.append(.configureAvr(.modeOnly(mode))) }

    /// The club class alone (param 0x16), as FS Golf writes it when the golfer picks another club:
    /// the config gate, the param and its commit, with no mode or radar cal. An armed device is
    /// disarmed first and armed again after; a shot in progress finishes first. Reports `.configured`
    /// (and `.armed` after a re-arm).
    public mutating func configureClubClass(_ clubClass: MevoClubClass) {
        queue.append(.configureAvr(.clubClass(clubClass)))
    }

    /// Camera configuration. An armed device is disarmed first.
    ///
    /// With `followUp` (a Fusion preset), that configuration is sent `after` the time this one is
    /// sent (ironsight's 15 s warm-up), at the first moment the client is idle and no shot is in
    /// progress, followed by an arm; it reports `cameraConfigured(fusion:)` or
    /// `cameraSetupUnfinished` like any camera configuration. It is not retried. Raw Fusion is sent as a
    /// camera restart (``restartCamera(_:)``): set up without one, the camera tracks no shot.
    public mutating func configureCamera(
        _ config: MevoCamConfig = .warmup, then followUp: MevoCamConfig? = nil,
        after: Duration = MevoCameraMode.warmup
    ) {
        queue.append(.configureCamera(config, followUp: followUp.map { CameraFollowUp(config: $0, after: after) }))
    }

    /// Camera state `state` to the Pi (0x81 `[01 NN]`), as FS Golf sends state 0 around its
    /// configurations and arms. What the states mean isn't known (``MevoCameraState``). Sent between
    /// shots and other operations, armed or not; the Pi's ack (0x95) or refusal (0x94) and its own
    /// camera state come back as ordinary messages, and an unanswered one is given up after 2 s. It
    /// reports no event.
    public mutating func sendCameraState(_ state: MevoCameraState) { queue.append(.cameraState(state.rawValue)) }

    /// Restarts the camera as FS Golf's cold start did when it brought back a camera that had stopped
    /// tracking shots: camera state 0 three times, a second apart, each acked; `config` (0x82) with its
    /// readback (0x83); camera state 3. An armed device is disarmed first and armed again after; a
    /// shot in progress finishes first. Reports `cameraConfigured(fusion:)`, or
    /// `cameraSetupUnfinished` when the Pi refuses a step or leaves one unanswered (a warning: the
    /// re-arm still runs). Then `.armed` after a re-arm.
    ///
    /// Raw Fusion needs it once after a standard setup (docs/protocol-notes.md, "The camera"). Whether it
    /// brings back a camera that stopped tracking rests on one observed recovery, and what the camera
    /// states mean isn't known.
    /// A camera configuration still waiting (the Fusion preset after the warm-up) still follows.
    public mutating func restartCamera(_ config: MevoCamConfig) { queue.append(.restartCamera(config)) }

    /// When a waiting camera configuration (the Fusion preset) is due; nil when none waits.
    public var pendingCameraDue: Duration? { pendingCamera?.at }

    /// Arms the device for a shot, retrying refusals until the operation timeout. Reports `.armed`.
    public mutating func arm() { queue.append(.arm) }

    /// Disarm (B0 `[01 00]`) and stop keepalives. Not in ironsight, which disarms only before a
    /// reconfiguration; `MevoConnection` disarms before it lets go of the device.
    public mutating func disarm() { queue.append(.disarm) }

    // MARK: Poll

    /// One step at `now` (a monotonic time that never goes back): timers, the next queued
    /// operation, then at most one received frame. Mirrors ironsight's `poll_at`.
    public mutating func poll(at now: Duration) throws(MevoClientError) -> MevoClientEvent? {
        if lastKeepalive == nil { lastKeepalive = now }

        // 0. An event produced without sending anything.
        if let event = readyEvent {
            readyEvent = nil
            return event
        }

        // 1. Operation deadline.
        if let deadline = opDeadline, now >= deadline {
            switch active {
            case .configureCamera, .restartCamera: return giveUpCamera()
            case .cameraState:
                active = nil
                opDeadline = nil
            case .keepalive:
                active = nil
                opDeadline = nil
                keepaliveQueued = false
                lastKeepalive = now
            default:
                throw .timeout
            }
        }

        // 2a. A waiting camera configuration that is due, when idle and between shots: the
        //     configuration (which disarms first) and an arm.
        if active == nil, queue.isEmpty, !shotInProgress, let waiting = pendingCamera, now >= waiting.at {
            pendingCamera = nil
            if waiting.config.rawCameraMode == 7 {
                // Raw Fusion over the running standard camera: stopped, configured and started. Only configured, the camera
                // says it runs, but its raw pictures can't be read and it tracks no shot. It arms an armed device itself.
                queue.append(.restartCamera(waiting.config, setup: true))
                if !isArmed { queue.append(.arm) }
            } else {
                queue.append(.configureCamera(waiting.config, followUp: nil))
                queue.append(.arm)
            }
        }

        // 2. Start the next queued operation when idle (unless it waits for a shot to end).
        if active == nil, let next = queue.first, !(next.waitsForShot && shotInProgress) {
            startOp(queue.removeFirst(), now)
            if let event = readyEvent {
                readyEvent = nil
                return event
            }
        }

        // 3. Handshake timers (optional DSP query, AVR calibration, AVR re-poll).
        if case .handshake(let phase) = active {
            switch phase {
            case .dsp(var seq):
                send(seq.checkTimers(now))
                active = .handshake(.dsp(seq))
                if seq.isComplete { return try advancePhase(now) }
            case .avr(var seq, let dsp):
                send(seq.checkTimers(now))
                active = .handshake(.avr(seq, dsp))
                if seq.isComplete { return try advancePhase(now) }
            case .pi:
                break
            }
        }

        // 3a. A refused arm, tried again when due.
        if case .arm(var seq) = active {
            send(seq.checkTimers(now))
            active = .arm(seq)
        }

        // 3a'. A camera restart's next camera state 0, when due.
        if case .restartCamera(var seq) = active {
            send(seq.checkTimers(now))
            active = .restartCamera(seq)
        }

        // 3b. Shot drain timeout.
        if case .shot(var seq) = active {
            send(seq.checkTimers(now))
            active = .shot(seq)
        }

        // 3c. Trigger watchdog: a TRIGGER whose PROCESSED never came ends the session.
        if shotInProgress, !isShotActive, let trigger = triggerTime, now - trigger >= Self.triggerTimeout {
            throw .timeout
        }

        // 4. Queue a keepalive when due (not between TRIGGER and PROCESSED).
        if keepaliveEnabled, !keepaliveQueued, !shotInProgress, let last = lastKeepalive,
            now - last >= keepaliveInterval
        {
            queue.append(.keepalive)
            keepaliveQueued = true
        }

        // 5. Take one received frame.
        guard inboxHead < inbox.count else { return nil }
        let next = inbox[inboxHead]
        inboxHead += 1
        if inboxHead > 256, inboxHead * 2 > inbox.count {
            inbox.removeFirst(inboxHead)
            inboxHead = 0
        }
        let env: MevoEnvelope
        do {
            env = try MevoEnvelope(wire: next.wire, received: next.received)
        } catch {
            throw .wire(error)
        }
        received.append(env)

        // 6. Status cache.
        switch (env.message, env.source) {
        case (.dspStatus(let s), .dsp): status.dsp = s
        case (.avrStatus(let s), .avr): status.avr = s
        case (.piStatus, .pi): status.piSeen = true
        default: break
        }

        // 7. Feed the active operation. A keepalive takes status replies only, and a camera state
        //    the Pi's answer to it, so shot frames that arrive while one is in flight still reach
        //    shot detection.
        if let current = active {
            var dominated = false
            if case .keepalive = current {
                switch (env.message, env.source) {
                case (.dspStatus, .dsp), (.avrStatus, .avr), (.piStatus, .pi): dominated = false
                default: dominated = true
                }
            }
            if case .cameraState = current { dominated = !MevoCameraStateSequencer.takes(env) }
            if !dominated {
                return try feedActive(env, now)
            }
        }

        // 9. Shot detection.
        if case .shotText(let text) = env.message {
            if text.isTrigger {
                shotInProgress = true
                triggerTime = now
                isArmed = false
                earlyShot = MevoShotData()
                return .trigger
            }
            if text.isProcessed {
                triggerTime = nil
                let (seq, actions) = MevoShotSequencer.start(with: earlyShot)
                earlyShot = MevoShotData()
                send(actions)
                keepaliveQueued = false
                active = .shot(seq)
                opDeadline = now + operationTimeout
                return nil
            }
        }

        // 10. Results before PROCESSED (where they normally arrive).
        if shotInProgress {
            switch env.message {
            case .flightResultV1(let r): return .shotDatum(.early(r))
            case .flightResult(let r):
                earlyShot.flight = r
                return .shotDatum(.flight(r))
            case .clubResult(let r):
                earlyShot.club = r
                return .shotDatum(.club(r))
            case .spinResult(let r):
                earlyShot.spin = r
                return .shotDatum(.spin(r))
            default:
                break
            }
        }

        // 11. Pass through.
        return .message(env)
    }

    private var isShotActive: Bool {
        if case .shot = active { true } else { false }
    }

    private mutating func send(_ actions: [MevoAction]) {
        outbox += actions.map { $0.command.frame(to: $0.to) }
    }

    private mutating func startOp(_ op: QueuedOp, _ now: Duration) {
        switch op {
        case .keepalive: opDeadline = now + Self.keepaliveTimeout
        case .configureCamera: opDeadline = now + cameraTimeout
        case .cameraState: opDeadline = now + MevoSeq.timeout
        case .restartCamera:
            opDeadline = now + cameraTimeout + MevoSeq.cameraRestartInterval * (MevoCameraRestartSequencer.stops - 1)
        default: opDeadline = now + operationTimeout
        }
        switch op {
        case .handshake:
            let (seq, actions) = MevoDspSequencer.start()
            send(actions)
            active = .handshake(.dsp(seq))
        case .configureAvr(let settings):
            if isArmed {
                queue.insert(op, at: 0)
                if settings.rearms { queue.insert(.arm, at: 1) }
                startDisarm()
            } else {
                let (seq, actions) = MevoAvrConfigSequencer.start(settings)
                send(actions)
                active = .configureAvr(seq)
            }
        case .configureCamera(let config, let followUp):
            if isArmed {
                queue.insert(op, at: 0)
                startDisarm()
            } else {
                if let followUp { pendingCamera = (followUp.config, now + followUp.after) }
                let (seq, actions) = MevoCameraConfigSequencer.start(config)
                send(actions)
                active = .configureCamera(seq)
            }
        case .arm:
            let (seq, actions) = MevoArmSequencer.start()
            send(actions)
            active = .arm(seq)
        case .disarm:
            startDisarm()
        case .keepalive:
            let (seq, actions) = MevoKeepaliveSequencer.start()
            send(actions)
            active = .keepalive(seq)
        case .cameraState(let state):
            let (seq, actions) = MevoCameraStateSequencer.start(state)
            send(actions)
            active = .cameraState(seq)
        case .restartCamera(let config, let setup):
            if isArmed {
                queue.insert(op, at: 0)
                queue.insert(.arm, at: 1)
                startDisarm()
            } else {
                let (seq, actions) = MevoCameraRestartSequencer.start(config, at: now, carryOnPastRefusedStop: setup)
                send(actions)
                active = .restartCamera(seq)
            }
        }
    }

    private mutating func startDisarm() {
        let (seq, actions) = MevoDisarmSequencer.start()
        send(actions)
        active = .disarm(seq)
    }

    private mutating func giveUpCamera() -> MevoClientEvent? {
        let event: MevoClientEvent
        switch active {
        case .configureCamera(let seq):
            event = .cameraSetupUnfinished(step: seq.stepName, fusion: seq.fusion, refused: seq.refusal != nil)
        case .restartCamera(let seq):
            event = .cameraSetupUnfinished(step: seq.stepName, fusion: seq.fusion, refused: seq.refusal != nil)
        default:
            return nil
        }
        active = nil
        opDeadline = nil
        return event
    }

    private mutating func feedActive(_ env: MevoEnvelope, _ now: Duration) throws(MevoClientError) -> MevoClientEvent? {
        guard let current = active else { return nil }
        switch current {
        case .handshake(let phase):
            var complete = false
            switch phase {
            case .dsp(var seq):
                send(seq.feed(env, now))
                complete = seq.isComplete
                active = .handshake(.dsp(seq))
            case .avr(var seq, let dsp):
                send(seq.feed(env, now))
                complete = seq.isComplete
                active = .handshake(.avr(seq, dsp))
            case .pi(var seq, let dsp, let avr):
                send(seq.feed(env, now))
                complete = seq.isComplete
                active = .handshake(.pi(seq, dsp, avr))
            }
            return complete ? try advancePhase(now) : nil
        case .disarm(var seq):
            send(seq.feed(env, now))
            active = .disarm(seq)
            return seq.isComplete ? finishOp(now) : nil
        case .configureAvr(var seq):
            send(seq.feed(env, now))
            active = .configureAvr(seq)
            return seq.isComplete ? finishOp(now) : nil
        case .configureCamera(var seq):
            send(seq.feed(env, now))
            active = .configureCamera(seq)
            if seq.isComplete { return finishOp(now) }
            return seq.isRefused ? giveUpCamera() : nil
        case .arm(var seq):
            send(seq.feed(env, now))
            active = .arm(seq)
            return seq.isComplete ? finishOp(now) : nil
        case .shot(var seq):
            send(seq.feed(env, now))
            let pending = seq.pending
            seq.pending = nil
            active = .shot(seq)
            if seq.isComplete { return finishOp(now) }
            return pending.map { .shotDatum($0) }
        case .keepalive(var seq):
            send(seq.feed(env, now))
            active = .keepalive(seq)
            return seq.isComplete ? finishOp(now) : nil
        case .cameraState(var seq):
            send(seq.feed(env, now))
            active = .cameraState(seq)
            return seq.isComplete ? finishOp(now) : nil
        case .restartCamera(var seq):
            send(seq.feed(env, now))
            active = .restartCamera(seq)
            if seq.isComplete { return finishOp(now) }
            return seq.isRefused ? giveUpCamera() : nil
        }
    }

    private mutating func advancePhase(_ now: Duration) throws(MevoClientError) -> MevoClientEvent? {
        guard case .handshake(let phase) = active else { return nil }
        switch phase {
        case .dsp(let seq):
            guard let dsp = seq.result else { return nil }
            if dsp.devInfo.isXi { throw .unsupportedDevice }
            let (avr, actions) = MevoAvrSequencer.start(epoch: epoch, wallClock: timeSyncWallClock)
            send(actions)
            opDeadline = now + operationTimeout
            active = .handshake(.avr(avr, dsp))
            return nil
        case .avr(let seq, let dsp):
            guard let avr = seq.result else { return nil }
            let (pi, actions) = MevoPiSequencer.start()
            send(actions)
            opDeadline = now + operationTimeout
            active = .handshake(.pi(pi, dsp, avr))
            return nil
        case .pi(let seq, let dsp, let avr):
            guard let pi = seq.result else { return nil }
            let outcome = MevoHandshake(dsp: dsp, avr: avr, pi: pi)
            // A Mevo armed by an earlier session (DSP state 6): the next configuration disarms it
            // first. (`MevoConnection` does not configure a device it finds armed unless told to.)
            if outcome.wasArmed { isArmed = true }
            device = outcome
            active = nil
            opDeadline = nil
            return .handshake(outcome)
        }
    }

    private mutating func finishOp(_ now: Duration) -> MevoClientEvent? {
        guard let current = active else { return nil }
        active = nil
        opDeadline = nil
        switch current {
        case .disarm:
            isArmed = false
            keepaliveEnabled = false
            return .disarmed
        case .configureAvr:
            return .configured
        case .configureCamera(let seq):
            return .cameraConfigured(fusion: seq.fusion)
        case .restartCamera(let seq):
            return .cameraConfigured(fusion: seq.fusion)
        case .cameraState:
            return nil
        case .arm:
            isArmed = true
            keepaliveEnabled = true
            lastKeepalive = now
            return .armed
        case .shot(let seq):
            isArmed = true
            shotInProgress = false
            triggerTime = nil
            lastKeepalive = now
            return .shotComplete(seq.data)
        case .keepalive:
            keepaliveQueued = false
            lastKeepalive = now
            if !queue.isEmpty { startOp(queue.removeFirst(), now) }
            return .keepalive(status)
        case .handshake:
            return nil
        }
    }
}

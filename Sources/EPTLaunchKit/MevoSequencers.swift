// EPT LaunchKit: a Swift port of ironsight's Mevo+ client (https://github.com/divotmaker/ironsight,
// commit e03bca49). ironsight is (c) 2026 Eric Thill, MIT OR Apache-2.0; see NOTICE and
// THIRD-PARTY-ironsight.txt. Ported from src/seq.rs, Mevo paths only (the Xi's are not ported).
//
// Each sequence is a value-type state machine: `feed` takes a received envelope and the time it is
// handled and returns the commands to send; `checkTimers(now)` runs the timed steps due. None reads
// a clock. There is no per-exchange retry: ironsight has none (the client's operation timeout is
// the only limit), and resending a command during the device's slow post-configure window is the
// likeliest way to upset it.

import Foundation

typealias MevoAction = (command: MevoCommand, to: MevoBus)

enum MevoSeq {
    /// How long the DSP query (0xC8), the AVR's optional calibration steps and a camera state sent on
    /// its own (0x81) may go unanswered.
    static let timeout: Duration = .seconds(2)
    /// How long before a status poll the AVR refused (0x94, a starting AVR) is sent again.
    static let statusRepollInterval: Duration = .seconds(1)
    /// How long after a refused arm (0x94 `[02 30 30]`) the arm is tried again. The Mevo+ refuses
    /// the arm while it is still settling (after a configuration or a camera change); trying again
    /// at once made about 100 refusals in a few seconds on a Mevo+ (AVR 0.39).
    static let armRetryInterval: Duration = .milliseconds(500)
    /// How long the post-shot drain waits for IDLE after a D4 that arrived during the drain.
    static let drainTimeout: Duration = .seconds(3)
    /// The time between the camera states 0 of a camera restart, from one sent to the next: FS
    /// Golf's cold start sent them about a second apart.
    static let cameraRestartInterval: Duration = .seconds(1)

    static func keepalivePolls() -> [MevoAction] {
        [(.statusPoll(pi: false), .dsp), (.statusPoll(pi: false), .avr), (.statusPoll(pi: true), .pi)]
    }

    /// Messages every sequencer skips: another bus, texts, debug, camera state, refusals, unknowns.
    static func shouldSkip(_ env: MevoEnvelope, expecting bus: MevoBus) -> Bool {
        if env.source != bus { return true }
        switch env.message {
        case .text, .dspDebug, .camState, .configNack, .unknown: return true
        default: return false
        }
    }

    static func shouldSkipWithModeAck(_ env: MevoEnvelope, expecting bus: MevoBus) -> Bool {
        if shouldSkip(env, expecting: bus) { return true }
        if case .modeAck = env.message { return true }
        return false
    }

    /// Before a calibration reply: also lets nothing but the reply through (acks are expected).
    static func shouldSkipForCal(_ env: MevoEnvelope, expecting bus: MevoBus) -> Bool {
        if env.source != bus { return true }
        switch env.message {
        case .text, .dspDebug, .configAck, .configNack, .unknown: return true
        default: return false
        }
    }
}

// MARK: - Phase 1: DSP sync

/// What the DSP sync learned.
public struct MevoDspSync: Equatable, Sendable {
    /// The DSP's status at connect (armed or not).
    public var status: MevoDspStatus
    /// 0x80 Mevo+, 0xC0 Gen2; nil when the DSP query went unanswered or was refused.
    public var dspType: UInt8?
    public var devInfo: MevoDevInfo
}

/// StatusPoll → DSP query (optional: a refusal or 2 s of silence moves on) → device info →
/// product info ×3 (sub 0x00, 0x08, 0x09) → config query.
struct MevoDspSequencer {
    enum Step {
        case waitStatus, waitDspQuery, waitDevInfo, waitProdInfo0, waitProdInfo1, waitProdInfo2, waitConfig, done
    }

    private(set) var step = Step.waitStatus
    private var status: MevoDspStatus?
    private var dspType: UInt8?
    private var devInfo: MevoDevInfo?
    private var deadline: Duration?

    static func start() -> (MevoDspSequencer, [MevoAction]) {
        (MevoDspSequencer(), [(.statusPoll(pi: false), .dsp)])
    }

    var isComplete: Bool { step == .done }

    var result: MevoDspSync? {
        guard let status, let devInfo else { return nil }
        return MevoDspSync(status: status, dspType: dspType, devInfo: devInfo)
    }

    mutating func checkTimers(_ now: Duration) -> [MevoAction] {
        guard let deadline, now >= deadline, step == .waitDspQuery else { return [] }
        return skipDspQuery()
    }

    private mutating func skipDspQuery() -> [MevoAction] {
        guard step == .waitDspQuery else { return [] }
        deadline = nil
        step = .waitDevInfo
        return [(.devInfo, .dsp)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if step == .waitDspQuery, env.source == .dsp, case .configNack(let nack) = env.message,
            nack.command == MevoType.dspQuery & 0x7F
        {
            return skipDspQuery()
        }
        if MevoSeq.shouldSkipWithModeAck(env, expecting: .dsp) { return [] }
        switch (step, env.message) {
        case (.waitStatus, .dspStatus(let s)):
            status = s
            step = .waitDspQuery
            deadline = now + MevoSeq.timeout
            return [(.dspQuery, .dsp)]
        case (.waitDspQuery, .dspQueryResponse(let type)):
            dspType = type
            deadline = nil
            step = .waitDevInfo
            return [(.devInfo, .dsp)]
        case (.waitDevInfo, .devInfo(let info)):
            devInfo = info
            step = .waitProdInfo0
            return [(.prodInfo(0x00), .dsp)]
        case (.waitProdInfo0, .prodInfo):
            step = .waitProdInfo1
            return [(.prodInfo(0x08), .dsp)]
        case (.waitProdInfo1, .prodInfo):
            step = .waitProdInfo2
            return [(.prodInfo(0x09), .dsp)]
        case (.waitProdInfo2, .prodInfo):
            step = .waitConfig
            return [(.configQuery, .dsp)]
        case (.waitConfig, .configResponse):
            step = .done
            return []
        default:
            return []
        }
    }
}

// MARK: - Phase 2: AVR sync

/// What the AVR sync learned.
public struct MevoAvrSync: Equatable, Sendable {
    /// The AVR's status at connect (temperature, tilt, roll).
    public var status: MevoAvrStatus
    public var devInfo: MevoDevInfo
    /// 1 Mevo+, 2 Gen2.
    public var configVersion: UInt8?
}

/// StatusPoll ×2 → device info ×2 → param reads 0x0C, 0x0D → config query → factory cal (0xD2,
/// optional) → IF cal (0xD0, optional) → AVR config query (0x23) → param read 0x64 → time sync.
/// A refused status poll (0x94 `[02 30 2A]`) is sent again a second later, once per refusal.
///
/// The device takes the time sync in whole seconds. Sent at once (ironsight's way), its clock
/// starts up to a second behind; with `wallClock`, the sync waits for the next whole second on that
/// clock and sends it then, so the device's clock starts within the link's latency of the caller's.
struct MevoAvrSequencer {
    enum Step: Equatable {
        case waitStatus1, waitStatus2, waitDevInfo1, waitDevInfo2, waitParam0C, waitParam0D, waitConfig
        case waitFactoryCal, waitIfCal, waitAvrConfig, waitParam64, waitSecond, waitTimeSync, done
    }

    private(set) var step = Step.waitStatus1
    private var status: MevoAvrStatus?
    private var devInfo: MevoDevInfo?
    private var configVersion: UInt8?
    private var calDeadline: Duration?
    private var repollAt: Duration?
    /// Unix seconds for the time sync (whole seconds, as the device takes it).
    private let epoch: @Sendable () -> UInt32
    /// Unix seconds, with the fraction, at a time on the caller's clock: when set, the time sync is
    /// sent at the start of the next whole second.
    private let wallClock: (@Sendable (Duration) -> Double)?
    /// When the aligned time sync is due, and the second it carries.
    private(set) var timeSyncDue: Duration?
    private var timeSyncSecond: UInt32 = 0

    static func start(
        epoch: @escaping @Sendable () -> UInt32, wallClock: (@Sendable (Duration) -> Double)? = nil
    ) -> (MevoAvrSequencer, [MevoAction]) {
        (MevoAvrSequencer(epoch: epoch, wallClock: wallClock), [(.statusPoll(pi: false), .avr)])
    }

    private init(epoch: @escaping @Sendable () -> UInt32, wallClock: (@Sendable (Duration) -> Double)?) {
        self.epoch = epoch
        self.wallClock = wallClock
    }

    var isComplete: Bool { step == .done }

    var result: MevoAvrSync? {
        guard let status, let devInfo else { return nil }
        return MevoAvrSync(status: status, devInfo: devInfo, configVersion: configVersion)
    }

    mutating func checkTimers(_ now: Duration) -> [MevoAction] {
        if step == .waitSecond, let due = timeSyncDue, now >= due {
            timeSyncDue = nil
            step = .waitTimeSync
            return [(.timeSync(epoch: timeSyncSecond), .avr)]
        }
        if let at = repollAt, now >= at {
            repollAt = nil
            return [(.statusPoll(pi: false), .avr)]
        }
        if let deadline = calDeadline, now >= deadline {
            calDeadline = nil
            switch step {
            case .waitFactoryCal:
                step = .waitIfCal
                calDeadline = now + MevoSeq.timeout
                return [(.calParam, .avr)]
            case .waitIfCal:
                step = .waitAvrConfig
                return [(.avrConfigQuery, .avr)]
            default:
                return []
            }
        }
        return []
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if step == .waitStatus1 || step == .waitStatus2, env.source == .avr, case .configNack(let nack) = env.message,
            nack.command == MevoType.status & 0x7F
        {
            if repollAt == nil { repollAt = now + MevoSeq.statusRepollInterval }
            return []
        }
        if step == .waitFactoryCal || step == .waitIfCal {
            if MevoSeq.shouldSkipForCal(env, expecting: .avr) { return [] }
        } else if MevoSeq.shouldSkipWithModeAck(env, expecting: .avr) {
            return []
        }
        switch (step, env.message) {
        case (.waitStatus1, .avrStatus(let s)):
            status = s
            repollAt = nil
            step = .waitStatus2
            return [(.statusPoll(pi: false), .avr)]
        case (.waitStatus2, .avrStatus(let s)):
            status = s
            repollAt = nil
            step = .waitDevInfo1
            return [(.devInfo, .avr)]
        case (.waitDevInfo1, .devInfo(let info)):
            devInfo = info
            step = .waitDevInfo2
            return [(.devInfo, .avr)]
        case (.waitDevInfo2, .devInfo(let info)):
            devInfo = info
            step = .waitParam0C
            return [(.paramRead(0x0C), .avr)]
        case (.waitParam0C, .paramValue):
            step = .waitParam0D
            return [(.paramRead(0x0D), .avr)]
        case (.waitParam0D, .paramValue):
            step = .waitConfig
            return [(.configQuery, .avr)]
        case (.waitConfig, .configResponse):
            calDeadline = now + MevoSeq.timeout
            step = .waitFactoryCal
            return [(.calDataFactory, .avr)]
        case (.waitFactoryCal, .calDataResponse):
            step = .waitIfCal
            calDeadline = now + MevoSeq.timeout
            return [(.calParam, .avr)]
        case (.waitIfCal, .calParamResponse):
            calDeadline = nil
            step = .waitAvrConfig
            return [(.avrConfigQuery, .avr)]
        case (.waitAvrConfig, .avrConfigResponse(let version)):
            configVersion = version
            step = .waitParam64
            return [(.paramRead(0x64), .avr)]
        case (.waitParam64, .paramValue):
            if let wallClock {
                let wall = wallClock(now)
                let next = wall.rounded(.down) + 1
                timeSyncSecond = UInt32(truncatingIfNeeded: Int64(next))
                timeSyncDue = now + .nanoseconds(Int64(((next - wall) * 1e9).rounded(.up)))
                step = .waitSecond
                return []
            }
            step = .waitTimeSync
            return [(.timeSync(epoch: epoch()), .avr)]
        case (.waitTimeSync, .timeSync):
            step = .done
            return []
        default:
            return []
        }
    }
}

// MARK: - Phase 3: PI sync

/// What the PI sync learned. The Wi-Fi name and password it must request are not kept.
public struct MevoPiSync: Equatable, Sendable {
    public var devInfo: MevoDevInfo
}

/// StatusPoll → device info → param read 0x0A → camera config request ×2 → network config ×2
/// (SSID, password; required by the sequence, never decoded) → param reads 01 07 08 09 06 0B 03 04 05.
struct MevoPiSequencer {
    enum Step: Equatable {
        case waitStatus, waitDevInfo, waitParam0A, waitCamConfig1, waitCamConfig2, waitNetConfig, waitNetConfigPassword
        case waitParams(Int)
        case done
    }

    static let paramIDs: [UInt8] = [0x01, 0x07, 0x08, 0x09, 0x06, 0x0B, 0x03, 0x04, 0x05]

    private(set) var step = Step.waitStatus
    private var devInfo: MevoDevInfo?

    static func start() -> (MevoPiSequencer, [MevoAction]) {
        (MevoPiSequencer(), [(.statusPoll(pi: true), .pi)])
    }

    var isComplete: Bool { step == .done }
    var result: MevoPiSync? { devInfo.map(MevoPiSync.init) }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if MevoSeq.shouldSkipWithModeAck(env, expecting: .pi) { return [] }
        switch (step, env.message) {
        case (.waitStatus, .piStatus):
            step = .waitDevInfo
            return [(.devInfo, .pi)]
        case (.waitDevInfo, .devInfo(let info)):
            devInfo = info
            step = .waitParam0A
            return [(.paramRead(0x0A), .pi)]
        case (.waitParam0A, .paramValue):
            step = .waitCamConfig1
            return [(.camConfigRequest, .pi)]
        case (.waitCamConfig1, .camConfig):
            step = .waitCamConfig2
            return [(.camConfigRequest, .pi)]
        case (.waitCamConfig2, .camConfig):
            step = .waitNetConfig
            return [(.netConfig(password: false), .pi)]
        case (.waitNetConfig, .netConfig):
            step = .waitNetConfigPassword
            return [(.netConfig(password: true), .pi)]
        case (.waitNetConfigPassword, .netConfig):
            step = .waitParams(0)
            return [(.paramRead(Self.paramIDs[0]), .pi)]
        case (.waitParams(let index), .paramValue):
            let next = index + 1
            if next >= Self.paramIDs.count {
                step = .done
                return []
            }
            step = .waitParams(next)
            return [(.paramRead(Self.paramIDs[next]), .pi)]
        default:
            return []
        }
    }
}

// MARK: - Phase 4: AVR configuration

/// A Mevo+ configuration: detection mode, ball type, minimum track fraction, tee height and radar
/// calibration. The defaults (limited flight, standard ball, 2438 mm range, 25 mm surface) are
/// ones that worked on a Mevo+ on AVR firmware 0.39.
public struct MevoSettings: Equatable, Sendable, Codable {
    /// Detection mode (`MevoMode`).
    public var mode: UInt8
    /// Param 0x06: 0 standard ball, 1 RCT.
    public var ballType: UInt8
    /// Param 0x0F, written as a fraction (1.0 = 100 %).
    public var trackFraction: Double
    /// Param 0x26, tee height in metres.
    public var teeHeightM: Double
    /// Radar calibration: distance to the ball and surface height.
    public var radarCal: MevoRadarCal
    /// The camera mode: standard, or a Fusion mode applied after the warm-up.
    public var camera: MevoCameraMode
    /// Further INT24 AVR params, by id, written after the usual three on every configuration: for
    /// experiments. Undocumented params can change how the device behaves, and it may keep them after
    /// a power cycle; an empty map (the default) writes nothing extra.
    public var extraParams: [UInt8: Int32] = [:]
    /// The kind of club in the golfer's hands (param 0x16), written after the usual three params and
    /// before ``extraParams`` when set. FS Golf always writes it; nil (the default) writes nothing,
    /// as ironsight does.
    public var clubClass: MevoClubClass?

    /// Settings; the defaults are limited flight with a standard ball, the ball 2438 mm (8 ft) away,
    /// on the same flat surface as the device (hitting surface height 0).
    public init(
        mode: UInt8 = MevoMode.limitedFlight, ballType: UInt8 = 0, trackFraction: Double = 1.0,
        teeHeightM: Double = 0.0381, radarCal: MevoRadarCal = MevoRadarCal(rangeMM: 2438, heightMM: 0),
        camera: MevoCameraMode = .standard
    ) {
        self.mode = mode
        self.ballType = ballType
        self.trackFraction = trackFraction
        self.teeHeightM = teeHeightM
        self.radarCal = radarCal
        self.camera = camera
    }

    public init(from decoder: any Decoder) throws {
        // The camera mode came later: settings without it are standard.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(UInt8.self, forKey: .mode)
        ballType = try c.decode(UInt8.self, forKey: .ballType)
        trackFraction = try c.decode(Double.self, forKey: .trackFraction)
        teeHeightM = try c.decode(Double.self, forKey: .teeHeightM)
        radarCal = try c.decode(MevoRadarCal.self, forKey: .radarCal)
        camera = (try? c.decodeIfPresent(MevoCameraMode.self, forKey: .camera)) ?? .standard
        extraParams = (try? c.decodeIfPresent([UInt8: Int32].self, forKey: .extraParams)) ?? [:]
        clubClass = try? c.decodeIfPresent(MevoClubClass.self, forKey: .clubClass)
    }

    var avr: MevoAvrSettings {
        let clubClass = clubClass.map { [(MevoClubClass.paramID, MevoParamData.int24($0.rawValue))] } ?? []
        return MevoAvrSettings(
            mode: mode,
            params: [(0x06, .int24(Int32(ballType))), (0x0F, .float40(trackFraction)), (0x26, .float40(teeHeightM))]
                + clubClass + extraParams.sorted { $0.key < $1.key }.map { ($0.key, .int24($0.value)) },
            radarCal: radarCal)
    }
}

/// What the AVR configuration sends: params, the mode (unless it is a params-only write) and (for a
/// full configuration) the radar cal.
struct MevoAvrSettings: Sendable {
    var mode: UInt8?
    var params: [(id: UInt8, value: MevoParamData)]
    var radarCal: MevoRadarCal?
    /// When it has to disarm the device first, it arms it again after.
    var rearms = false

    /// The mode alone, for a mode change: the device re-arms sooner after it than after a full set.
    static func modeOnly(_ mode: UInt8) -> MevoAvrSettings { MevoAvrSettings(mode: mode, params: [], radarCal: nil) }

    /// The club class alone, as FS Golf writes it when the golfer picks another club: no mode, no
    /// radar cal, and an armed device armed again after.
    static func clubClass(_ clubClass: MevoClubClass) -> MevoAvrSettings {
        MevoAvrSettings(
            mode: nil, params: [(MevoClubClass.paramID, .int24(clubClass.rawValue))], radarCal: nil, rearms: true)
    }
}

/// B0 `[01 00]` gate → each param write then B0 `[01 00]` → mode set, echo, B0 → radar cal, echo, B0.
/// A params-only write (no mode) ends after the last param's commit.
struct MevoAvrConfigSequencer {
    enum Step: Equatable {
        case waitGateAck
        case waitParamAck(Int)
        case waitParamCommit(Int)
        case waitModeEcho, waitModeCommit, waitRadarEcho, waitRadarCommit, done
    }

    private(set) var step = Step.waitGateAck
    private let settings: MevoAvrSettings

    static func start(_ settings: MevoAvrSettings) -> (MevoAvrConfigSequencer, [MevoAction]) {
        (MevoAvrConfigSequencer(settings: settings), [(.avrConfig(arm: false), .avr)])
    }

    private init(settings: MevoAvrSettings) {
        self.settings = settings
    }

    var isComplete: Bool { step == .done }

    private func param(_ i: Int) -> MevoAction {
        (.paramValue(id: settings.params[i].id, settings.params[i].value), .avr)
    }

    /// After the params: the mode set, or the end of a params-only write.
    private mutating func afterParams() -> [MevoAction] {
        guard let mode = settings.mode else {
            step = .done
            return []
        }
        step = .waitModeEcho
        return [(.modeSet(mode), .avr)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if MevoSeq.shouldSkipWithModeAck(env, expecting: .avr) { return [] }
        let commit: MevoAction = (.avrConfig(arm: false), .avr)
        switch (step, env.message) {
        case (.waitGateAck, .configAck):
            if settings.params.isEmpty { return afterParams() }
            step = .waitParamAck(0)
            return [param(0)]
        case (.waitParamAck(let i), .configAck):
            step = .waitParamCommit(i)
            return [commit]
        case (.waitParamCommit(let i), .configAck):
            if i + 1 < settings.params.count {
                step = .waitParamAck(i + 1)
                return [param(i + 1)]
            }
            return afterParams()
        case (.waitModeEcho, .modeSet):
            step = .waitModeCommit
            return [commit]
        case (.waitModeCommit, .configAck):
            if let cal = settings.radarCal {
                step = .waitRadarEcho
                return [(.radarCal(cal), .avr)]
            }
            step = .done
            return []
        case (.waitRadarEcho, .radarCal):
            step = .waitRadarCommit
            return [commit]
        case (.waitRadarCommit, .configAck):
            step = .done
            return []
        default:
            return []
        }
    }
}

// MARK: - Phase 5: camera

/// Camera config → ack → readback (0x83) → camera start (0x81 `[01 01]`) → ack → PI param 0x02 = 10
/// → ack. A 0x94 refusing the step's command stops it there; a step with no reply waits for the
/// caller's camera timeout. Either way it is a warning: the session goes on. The camera restart
/// starts it with camera state 3 and no PI param, as FS Golf's cold start sent them.
struct MevoCameraConfigSequencer {
    enum Step { case waitConfigAck, waitReadback, waitStartAck, waitParamAck, done }

    private(set) var step = Step.waitConfigAck
    private var sentType: UInt8
    let config: MevoCamConfig
    /// The camera state sent after the readback.
    private var cameraState: UInt8 = 0x01
    /// PI param 0x02's value, written after the camera state; nil writes nothing.
    private var piParam: Int32? = 10
    var fusion: Bool { config.isFusion }
    private(set) var isRefused = false
    private(set) var refusal: MevoEnvelope?

    static func start(
        _ config: MevoCamConfig, cameraState: UInt8 = 0x01, piParam: Int32? = 10
    ) -> (MevoCameraConfigSequencer, [MevoAction]) {
        var seq = MevoCameraConfigSequencer(sentType: MevoType.camConfig & 0x7F, config: config)
        seq.cameraState = cameraState
        seq.piParam = piParam
        return (seq, [(.camConfig(config), .pi)])
    }

    var isComplete: Bool { if case .done = step { true } else { false } }

    var stepName: String {
        switch step {
        case .waitConfigAck: "camera config ack"
        case .waitReadback: "camera config readback"
        case .waitStartAck: cameraState == 0x01 ? "camera start ack" : "camera state \(cameraState) ack"
        case .waitParamAck: "camera parameter ack"
        case .done: "done"
        }
    }

    private mutating func send(_ next: Step, _ command: MevoCommand) -> [MevoAction] {
        step = next
        sentType = command.type & 0x7F
        return [(command, .pi)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if case .configNack(let nack) = env.message, env.source == .pi, nack.command == sentType, !isRefused,
            !isComplete
        {
            refusal = env
            isRefused = true
            return []
        }
        if isRefused || MevoSeq.shouldSkipWithModeAck(env, expecting: .pi) { return [] }
        switch (step, env.message) {
        case (.waitConfigAck, .configAck): return send(.waitReadback, .camConfigRequest)
        case (.waitReadback, .camConfig): return send(.waitStartAck, .camState(cameraState))
        case (.waitStartAck, .configAck):
            guard let piParam else {
                step = .done
                return []
            }
            return send(.waitParamAck, .paramValue(id: 0x02, .int24(piParam)))
        case (.waitParamAck, .configAck):
            step = .done
            return []
        default:
            return []
        }
    }
}

/// One camera state (0x81 `[01 NN]`) to the PI, complete on its ack. It takes only the PI's ack or
/// refusal of 0x81, so a shot that starts meanwhile still reaches shot detection, and it reports
/// nothing: a refusal or no answer just ends it (the reply is on the received messages).
struct MevoCameraStateSequencer {
    private(set) var isComplete = false

    static func start(_ state: UInt8) -> (MevoCameraStateSequencer, [MevoAction]) {
        (MevoCameraStateSequencer(), [(.camState(state), .pi)])
    }

    /// The envelope is the PI's ack or refusal of a camera state: the only replies this takes.
    static func takes(_ env: MevoEnvelope) -> Bool {
        guard env.source == .pi else { return false }
        switch env.message {
        case .configAck(let ack), .configNack(let ack): return ack.command == MevoType.camState & 0x7F
        default: return false
        }
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if Self.takes(env) { isComplete = true }
        return []
    }
}

/// FS Golf's cold start of the camera, as it was seen to bring back a camera that had stopped
/// tracking: camera state 0 (0x81 `[01 00]`) three times, `MevoSeq.cameraRestartInterval` apart and
/// each acked, then the camera configuration as `MevoCameraConfigSequencer` sends it with camera
/// state 3 after the readback and no PI param. A 0x94 refusing a step stops it there; a step with no
/// reply waits for the caller's deadline.
struct MevoCameraRestartSequencer {
    enum Step: Equatable {
        /// Camera state 0 number `n` (from 0) sent, waiting for its ack.
        case waitStopAck(Int)
        /// Waiting to send camera state 0 number `n`.
        case waitStop(Int)
        case configure
    }

    static let stops = 3

    private(set) var step = Step.waitStopAck(0)
    let config: MevoCamConfig
    private var lastStop: Duration
    private var camera: MevoCameraConfigSequencer?
    private var stopRefusal: MevoEnvelope?
    /// A refused camera state 0 goes straight on to the configuration instead of ending the restart: the
    /// configuration after the warm-up, which the camera would otherwise never get.
    private var carryOnPastRefusedStop = false

    static func start(
        _ config: MevoCamConfig, at now: Duration, carryOnPastRefusedStop: Bool = false
    ) -> (MevoCameraRestartSequencer, [MevoAction]) {
        var seq = MevoCameraRestartSequencer(config: config, lastStop: now)
        seq.carryOnPastRefusedStop = carryOnPastRefusedStop
        return (seq, [(.camState(0x00), .pi)])
    }

    var fusion: Bool { config.isFusion }
    var isComplete: Bool { camera?.isComplete ?? false }
    var isRefused: Bool { stopRefusal != nil || camera?.isRefused == true }
    var refusal: MevoEnvelope? { stopRefusal ?? camera?.refusal }

    var stepName: String {
        switch step {
        case .waitStopAck(let n): "camera state 0 ack (\(n + 1) of \(Self.stops))"
        case .waitStop(let n): "camera state 0 (\(n + 1) of \(Self.stops))"
        case .configure: camera?.stepName ?? "camera config ack"
        }
    }

    mutating func checkTimers(_ now: Duration) -> [MevoAction] {
        guard case .waitStop(let n) = step, now >= lastStop + MevoSeq.cameraRestartInterval else { return [] }
        return stop(n, now)
    }

    private mutating func stop(_ n: Int, _ now: Duration) -> [MevoAction] {
        step = .waitStopAck(n)
        lastStop = now
        return [(.camState(0x00), .pi)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        if isRefused { return [] }
        if case .configure = step {
            guard var seq = camera else { return [] }
            let actions = seq.feed(env, now)
            camera = seq
            return actions
        }
        guard case .waitStopAck(let n) = step, MevoCameraStateSequencer.takes(env) else { return [] }
        if case .configNack = env.message, !carryOnPastRefusedStop {
            stopRefusal = env
            return []
        }
        if case .configAck = env.message, n + 1 < Self.stops {
            step = .waitStop(n + 1)
            return checkTimers(now)
        }
        step = .configure
        let (seq, actions) = MevoCameraConfigSequencer.start(config, cameraState: 0x03, piParam: nil)
        camera = seq
        return actions
    }
}

// MARK: - Disarm

/// B0 `[01 00]` → ack → mode reset (0xB1) or "ARMED CANCELLED" → "System State" text (or 0xB1).
struct MevoDisarmSequencer {
    enum Step { case waitAck, waitModeReset, waitStateIdle, done }

    private(set) var step = Step.waitAck

    static func start() -> (MevoDisarmSequencer, [MevoAction]) {
        (MevoDisarmSequencer(), [(.avrConfig(arm: false), .avr)])
    }

    var isComplete: Bool { step == .done }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        switch step {
        case .waitAck:
            guard env.source == .avr else { return [] }
            switch env.message {
            case .text, .dspDebug, .camState, .unknown: return []
            case .configAck: step = .waitModeReset
            default: break
            }
        case .waitModeReset:
            if case .modeAck = env.message { step = .waitStateIdle }
            if case .text(let text) = env.message, text.contains("ARMED CANCELLED") { step = .waitStateIdle }
        case .waitStateIdle:
            if case .text(let text) = env.message, text.contains("System State") { step = .done }
            if case .modeAck = env.message { step = .done }
        case .done:
            break
        }
        return []
    }
}

// MARK: - Phase 6: arm

/// DSP status poll → AVR status poll (the device needs it before it takes the arm) → B0 `[01 01]`
/// → ack → PI status poll, then both the PI status and an "ARMED" text, in either order (firmware
/// BM17.04 sends the text first). A 0x94 restarts from the DSP poll `MevoSeq.armRetryInterval`
/// later: after a full configuration the Mevo+ can refuse the arm for up to ~30 s. The operation
/// timeout bounds the retries.
struct MevoArmSequencer {
    enum Step: Equatable {
        case waitDspStatus, waitAvrStatus, waitArmAck
        case waitPiAndArmed(pi: Bool, armed: Bool)
        case done
    }

    private(set) var step = Step.waitDspStatus
    private(set) var refusals = 0
    /// When the next try after a refusal is due; nil when none is waiting.
    private(set) var retryAt: Duration?

    static func start() -> (MevoArmSequencer, [MevoAction]) {
        (MevoArmSequencer(), [(.statusPoll(pi: false), .dsp)])
    }

    var isComplete: Bool { step == .done }

    mutating func checkTimers(_ now: Duration) -> [MevoAction] {
        guard let at = retryAt, now >= at else { return [] }
        retryAt = nil
        return [(.statusPoll(pi: false), .dsp)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        switch step {
        case .waitDspStatus:
            // While a retry waits, a DSP status is someone else's answer, not ours.
            guard env.source == .dsp, retryAt == nil else { return [] }
            switch env.message {
            case .dspStatus:
                step = .waitAvrStatus
                return [(.statusPoll(pi: false), .avr)]
            default:
                return []
            }
        case .waitAvrStatus:
            if MevoSeq.shouldSkipWithModeAck(env, expecting: .avr) { return [] }
            if case .avrStatus = env.message {
                step = .waitArmAck
                return [(.avrConfig(arm: true), .avr)]
            }
            return []
        case .waitArmAck:
            guard env.source == .avr else { return [] }
            switch env.message {
            case .configNack:
                refusals += 1
                step = .waitDspStatus
                retryAt = now + MevoSeq.armRetryInterval
                return []
            case .configAck:
                step = .waitPiAndArmed(pi: false, armed: false)
                return [(.statusPoll(pi: true), .pi)]
            default:
                return []
            }
        case .waitPiAndArmed(var pi, var armed):
            if case .piStatus = env.message { pi = true }
            if case .text(let text) = env.message, text.isArmedText { armed = true }
            step = pi && armed ? .done : .waitPiAndArmed(pi: pi, armed: armed)
            return []
        case .done:
            return []
        }
    }
}

// MARK: - Keepalive

/// Status polls to the DSP, AVR and PI together; complete when all three have answered.
struct MevoKeepaliveSequencer {
    private var gotDsp = false, gotAvr = false, gotPi = false

    static func start() -> (MevoKeepaliveSequencer, [MevoAction]) {
        (MevoKeepaliveSequencer(), MevoSeq.keepalivePolls())
    }

    var isComplete: Bool { gotDsp && gotAvr && gotPi }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        switch (env.message, env.source) {
        case (.dspStatus, .dsp): gotDsp = true
        case (.avrStatus, .avr): gotAvr = true
        case (.piStatus, .pi): gotPi = true
        default: break
        }
        return []
    }
}

// MARK: - Shot

/// The results of one shot as the client collects them (the latest of each kind). Every message of
/// the shot, revisions included, is kept by `MevoShotAssembler`.
public struct MevoShotData: Equatable, Sendable {
    /// The latest ball-flight result (0xD4).
    public var flight: MevoFlightResult?
    /// The latest club result (0xED).
    public var club: MevoClubResult?
    /// The latest spin result (0xEF).
    public var spin: MevoSpinResult?

    public init(flight: MevoFlightResult? = nil, club: MevoClubResult? = nil, spin: MevoSpinResult? = nil) {
        self.flight = flight
        self.club = club
        self.spin = spin
    }
}

/// One result as it arrives during a shot.
public enum MevoShotDatum: Equatable, Sendable {
    case flight(MevoFlightResult)
    case early(MevoFlightResultV1)
    case club(MevoClubResult)
    case spin(MevoSpinResult)
}

/// After "PROCESSED": 0x69 ×2 → drain to "IDLE" (collecting late results) → 0x6D → club result →
/// B0 `[01 01]` → ack → "ARMED". Without the re-arm the device goes dormant. No 0x21 after IDLE
/// (ironsight dropped it deliberately). Some Mevo+ firmware omits IDLE: a D4 that arrives during
/// the drain starts a 3 s timer, after which it re-arms without the 0x6D. A D4 that came before
/// PROCESSED starts none, since full-outdoor mode can take ~3 s from PROCESSED to IDLE.
struct MevoShotSequencer {
    enum Step { case draining, waitClubResult, waitArmAck, waitArmed, done }

    private(set) var step = Step.draining
    private(set) var data: MevoShotData
    var pending: MevoShotDatum?
    private var drainDeadline: Duration?

    static func start(with data: MevoShotData) -> (MevoShotSequencer, [MevoAction]) {
        (MevoShotSequencer(data: data), [(.shotDataAck, .avr), (.shotDataAck, .avr)])
    }

    private init(data: MevoShotData) {
        self.data = data
    }

    var isComplete: Bool { if case .done = step { true } else { false } }

    mutating func checkTimers(_ now: Duration) -> [MevoAction] {
        guard case .draining = step, let deadline = drainDeadline, now >= deadline else { return [] }
        step = .waitArmAck
        return [(.avrConfig(arm: true), .avr)]
    }

    mutating func feed(_ env: MevoEnvelope, _ now: Duration) -> [MevoAction] {
        switch step {
        case .draining:
            switch env.message {
            case .shotText(let text) where text.isIdle:
                step = .waitClubResult
                return [(.shotResultRequest, .avr)]
            case .flightResult(let r):
                data.flight = r
                pending = .flight(r)
                if drainDeadline == nil { drainDeadline = now + MevoSeq.drainTimeout }
            case .clubResult(let r):
                data.club = r
                pending = .club(r)
            case .spinResult(let r):
                data.spin = r
                pending = .spin(r)
            default:
                break
            }
            return []
        case .waitClubResult:
            if case .clubResult = env.message {
                step = .waitArmAck
                return [(.avrConfig(arm: true), .avr)]
            }
            return []
        case .waitArmAck:
            if MevoSeq.shouldSkipWithModeAck(env, expecting: .avr) { return [] }
            if case .configAck = env.message { step = .waitArmed }
            return []
        case .waitArmed:
            if case .text(let text) = env.message, text.isArmedText { step = .done }
            return []
        case .done:
            return []
        }
    }
}

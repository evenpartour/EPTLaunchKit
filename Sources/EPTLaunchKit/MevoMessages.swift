// EPT LaunchKit: a Swift port of ironsight's Mevo+ client (https://github.com/divotmaker/ironsight,
// commit e03bca49). ironsight is (c) 2026 Eric Thill, MIT OR Apache-2.0; see NOTICE and
// THIRD-PARTY-ironsight.txt. Ported from src/protocol/{mod,status,config,handshake,camera}.rs.
//
// Privacy: frames that can identify the unit, its owner's network or the host (see
// `MevoType.carriesIdentity`) are decoded to the little the session needs and their payload bytes
// are dropped at once. The Wi-Fi frame (0xDE) is not decoded at all, and the DSP's device info
// text (which holds the serial number) is never kept whole.

import Foundation

/// Message type bytes.
public enum MevoType {
    // Requests (app → device)
    public static let dspQuery: UInt8 = 0x48
    public static let configQuery: UInt8 = 0x21
    public static let avrConfigQuery: UInt8 = 0x23
    public static let devInfoRequest: UInt8 = 0x67
    public static let shotDataAck: UInt8 = 0x69
    public static let shotResultRequest: UInt8 = 0x6D
    public static let camState: UInt8 = 0x81
    public static let camConfig: UInt8 = 0x82
    public static let camConfigRequest: UInt8 = 0x83
    public static let wifiScan: UInt8 = 0x87
    public static let sensorActivation: UInt8 = 0x90
    public static let timeSync: UInt8 = 0x9B
    public static let radarCal: UInt8 = 0xA4
    public static let modeSet: UInt8 = 0xA5
    public static let status: UInt8 = 0xAA
    public static let avrConfigCommand: UInt8 = 0xB0
    public static let paramReadRequest: UInt8 = 0xBE
    public static let paramValue: UInt8 = 0xBF
    public static let calParamRequest: UInt8 = 0xD0
    public static let calDataRequest: UInt8 = 0xD2
    public static let netConfig: UInt8 = 0xDE
    public static let prodInfo: UInt8 = 0xFD
    // Responses (device → app)
    public static let camImageAvailable: UInt8 = 0x84
    /// Empty, from the AVR, just before a trigger. In club-only mode it comes for every swing; in
    /// outdoor mode (club trigger on) a swing with no ball gives this and nothing more.
    public static let clubTriggerNotice: UInt8 = 0x36
    public static let sensorActivationResponse: UInt8 = 0x89
    public static let configNack: UInt8 = 0x94
    public static let configAck: UInt8 = 0x95
    public static let configResponse: UInt8 = 0xA0
    public static let avrConfigResponse: UInt8 = 0xA2
    public static let modeAck: UInt8 = 0xB1
    public static let dspQueryResponse: UInt8 = 0xC8
    public static let calParamResponse: UInt8 = 0xD1
    public static let calDataResponse: UInt8 = 0xD3
    public static let flightResult: UInt8 = 0xD4
    public static let speedProfile: UInt8 = 0xD9
    public static let text: UInt8 = 0xE3
    public static let shotText: UInt8 = 0xE5
    public static let devInfoResponse: UInt8 = 0xE7
    public static let flightResultV1: UInt8 = 0xE8
    public static let trackingStatus: UInt8 = 0xE9
    public static let prcData: UInt8 = 0xEC
    public static let clubResult: UInt8 = 0xED
    public static let clubPrc: UInt8 = 0xEE
    public static let spinResult: UInt8 = 0xEF
    public static let dspDebug: UInt8 = 0xF0

    /// Whether frames of this type can identify the unit, its owner's network or the host, either
    /// way: status (hardware IDs), device and product info (serial), DSP query, network config
    /// (SSID and password), Wi-Fi scan, calibration, sensor activation (a certificate), time sync
    /// (the host clock) and the AVR config. Their payloads are never kept, logged or recorded.
    public static func carriesIdentity(_ type: UInt8) -> Bool {
        [
            status, devInfoRequest, devInfoResponse, prodInfo, dspQuery, dspQueryResponse, netConfig, wifiScan,
            calParamRequest, calParamResponse, calDataRequest, calDataResponse, sensorActivation,
            sensorActivationResponse, timeSync, avrConfigQuery, avrConfigResponse,
        ].contains(type)
    }

    /// Bulk per-shot tracking data (speed profile, ball and club radar points), sent in pages.
    public static func isBulkShotData(_ type: UInt8) -> Bool {
        [prcData, clubPrc, speedProfile].contains(type)
    }
}

/// Detection modes (0xA5 commsIndex), from ironsight's docs/WIRE.md §7 and a scan of modes 0–20 on
/// a Mevo+ (AVR 0.39, DSP tag BM17.03). Each arms with an "ARMED DetectionMode=N" text, its radar
/// settings and its club trigger state. Modes 6, 7 and 13–20 arm as 9. Modes 8, 11 and 12 arm with
/// "ClubTrigger Enabled"; the others with it disabled.
public enum MevoMode {
    /// Indoor, short flight.
    public static let indoor: UInt8 = 1
    /// Short indoor: putting. MaxVel 30 m/s (about 67 mph).
    public static let putting: UInt8 = 3
    /// Listed by ironsight as "Club Swing Only", but on the Mevo+ it arms like putting (MaxVel
    /// 30 m/s, club trigger off): no-ball swings with a weighted speed trainer gave one false
    /// 22 mph "ball" and nothing else.
    public static let shortIndoor4: UInt8 = 4
    /// Club swing only, for speed training with no ball: MaxVel 120 m/s, club trigger on. A swing
    /// comes as an empty 0x36, a "CLUB TRIGGER" text, a D4 with ball speed 0 and an ED with club
    /// speed, path, attack angle and swing plane (face and dynamic loft 0).
    public static let clubOnly: UInt8 = 12
    /// Short indoor: chipping.
    public static let chipping: UInt8 = 5
    /// "Outdoor" in FS Golf: the ball must fly freely.
    public static let fullOutdoor: UInt8 = 8
    /// "Limited flight" in FS Golf: nets and screens.
    public static let limitedFlight: UInt8 = 9

    /// The names `named(_:)` accepts, with their numbers.
    public static let names: [(name: String, mode: UInt8)] = [
        ("limited", limitedFlight), ("outdoor", fullOutdoor), ("indoor", indoor), ("putting", putting),
        ("chipping", chipping), ("club-only", clubOnly),
    ]

    /// A mode by name ("club-only") or number ("12"); nil for anything else.
    public static func named(_ text: String) -> UInt8? {
        let text = text.lowercased()
        if let found = names.first(where: { $0.name == text }) { return found.mode }
        return UInt8(text)
    }

    /// "club-only (12)", "mode 13".
    public static func describe(_ mode: UInt8) -> String {
        names.first { $0.mode == mode }.map { "\($0.name) (\(mode))" } ?? "mode \(mode)"
    }
}

/// The kind of club in the golfer's hands, AVR param 0x16 (INT24). FS Golf writes it on every
/// configuration of a Mevo+ (AVR 0.39), and again on its own whenever the golfer picks another club
/// (``MevoClient/configureClubClass(_:)``). What the device does with it isn't documented.
public enum MevoClubClass: Int32, Codable, CaseIterable, Sendable {
    /// FS Golf's 300 g training club, for swings with no ball: −1.
    case trainingClub = -1
    /// Driver and fairway woods: 0.
    case wood = 0
    /// Irons and hybrids: 1.
    case iron = 1
    /// Wedges: 2.
    case wedge = 2

    /// The AVR param that carries it.
    public static let paramID: UInt8 = 0x16

    /// A display name: "Training club", "Wood", "Iron", "Wedge".
    public var title: String {
        switch self {
        case .trainingClub: "Training club"
        case .wood: "Wood"
        case .iron: "Iron"
        case .wedge: "Wedge"
        }
    }
}

/// The camera mode for a session. Every mode reports ball flight and the radar's club data; the
/// two Fusion modes need FlightScope's Pro Package activated on the device and depend on its
/// firmware: the wrong one yields no Fusion club data. Fusion is applied as ironsight does: the
/// warm-up preset when the session starts, then the Fusion preset once the camera has run for
/// `MevoCameraMode.warmup` (15 s).
public enum MevoCameraMode: String, Codable, CaseIterable, Sendable {
    case standard
    /// High-resolution JPEG Fusion (1640×1232), older firmware.
    case fusion
    /// Raw Fusion (640×480 at 180 fps), firmware BM17.04 and newer.
    case rawFusion = "raw-fusion"

    /// How long the camera must run in standard mode before it takes a Fusion configuration.
    public static let warmup: Duration = .seconds(15)

    /// The configuration sent after the warm-up; nil for standard.
    public var preset: MevoCamConfig? {
        switch self {
        case .standard: nil
        case .fusion: .fusion
        case .rawFusion: .rawFusion
        }
    }

    /// A display name: "Standard", "Fusion", "Raw Fusion".
    public var title: String {
        switch self {
        case .standard: "Standard"
        case .fusion: "Fusion"
        case .rawFusion: "Raw Fusion"
        }
    }
}

/// A camera state the app sends the Pi: 0x81 `[01 NN]`. The Pi acks it (0x95) and answers with a
/// camera state of its own, `[01 01]` or `[01 00]` on a Mevo+ (AVR 0.39). What each state means
/// isn't known; the names say only who was seen sending it, and when (docs/protocol-notes.md).
public struct MevoCameraState: RawRepresentable, Hashable, Sendable {
    /// The state byte.
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// 0: FS Golf sends it around each configuration and arm, often several in a row, and three
    /// times in the cold start that brought a stuck camera back (``MevoClient/restartCamera(_:)``).
    public static let zero = MevoCameraState(rawValue: 0)
    /// 1: what ironsight and this library send after the camera configuration's readback.
    public static let one = MevoCameraState(rawValue: 1)
    /// 3: what FS Golf sends after the camera configuration's readback instead of 1.
    public static let three = MevoCameraState(rawValue: 3)
}

// MARK: - Commands

/// A parameter value (0xBF), a read reply or a write.
public enum MevoParamData: Equatable, Sendable {
    case int24(Int32)
    case float40(Double)
}

/// Radar calibration (0xA4): distance from the device to the ball and the hitting surface height.
public struct MevoRadarCal: Equatable, Sendable, Codable {
    /// Distance from the device to the ball, millimetres.
    public var rangeMM: UInt16
    /// Height of the hitting surface (where the ball sits) above the floor the device stands on,
    /// millimetres; FS Golf's "Tee Surface Height". 0 when both are on one flat surface. The Mevo+
    /// manual allows up to 3 in (76 mm), and says never to raise the device, so it is never
    /// negative.
    public var heightMM: UInt8

    public init(rangeMM: UInt16, heightMM: UInt8) {
        self.rangeMM = rangeMM
        self.heightMM = heightMM
    }

    var payload: [UInt8] {
        var buffer: [UInt8] = [0x06]
        MevoCodec.append(uint16: rangeMM, to: &buffer)
        return buffer + [0x00, heightMM, 0x00, 0x00]
    }
}

/// Camera configuration (0x82, the 52-byte "S51" layout): ironsight's presets for the standard
/// warm-up and the two Fusion modes. Every raw-camera field a preset does not use is −1 ("not
/// set"): a 0 there reads as a real value and disturbs the camera's buffer allocation.
public struct MevoCamConfig: Equatable, Sendable {
    /// Image width, pixels.
    public var width: Int16
    /// Image height, pixels.
    public var height: Int16
    /// Exposure compensation.
    public var ev: Int16 = 0
    /// JPEG quality (0 for raw).
    public var quality: UInt8
    /// Capture frame rate.
    public var framerate: UInt8
    /// MJPEG streaming frame rate.
    public var streamingFramerate: UInt8
    /// Ring buffer kept before the trigger, milliseconds.
    public var ringPreMS: Int16
    /// Ring buffer kept after the trigger, milliseconds.
    public var ringPostMS: Int16
    /// Raw camera mode (7 for raw Fusion, 0 otherwise).
    public var rawCameraMode: UInt8
    /// The Pi does the Fusion processing (raw Fusion).
    public var fusion: Bool
    /// Raw camera: maximum shutter speed.
    public var rawShutterSpeedMax: Double = 0
    /// Raw camera: horizontal crop offset, −1 when not set.
    public var rawXOffset: Int16 = -1
    /// Raw camera: live preview interval, milliseconds, −1 when not set.
    public var rawLivePreviewIntervalMS: Int16 = -1

    /// ironsight's `CamConfig::warmup_preset`: 1024×768 at 20 fps, JPEG 80, streaming 1 fps,
    /// 1000/4000 ms ring buffer, every unused raw-camera field −1.
    public static let warmup = MevoCamConfig(
        width: 1024, height: 768, quality: 80, framerate: 20, streamingFramerate: 1,
        ringPreMS: 1000, ringPostMS: 4000, rawCameraMode: 0, fusion: false)

    /// ironsight's `CamConfig::fusion_preset`: 1640×1232 JPEG Fusion at 10 fps (older firmware).
    public static let fusion = MevoCamConfig(
        width: 1640, height: 1232, quality: 80, framerate: 10, streamingFramerate: 1,
        ringPreMS: 1000, ringPostMS: 4000, rawCameraMode: 0, fusion: false)

    /// ironsight's `CamConfig::raw_fusion_preset`: 640×480 at 180 fps, raw camera mode 7, the Pi
    /// doing the Fusion processing (firmware BM17.04 and newer).
    public static let rawFusion = MevoCamConfig(
        width: 640, height: 480, ev: -5, quality: 0, framerate: 180, streamingFramerate: 0,
        ringPreMS: 100, ringPostMS: 200, rawCameraMode: 7, fusion: true,
        rawShutterSpeedMax: 1, rawXOffset: 128, rawLivePreviewIntervalMS: 500)

    /// A Fusion preset (JPEG Fusion's resolution, or raw camera mode 7).
    public var isFusion: Bool { (width == 1640 && height == 1232) || rawCameraMode == 7 }

    var payload: [UInt8] {
        var b: [UInt8] = [0x33, 1]
        MevoCodec.append(int16: width, to: &b)
        MevoCodec.append(int16: height, to: &b)
        MevoCodec.append(int16: 0, to: &b)  // rotation
        MevoCodec.append(int16: ev, to: &b)
        b += [quality, framerate, streamingFramerate]
        MevoCodec.append(int16: ringPreMS, to: &b)
        MevoCodec.append(int16: ringPostMS, to: &b)
        b += [rawCameraMode, fusion ? 1 : 0]
        MevoCodec.append(float40: rawShutterSpeedMax, to: &b)
        for _ in 0 ..< 4 { MevoCodec.append(int16: -1, to: &b) }  // raw EV ROI x/y/w/h
        MevoCodec.append(int16: rawXOffset, to: &b)
        b.append(0)  // raw bin44
        MevoCodec.append(int16: rawLivePreviewIntervalMS, to: &b)
        for _ in 0 ..< 3 { MevoCodec.append(int16: -1, to: &b) }  // y offset, sub-sampling divs
        MevoCodec.append(float40: -1, to: &b)  // sub-sampling switch time offset
        MevoCodec.append(int16: -1, to: &b)
        MevoCodec.append(int16: -1, to: &b)
        return b
    }

    static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoCamConfig {
        try MevoCodec.check(p, 0, 52, "CamConfig")
        return MevoCamConfig(
            width: try MevoCodec.int16(p, 2), height: try MevoCodec.int16(p, 4), ev: try MevoCodec.int16(p, 8),
            quality: p[10], framerate: p[11], streamingFramerate: p[12], ringPreMS: try MevoCodec.int16(p, 13),
            ringPostMS: try MevoCodec.int16(p, 15), rawCameraMode: p[17], fusion: p[18] != 0,
            rawShutterSpeedMax: try MevoCodec.float40(p, 19), rawXOffset: try MevoCodec.int16(p, 32),
            rawLivePreviewIntervalMS: try MevoCodec.int16(p, 35))
    }
}

/// Per-shot camera image notice (0x84, from the Pi): whether streaming, Fusion data and a video
/// are available for the shot, with the camera's timestamps. Not taken by any operation: it is
/// decoded on demand from the raw payload.
public struct MevoCamImageAvailable: Equatable, Sendable {
    /// A streaming image is available for the shot.
    public var streaming: Bool
    /// Fusion data is available for the shot.
    public var fusion: Bool
    /// A video is available for the shot.
    public var video: Bool
    /// The streaming image's camera timestamp.
    public var streamingTimestamp: String?
    /// The Fusion data's camera timestamp.
    public var fusionTimestamp: String?

    /// Decodes a 0x84 payload; nil when it is empty or too short for its layout.
    public static func decode(_ p: [UInt8]) -> MevoCamImageAvailable? {
        guard let size = p.first else { return nil }
        func text(_ slice: ArraySlice<UInt8>) -> String? {
            let s = String(decoding: slice.prefix { $0 != 0 }, as: UTF8.self)
            return s.isEmpty ? nil : s
        }
        if size == 0x42 {
            guard p.count >= 67 else { return nil }
            return MevoCamImageAvailable(
                streaming: p[1] & 1 != 0, fusion: p[2] & 1 != 0, video: p[2] & 2 != 0,
                streamingTimestamp: text(p[3 ..< 35]), fusionTimestamp: text(p[35 ..< 67]))
        }
        let flags = p.count > 1 ? p[1] : 0
        return MevoCamImageAvailable(
            streaming: flags & 1 != 0, fusion: false, video: false, streamingTimestamp: nil, fusionTimestamp: nil)
    }

    /// "streaming yes, Fusion no, video no, streaming at …".
    public var summary: String {
        var parts = [
            "streaming \(streaming ? "yes" : "no")", "Fusion \(fusion ? "yes" : "no")", "video \(video ? "yes" : "no")",
        ]
        if let streamingTimestamp { parts.append("streaming at \(streamingTimestamp)") }
        if let fusionTimestamp { parts.append("Fusion at \(fusionTimestamp)") }
        return parts.joined(separator: ", ")
    }
}

/// A message the app sends.
public enum MevoCommand: Equatable, Sendable {
    /// 0xAA `[01 01]`, or `[01 03]` to the PI.
    case statusPoll(pi: Bool)
    case modeSet(UInt8)
    /// 0xB0 `[01 01]` arms; `[01 00]` is the config gate and the disarm.
    case avrConfig(arm: Bool)
    case paramRead(UInt8)
    case paramValue(id: UInt8, MevoParamData)
    case radarCal(MevoRadarCal)
    case dspQuery, configQuery, avrConfigQuery, devInfo
    case prodInfo(UInt8)
    /// 0xDE: the sequence requires it; the reply is never decoded or kept.
    case netConfig(password: Bool)
    case calParam, calDataFactory
    case timeSync(epoch: UInt32)
    case camState(UInt8)
    case camConfig(MevoCamConfig)
    case camConfigRequest
    case shotDataAck, shotResultRequest

    /// The message type byte.
    public var type: UInt8 {
        switch self {
        case .statusPoll: MevoType.status
        case .modeSet: MevoType.modeSet
        case .avrConfig: MevoType.avrConfigCommand
        case .paramRead: MevoType.paramReadRequest
        case .paramValue: MevoType.paramValue
        case .radarCal: MevoType.radarCal
        case .dspQuery: MevoType.dspQuery
        case .configQuery: MevoType.configQuery
        case .avrConfigQuery: MevoType.avrConfigQuery
        case .devInfo: MevoType.devInfoRequest
        case .prodInfo: MevoType.prodInfo
        case .netConfig: MevoType.netConfig
        case .calParam: MevoType.calParamRequest
        case .calDataFactory: MevoType.calDataRequest
        case .timeSync: MevoType.timeSync
        case .camState: MevoType.camState
        case .camConfig: MevoType.camConfig
        case .camConfigRequest: MevoType.camConfigRequest
        case .shotDataAck: MevoType.shotDataAck
        case .shotResultRequest: MevoType.shotResultRequest
        }
    }

    /// The payload bytes.
    public var payload: [UInt8] {
        switch self {
        case .statusPoll(let pi): [0x01, pi ? 0x03 : 0x01]
        case .modeSet(let mode): [0x02, 0x00, mode]
        case .avrConfig(let arm): [0x01, arm ? 0x01 : 0x00]
        case .paramRead(let id): [0x03, 0x00, 0x00, id]
        case .paramValue(let id, .int24(let value)):
            {
                var b: [UInt8] = [0x06, 0x00, 0x00, id]; MevoCodec.append(int24: value, to: &b); return b
            }()
        case .paramValue(let id, .float40(let value)):
            {
                var b: [UInt8] = [0x08, 0x00, 0x00, id]; MevoCodec.append(float40: value, to: &b); return b
            }()
        case .radarCal(let cal): cal.payload
        case .dspQuery, .configQuery, .avrConfigQuery, .devInfo, .shotDataAck, .shotResultRequest: []
        case .prodInfo(let sub): [0x01, sub]
        case .netConfig(let password): [0x01, password ? 0x08 : 0x00]
        case .calParam: [0x02, 0x00, 0x08]
        case .calDataFactory: [0x09, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0xA5]
        case .timeSync(let epoch):
            {
                var b: [UInt8] = [0x08, 0x00]; MevoCodec.append(uint32: epoch, to: &b); return b + [0x00, 0x00, 0x01]
            }()
        case .camState(let state): [0x01, state]
        case .camConfig(let config): config.payload
        case .camConfigRequest: [0x02, 0x01, 0x05]
        }
    }

    /// The frame that sends this command from the app to `destination`.
    public func frame(to destination: MevoBus) -> MevoFrame {
        MevoFrame(destination: destination, source: .app, type: type, payload: payload)
    }
}

// MARK: - Decoded messages

/// The AVR's status (0xAA from 0x30, 25 bytes). Hardware IDs are not kept.
public struct MevoAvrStatus: Equatable, Sendable {
    /// Radar state: 0 idle, 1 armed, 2 arming, 3 tracking.
    public var state: UInt8
    public var temperature: Double
    /// Tilt, degrees.
    public var tilt: Double
    /// Roll, degrees, as the device sends it (the sign is negated against FS Golf's display).
    public var roll: Double

    static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoAvrStatus {
        try MevoCodec.check(p, 0, 25, "AvrStatus")
        return MevoAvrStatus(
            state: p[1], temperature: try MevoCodec.float40(p, 10), tilt: try MevoCodec.float40(p, 15),
            roll: try MevoCodec.float40(p, 20))
    }
}

/// The DSP's status (0xAA from 0x40). Battery and power are decoded on the Mevo+ layout (version
/// 0x80) only; the Gen2 layout (0x46) keeps the state alone.
public struct MevoDspStatus: Equatable, Sendable {
    public var version: UInt8
    /// 6 = armed.
    public var state: UInt8
    /// Battery charge, percent (Mevo+ layout only).
    public var batteryPercent: Int?
    /// On external power (Mevo+ layout only).
    public var externalPower: Bool?
    /// DSP temperature, °C (Mevo+ layout only).
    public var temperatureC: Double?

    /// The radar is armed.
    public var isArmed: Bool { state == 6 }

    static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoDspStatus {
        try MevoCodec.check(p, 0, 2, "DspStatus")
        guard p[0] == 0x80 else { return MevoDspStatus(version: p[0], state: p[1]) }
        try MevoCodec.check(p, 0, 64, "DspStatus80")
        let power = try MevoCodec.int16(p, 61)
        return MevoDspStatus(
            version: p[0], state: p[1], batteryPercent: Int(UInt8(truncatingIfNeeded: power >> 8)),
            externalPower: p[63] != 0, temperatureC: Double(try MevoCodec.int16(p, 40)) / 100)
    }
}

/// An ack (0x95) or refusal (0x94): `[02 bus command & 0x7F]`.
public struct MevoAck: Equatable, Sendable {
    public var bus: UInt8
    public var command: UInt8

    static func decode(_ p: [UInt8]) throws(MevoWireError) -> MevoAck {
        try MevoCodec.check(p, 0, 3, "ConfigAck")
        return MevoAck(bus: p[1], command: p[2])
    }
}

/// Device info (0xE7): a binary header and three 16-byte text slots. The DSP's slots hold its
/// version, serial number and firmware tag, so the text is never kept whole: only the parts below.
public struct MevoDevInfo: Equatable, Sendable {
    /// The first word when it is a version number ("0.39").
    public var version: String?
    /// The first "Mon D YYYY" ("Jun 17 2026").
    public var buildDate: String?
    /// A firmware tag such as "BM17.03".
    public var firmwareTag: String?
    /// The Mevo's model name when the text has one ("FS Mevo"), else nil.
    public var model: String?
    /// The text names the Xi ("FS Xi"), which this port does not support.
    public var isXi: Bool

    static func decode(_ p: [UInt8]) -> MevoDevInfo {
        func cString(_ slot: ArraySlice<UInt8>) -> String {
            String(decoding: slot.prefix { $0 != 0 }, as: UTF8.self)
        }
        var parts: [String] = []
        if p.count > 76 {
            let text = cString(p[(p.count - 16)...]).trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { parts.append(text) }
        } else {
            let slotStart = p.count >= 76 ? 28 : 27
            for i in 0 ..< 3 where slotStart + i * 16 + 16 <= p.count {
                let text = cString(p[(slotStart + i * 16) ..< (slotStart + i * 16 + 16)])
                if !text.isEmpty { parts.append(text) }
            }
        }
        let words = parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        let version = words.first.flatMap { w in
            w.first?.isNumber == true && w.allSatisfy { $0.isNumber || $0 == "." } ? w : nil
        }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        var buildDate: String?
        if words.count >= 3 {
            for i in 0 ... (words.count - 3) {
                let (m, d, y) = (words[i], words[i + 1], words[i + 2])
                if months.contains(m), d.count <= 2, let day = Int(d), (1 ... 31).contains(day), y.count == 4,
                    y.allSatisfy(\.isNumber)
                {
                    buildDate = "\(m) \(day) \(y)"
                    break
                }
            }
        }
        let tag = words.lazy.compactMap { word -> String? in
            // Firmware tags look like two capitals then digits.digits; a tag can follow binary noise.
            guard let range = word.range(of: #"[A-Z]{2}[0-9]+\.[0-9]+"#, options: .regularExpression) else {
                return nil
            }
            return String(word[range])
        }.first
        let joined = words.joined(separator: " ")
        return MevoDevInfo(
            version: version, buildDate: buildDate, firmwareTag: tag,
            model: joined.contains("FS Mevo") ? "FS Mevo" : nil,
            isXi: p.firstRange(of: Array("FS Xi".utf8)) != nil)
    }
}

/// A message the device sends, decoded. See the file header on what identity frames keep.
public enum MevoMessage: Equatable, Sendable {
    case avrStatus(MevoAvrStatus)
    case dspStatus(MevoDspStatus)
    case piStatus
    case configAck(MevoAck)
    case configNack(MevoAck)
    case modeAck
    /// 0xE3 free text ("ARMED", "System State 5", "Clubimpact at Epoch …").
    case text(String)
    case modeSet(UInt8)
    case paramValue(id: UInt8, MevoParamData)
    case radarCal(MevoRadarCal)
    case configResponse
    /// 0xA2: the format version alone (1 Mevo+, 2 Gen2).
    case avrConfigResponse(version: UInt8)
    /// 0xC8: 0x80 Mevo+, 0xC0 Gen2.
    case dspQueryResponse(dspType: UInt8)
    case devInfo(MevoDevInfo)
    /// 0xFD: carries hardware IDs; nothing kept.
    case prodInfo
    /// 0xDE: the Wi-Fi name and password; not decoded, nothing kept.
    case netConfig
    case calParamResponse
    case calDataResponse
    case timeSync
    case camState(UInt8)
    case camConfig(MevoCamConfig)
    case flightResult(MevoFlightResult)
    case flightResultV1(MevoFlightResultV1)
    case clubResult(MevoClubResult)
    case spinResult(MevoSpinResult)
    /// 0xE5 shot progress: "BALL TRIGGER", "CLUB TRIGGER", "PROCESSED", "IDLE".
    case shotText(String)
    case dspDebug
    /// Any other type, including bulk tracking data this port does not decode; the payload is in
    /// the envelope.
    case unknown(type: UInt8)

    /// Decodes a frame's payload. Throws on a payload too short for its type, as ironsight does.
    public static func decode(_ frame: MevoFrame) throws(MevoWireError) -> MevoMessage {
        let p = frame.payload
        switch frame.type {
        case MevoType.status:
            switch frame.source {
            case .avr: return .avrStatus(try .decode(p))
            case .dsp: return .dspStatus(try .decode(p))
            case .pi: return .piStatus
            case .app: return .unknown(type: frame.type)
            }
        case MevoType.configAck: return .configAck(try .decode(p))
        case MevoType.configNack: return .configNack(try .decode(p))
        case MevoType.modeAck:
            try MevoCodec.check(p, 0, 3, "ModeAck")
            return .modeAck
        case MevoType.text: return .text(text(p))
        case MevoType.modeSet:
            try MevoCodec.check(p, 0, 3, "ModeSet")
            return .modeSet(p[2])
        case MevoType.paramValue:
            guard let size = p.first else { throw .payloadTooShort(message: "ParamValue", need: 1, got: 0) }
            switch size {
            case 0x06:
                try MevoCodec.check(p, 0, 7, "ParamValue(INT24)")
                return .paramValue(id: p[3], .int24(try MevoCodec.int24(p, 4)))
            case 0x08:
                try MevoCodec.check(p, 0, 9, "ParamValue(FLOAT40)")
                return .paramValue(id: p[3], .float40(try MevoCodec.float40(p, 4)))
            default: throw .unexpectedLength(message: "ParamValue", expected: 6, got: Int(size))
            }
        case MevoType.radarCal:
            try MevoCodec.check(p, 0, 7, "RadarCal")
            return .radarCal(MevoRadarCal(rangeMM: try MevoCodec.uint16(p, 1), heightMM: p[4]))
        case MevoType.configResponse:
            try MevoCodec.check(p, 0, 69, "ConfigResp")
            return .configResponse
        case MevoType.avrConfigResponse: return .avrConfigResponse(version: p.count > 1 ? p[1] : 0)
        case MevoType.dspQueryResponse:
            try MevoCodec.check(p, 0, 3, "DspQueryResp")
            return .dspQueryResponse(dspType: p[1])
        case MevoType.devInfoResponse: return .devInfo(.decode(p))
        case MevoType.prodInfo: return .prodInfo
        case MevoType.netConfig: return .netConfig
        case MevoType.calParamResponse: return .calParamResponse
        case MevoType.calDataResponse: return .calDataResponse
        case MevoType.timeSync:
            try MevoCodec.check(p, 0, 9, "TimeSync")
            return .timeSync
        case MevoType.camState:
            try MevoCodec.check(p, 0, 2, "CamState")
            return .camState(p[1])
        case MevoType.camConfig: return .camConfig(try .decode(p))
        case MevoType.flightResult: return .flightResult(try .decode(p))
        case MevoType.flightResultV1: return .flightResultV1(try .decode(p))
        case MevoType.clubResult: return .clubResult(try .decode(p))
        case MevoType.spinResult: return .spinResult(try .decode(p))
        case MevoType.shotText: return .shotText(text(p))
        case MevoType.dspDebug: return .dspDebug
        default: return .unknown(type: frame.type)
        }
    }

    /// ASCII text with leading and trailing control characters and NULs stripped.
    static func text(_ p: [UInt8]) -> String {
        guard let last = p.lastIndex(where: { $0 >= 0x20 }) else { return "" }
        let first = p[...last].firstIndex(where: { $0 >= 0x20 }) ?? 0
        return String(decoding: p[first ... last], as: UTF8.self)
    }
}

/// A received frame: where it came from, its type, its payload and the decoded message, with the
/// time it arrived on the connection's clock. The payload is empty for identity types.
public struct MevoEnvelope: Equatable, Sendable {
    public var source: MevoBus
    public var type: UInt8
    /// The payload bytes; empty when the type carries identity (`MevoType.carriesIdentity`).
    public var payload: [UInt8]
    public var message: MevoMessage
    /// When the bytes were received, on the connection's monotonic clock.
    public var received: Duration

    /// An envelope from its parts; for tests and replays.
    public init(source: MevoBus, type: UInt8, payload: [UInt8], message: MevoMessage, received: Duration) {
        self.source = source
        self.type = type
        self.payload = payload
        self.message = message
        self.received = received
    }

    /// Parses and decodes one wire frame, dropping an identity frame's payload.
    public init(wire: [UInt8], received: Duration) throws(MevoWireError) {
        let frame = try MevoFrame(wire: wire)
        let message = try MevoMessage.decode(frame)
        self.init(
            source: frame.source, type: frame.type,
            payload: MevoType.carriesIdentity(frame.type) ? [] : frame.payload, message: message, received: received)
    }

    /// For logs: "AVR 0xE5 12 B" (never the payload of an identity frame, which is not kept).
    public var summary: String { String(format: "%@ 0x%02X %d B", source.description, type, payload.count) }
}

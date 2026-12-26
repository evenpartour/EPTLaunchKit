// A scripted Mevo+ for tests: a Swift port of ironsight's `testing::FakeDevice::mevo_plus()`
// (src/testing/mod.rs, (c) 2026 Eric Thill, MIT; see THIRD-PARTY-ironsight.txt). Every identity
// value it sends (serial, Wi-Fi name and password) is made up.

import Foundation

@testable import EPTLaunchKit

struct FakeMevo: Sendable {
    enum CameraFault: Sendable, Equatable {
        /// Never answer a frame of this type sent to the PI.
        case ignore(UInt8)
        /// Refuse a frame of this type with a 0x94.
        case refuse(UInt8)
        /// Refuse camera state 0 (0x81 `[01 00]`), the stop, with a 0x94; every other camera state is answered.
        case refuseStop
    }

    /// Rewrites the replies to one request (see the transcript scenarios).
    typealias Rule = @Sendable (_ request: MevoFrame, _ replies: [MevoFrame], _ state: inout RuleState) -> [MevoFrame]
    struct RuleState: Sendable {
        var count = 0
        var held: [MevoFrame] = []
    }

    private var splitter = MevoFrameSplitter()
    /// Bytes waiting for the client.
    private(set) var outbox: [UInt8] = []
    /// Every frame the client sent.
    private(set) var sent: [MevoFrame] = []
    private var clubReplies: [[UInt8]] = []
    var dspStatus: [UInt8]?
    var camConfig: [UInt8] = MevoCamConfig.standardPresetPayload
    /// Armed: its DSP status reports state 6 (unless `dspStatus` is set) and a disarm is confirmed.
    var armed = false
    var cameraFault: CameraFault?
    var rule: Rule?
    private var ruleState = RuleState()

    init() {}

    // MARK: Device side

    mutating func push(_ frame: MevoFrame) {
        outbox += frame.wire
    }

    mutating func push(_ source: MevoBus, _ type: UInt8, _ payload: [UInt8]) {
        push(MevoFrame(destination: .app, source: source, type: type, payload: payload))
    }

    /// Queues a shot's frames, and its club result for the 0x6D request.
    mutating func push(shot: FakeShot) {
        clubReplies.append(shot.clubReply)
        for frame in shot.frames { push(frame) }
    }

    /// Takes the bytes waiting for the client.
    mutating func read() -> [UInt8] {
        defer { outbox.removeAll() }
        return outbox
    }

    /// Bytes from the client.
    mutating func write(_ bytes: [UInt8]) {
        for wire in splitter.feed(bytes) {
            guard let frame = try? MevoFrame(wire: wire) else { continue }
            sent.append(frame)
            var replies = respond(frame)
            if let rule { replies = rule(frame, replies, &ruleState) }
            for reply in replies { outbox += reply.wire }
        }
    }

    // MARK: Answers

    private mutating func respond(_ f: MevoFrame) -> [MevoFrame] {
        func reply(_ source: MevoBus, _ type: UInt8, _ payload: [UInt8]) -> MevoFrame {
            MevoFrame(destination: .app, source: source, type: type, payload: payload)
        }
        let p = f.payload
        if f.destination == .pi, let fault = cameraFault {
            switch fault {
            case .ignore(let type) where type == f.type: return []
            case .refuse(let type) where type == f.type: return [reply(.pi, 0x94, [0x02, 0x12, f.type & 0x7F])]
            case .refuseStop where f.type == 0x81 && f.payload == [0x01, 0x00]:
                return [reply(.pi, 0x94, [0x02, 0x12, f.type & 0x7F])]
            default: break
            }
        }
        switch (f.destination, f.type) {
        case (.dsp, 0xAA):
            return [
                reply(
                    .dsp, 0xAA,
                    dspStatus
                        ?? Self.dspStatus(battery: 87, temperature: 31.0, externalPower: false, state: armed ? 6 : 0))
            ]
        case (.avr, 0xAA): return [reply(.avr, 0xAA, Self.avrStatus())]
        case (.pi, 0xAA): return [reply(.pi, 0xAA, [0x01, 0x00])]
        case (.avr, 0xB0):
            var out = [reply(.avr, 0x95, [0x02, 0x30, 0x30])]
            if p == [0x01, 0x01] {
                armed = true
                out.append(reply(.avr, 0xE3, Array("\n\rARMED\0".utf8)))
            } else if armed {
                armed = false
                out.append(reply(.avr, 0xE3, Array("  ARMED CANCELLED\0".utf8)))
                out.append(reply(.avr, 0xB1, [0x02, 0x00, 0x00]))
            }
            return out
        case (.avr, 0x6D):
            guard !clubReplies.isEmpty else { return [] }
            return [reply(.avr, 0xED, clubReplies.removeFirst())]
        case (.dsp, 0x48): return [reply(.dsp, 0xC8, [0x02, 0x80, 0x0E])]
        case (.dsp, 0x67):
            var info = [UInt8](repeating: 0, count: 76)
            info[0] = 0x4B
            for (i, text) in ["1.00", "TEST-SERIAL-01", "FAKE"].enumerated() {
                info.replaceSubrange((28 + i * 16) ..< (28 + i * 16 + text.utf8.count), with: Array(text.utf8))
            }
            return [reply(.dsp, 0xE7, info)]
        case (.dsp, 0xFD):
            var r = [UInt8](repeating: 0, count: 34)
            r[0] = 0x21
            r[1] = p.count > 1 ? p[1] : 0
            return [reply(.dsp, 0xFD, r)]
        case (.dsp, 0x21), (.avr, 0x21):
            var r = [UInt8](repeating: 0, count: 69)
            r[0] = 0x44
            return [reply(f.destination, 0xA0, r)]
        case (.avr, 0x67): return [reply(.avr, 0xE7, Self.devInfo(["1.23    FSCOPE", "Feb  3 2024", "12:00:00"]))]
        case (.avr, 0xBE), (.pi, 0xBE):
            return [reply(f.destination, 0xBF, [0x06, 0x00, 0x00, p.count > 3 ? p[3] : 0, 0, 0, 0])]
        case (.avr, 0xBF), (.pi, 0xBF): return [reply(f.destination, 0x95, [0x02, f.destination.rawValue, 0x3F])]
        case (.avr, 0xD2): return [reply(.avr, 0xD3, [UInt8](repeating: 0, count: 16))]
        case (.avr, 0xD0): return [reply(.avr, 0xD1, [UInt8](repeating: 0, count: 171))]
        case (.avr, 0x23):
            var r = [UInt8](repeating: 0, count: 17)
            r[0] = 0x10
            r[1] = 1
            return [reply(.avr, 0xA2, r)]
        case (.avr, 0x9B), (.avr, 0xA5), (.avr, 0xA4): return [reply(.avr, f.type, p)]
        case (.pi, 0x67): return [reply(.pi, 0xE7, Self.devInfo(["2.00", "Jan  1 2021", "12:00:00"]))]
        case (.pi, 0x83): return [reply(.pi, 0x82, camConfig)]
        case (.pi, 0x82):
            camConfig = p
            return [reply(.pi, 0x95, [0x02, 0x12, 0x02])]
        case (.pi, 0x81):
            // The Pi acks a camera state and answers with its own, as a Mevo+ (AVR 0.39) does.
            return [reply(.pi, 0x95, [0x02, 0x12, 0x01]), reply(.pi, 0x81, [0x01, 0x01])]
        case (.pi, 0xDE):
            var r = [UInt8](repeating: 0, count: 54)
            r[0] = 0x35
            if p.count > 1, p[1] == 0x08 {
                r.replaceSubrange(21 ..< 33, with: Array("FS M2-TEST01".utf8))
                r.replaceSubrange(37 ..< 46, with: Array("TEST-PASS".utf8))
            }
            return [reply(.pi, 0xDE, r)]
        default:
            return []
        }
    }

    // MARK: Payloads

    static func dspStatus(battery: UInt8, temperature: Double, externalPower: Bool, state: UInt8 = 0) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 129)
        p[0] = 0x80
        p[1] = state
        let t = UInt16(bitPattern: Int16((temperature * 100).rounded()))
        p[40] = UInt8(t >> 8)
        p[41] = UInt8(t & 0xFF)
        p[61] = battery
        p[63] = externalPower ? 1 : 0
        return p
    }

    static func avrStatus() -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 25)
        p[0] = 0x18
        p[2] = 0x01
        p[5] = 0x23
        return p
    }

    static func devInfo(_ slots: [String]) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 75)
        p[0] = 0x4A
        for (i, text) in slots.enumerated() {
            let bytes = Array(text.utf8.prefix(16))
            p.replaceSubrange((27 + i * 16) ..< (27 + i * 16 + bytes.count), with: bytes)
        }
        return p
    }

    static func shotText(_ text: String) -> [UInt8] {
        [UInt8(text.utf8.count + 1)] + Array(text.utf8) + [0]
    }
}

/// One shot as the device sends it: BALL TRIGGER, the results, PROCESSED, IDLE, the mode ack.
struct FakeShot: Sendable {
    var frames: [MevoFrame]
    var clubReply: [UInt8]

    init(triggerMS: Int = 63, results: [(UInt8, [UInt8])], clubReply: [UInt8], idle: Bool = true) {
        func avr(_ type: UInt8, _ payload: [UInt8]) -> MevoFrame {
            MevoFrame(destination: .app, source: .avr, type: type, payload: payload)
        }
        frames = [avr(0xE5, FakeMevo.shotText("BALL TRIGGER: \(triggerMS) ms"))]
        frames += results.map { avr($0.0, $0.1) }
        frames.append(avr(0xE5, FakeMevo.shotText("PROCESSED")))
        if idle {
            frames.append(avr(0xE5, FakeMevo.shotText("IDLE")))
            frames.append(avr(0xB1, [0x02, 0x00, 0x00]))
        }
        self.clubReply = clubReply
    }

    /// ironsight's `Shot::xi_full_swing`: E8, D4, ED, EF (recorded from an Xi; the Mevo+ uses the
    /// same layouts).
    static func fullSwing() throws -> FakeShot {
        let f = try Vectors.shared
        return FakeShot(
            results: [
                (0xE8, f.payload("XI_SHOT_E8")), (0xD4, f.payload("XI_SHOT_D4")),
                (0xED, f.payload("XI_SHOT_ED")), (0xEF, f.payload("XI_SHOT_EF")),
            ],
            clubReply: f.payload("XI_SHOT_ED"))
    }

    /// A swing with no ball, recorded from a Mevo+ (AVR 0.39) in club-only mode (12) with a
    /// weighted speed trainer: an empty 0x36, "CLUB TRIGGER", a D4 with ball speed 0 and an ED at
    /// 98.0 mph club speed.
    static func noBallSwing() -> FakeShot {
        func avr(_ type: UInt8, _ payload: [UInt8]) -> MevoFrame {
            MevoFrame(destination: .app, source: .avr, type: type, payload: payload)
        }
        var shot = FakeShot(results: [(0xD4, noBallD4), (0xED, noBallED)], clubReply: noBallED)
        shot.frames[0] = avr(
            0xE5, FakeMevo.shotText("CLUB TRIGGER: 2 ms back, at Epoch 1796662498970579 us (TrigIndex)"))
        shot.frames.insert(avr(MevoType.clubTriggerNotice, []), at: 0)
        return shot
    }

    static let noBallED = hex(
        "a63800a00000111f000f08fffcb4000151000000000000000000000000fffbdf00169100006200005d00002a000068001340000000000001000000fffeb0000000034baf00000703b4e92d072700000703d00ad028480002040038923d05ed000204003a302e2acf0000cfff73131eb7a70000cfff6f0c2688ed00014b0001a5000dc200014b0001a5000dc2000069fffdb40008d2000069fffdb40008d2fff694000e93000000"
    )
    static let noBallD4 = hex(
        "9c00004300000000000000006900002a00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000ab3bffdf00000d2f00965100e1b2ffd6ae0000000000003d0900000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
    )

    static func hex(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            bytes.append(UInt8(text[index ..< next], radix: 16)!)
            index = next
        }
        return bytes
    }
}

extension MevoCamConfig {
    /// ironsight's `CamConfig::standard_preset` as the Pi reports it before any write.
    static var standardPresetPayload: [UInt8] {
        var config = MevoCamConfig.warmup
        config.quality = 20
        config.streamingFramerate = 20
        config.ringPreMS = 2000
        config.ringPostMS = 1500
        return config.payload
    }
}

// EPT LaunchKit. Not a port: a record of every frame as it arrived, for exploring what the Mevo+
// sends (`MevoConnection(captureFrames: true)`). Identity frames (`MevoType.carriesIdentity`) keep their type, bus,
// length and time only.

import Foundation

/// One frame as received, before any operation took it.
public struct MevoRawFrame: Equatable, Sendable {
    /// Receipt time on the connection's monotonic clock.
    public var received: Duration
    /// Receipt time on the wall clock.
    public var receivedAt: Date
    /// The sending bus; nil when the frame could not be read.
    public var source: MevoBus?
    /// The message type; nil when the frame could not be read.
    public var type: UInt8?
    /// The payload; empty when withheld (identity) or unreadable.
    public var payload: [UInt8]
    /// The payload's length as sent (also for a withheld one).
    public var length: Int
    /// An identity frame: its bytes are not kept.
    public var withheld: Bool
    /// What went wrong reading it (a bad checksum, a payload too short for its type); its bytes are
    /// not kept, since its type cannot be trusted to say whether it carries identity.
    public var error: String?
    /// One line on what it is, decoded where the port knows the type.
    public var summary: String

    /// Reads one wire frame, withholding an identity frame's payload.
    public init(wire: [UInt8], received: Duration, receivedAt: Date) {
        self.received = received
        self.receivedAt = receivedAt
        guard let frame = try? MevoFrame(wire: wire) else {
            source = nil
            type = nil
            payload = []
            length = wire.count
            withheld = false
            error = "unreadable frame"
            summary = "unreadable frame, \(wire.count) bytes"
            return
        }
        source = frame.source
        type = frame.type
        length = frame.payload.count
        withheld = MevoType.carriesIdentity(frame.type)
        payload = withheld ? [] : frame.payload
        do {
            let message = try MevoMessage.decode(frame)
            error = nil
            summary = Self.describe(type: frame.type, message: message, payload: payload, withheld: withheld)
        } catch {
            self.error = "\(error)"
            summary = "could not decode: \(error)"
        }
    }

    /// "AVR 0xED 63 B: club 38.2 m/s (85.5 mph), path -2.1°, face 1.0°, AOA -3.2°, loft 18.4°".
    public var line: String {
        let head = String(format: "%@ 0x%02X %d B", source?.description ?? "?", type ?? 0, length)
        return "\(head): \(summary)"
    }

    /// A short description of a decoded message in the device's own units and signs (directions
    /// positive left).
    public static func describe(type: UInt8, message: MevoMessage, payload: [UInt8], withheld: Bool) -> String {
        if withheld { return "identity frame (bytes withheld)" }
        func f(_ v: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", v) }
        switch message {
        case .shotText(let text): return "shot text \"\(text)\""
        case .text(let text): return "text \"\(text)\""
        case .flightResult(let r):
            return
                "flight #\(r.total): ball \(f(r.launchSpeed)) m/s, launch \(f(r.launchElevation))° az \(f(r.launchAzimuth))°, carry \(f(r.carryDistance)) m, spin \(r.backspinRPM)/\(r.sidespinRPM) rpm, club \(f(r.clubheadSpeed)) m/s"
        case .flightResultV1(let r):
            return
                "early #\(r.total): ball \(f(r.ballVelocity)) m/s, club \(f(r.clubVelocity)) m/s, launch \(f(r.elevation))°, carry \(f(r.distance)) m"
        case .clubResult(let r):
            return
                "club \(f(r.preClubSpeed)) m/s (\(f(r.preClubSpeed * 2.236_936_29)) mph), path \(f(r.strikeDirection))°, face \(f(r.faceAngle))°, AOA \(f(r.attackAngle))°, loft \(f(r.dynamicLoft))°, smash \(f(r.smashFactor, 2))"
        case .spinResult(let r): return "spin \(r.pmSpinFinal) rpm, axis \(f(r.spinAxis))°"
        // The device sends the command's type with its top bit cleared: shown as the type sent.
        case .configAck(let a): return String(format: "ack of 0x%02X", a.command | 0x80)
        case .configNack(let a): return String(format: "refused 0x%02X", a.command | 0x80)
        case .modeAck: return "mode ack"
        case .modeSet(let mode): return "mode set \(mode)"
        case .camState(let state): return "camera state \(state)"
        case .camConfig(let c):
            return
                "camera config \(c.width)x\(c.height) at \(c.framerate) fps, raw mode \(c.rawCameraMode), fusion \(c.fusion)"
        case .paramValue(let id, let value): return String(format: "param 0x%02X = ", id) + "\(value)"
        case .radarCal(let cal): return "radar cal \(cal.rangeMM) mm, surface \(cal.heightMM) mm"
        case .dspDebug: return "DSP debug"
        case .unknown(let type):
            if type == MevoType.camImageAvailable, let notice = MevoCamImageAvailable.decode(payload) {
                return "camera image available: \(notice.summary)"
            }
            if type == MevoType.clubTriggerNotice { return "club trigger notice" }
            return String(format: "type 0x%02X not decoded", type)
                + (MevoType.isBulkShotData(type) ? " (bulk tracking data)" : "")
        default: return "\(message)"
        }
    }
}

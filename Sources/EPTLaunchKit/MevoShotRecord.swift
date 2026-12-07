// EPT LaunchKit. Not a port: ironsight keeps only the latest result of each kind. This keeps every
// message of a shot, because the Mevo+ revises its numbers during the first seconds of flight
// (an E8 estimate, then D4/ED/EF, possibly more than one of each).

import Foundation

/// One message received during a shot, as it arrived.
public struct MevoShotMessage: Equatable, Sendable {
    public var source: MevoBus
    public var type: UInt8
    /// The payload bytes; empty for a type that carries identity (`MevoType.carriesIdentity`).
    public var payload: [UInt8]
    public var message: MevoMessage
    /// Receipt time on the connection's monotonic clock.
    public var received: Duration
    /// Receipt time on the wall clock.
    public var receivedAt: Date

    /// The frame as the device sent it (rebuilt from the bus addresses, type and payload).
    public var wire: [UInt8] { MevoFrame(destination: .app, source: source, type: type, payload: payload).wire }

    /// The decoded result, when this message is one.
    public var datum: MevoShotDatum? {
        switch message {
        case .flightResult(let r): .flight(r)
        case .flightResultV1(let r): .early(r)
        case .clubResult(let r): .club(r)
        case .spinResult(let r): .spin(r)
        default: nil
        }
    }

    /// A message type this port does not decode.
    public var isUnknown: Bool { if case .unknown = message { true } else { false } }

    /// Club data: a club result (0xED) or club radar points (0xEE).
    public var isClubData: Bool { type == MevoType.clubResult || type == MevoType.clubPrc }
}

/// One shot: every message from its trigger ("BALL TRIGGER" or "CLUB TRIGGER") to the re-arm (or the next trigger, or the end
/// of the connection), in arrival order, and the current values, the latest of each kind.
///
/// Revisions: `messages` is append-only, so an early E8 and every D4, ED and EF the device sends,
/// revised or repeated, stay in it with their receipt times; nothing is dropped because a later
/// message superseded it. `revision` counts the result messages so far; each new one publishes a
/// new snapshot of the same shot (same `id`) so a screen can show the first number fast and update
/// it. `early`, `flight`, `club` and `spin` are the latest of each.
public struct MevoShotRecord: Identifiable, Equatable, Sendable {
    /// Whether the shot is still open, and how it ended.
    public enum State: String, Sendable, Equatable {
        /// Results may still arrive.
        case open
        /// The device finished the shot and was re-armed.
        case complete
        /// Another trigger came before the device finished this shot.
        case endedByNextTrigger
        /// The connection ended during the shot.
        case connectionLost
        /// A club-only shot (no ball trigger) that nothing more arrived for during
        /// `MevoShotAssembler.clubOnlySettle`.
        case settled
    }

    /// What started the shot.
    public enum Trigger: String, Sendable, Equatable {
        /// "BALL TRIGGER".
        case ball
        /// A swing with no ball (speed training in club-only mode): "CLUB TRIGGER", timed from that
        /// text; or club data with no trigger at all, timed from the first club message.
        case club
    }

    /// The same for every snapshot of one shot.
    public let id: UUID
    /// 1, 2, 3… within the connection.
    public var number: Int
    /// The trigger text as sent ("BALL TRIGGER: 63 ms").
    public var triggerText: String
    /// What started the shot.
    public var trigger: Trigger = .ball
    /// Trigger time on the connection's monotonic clock.
    public var triggered: Duration
    /// Trigger time on the wall clock.
    public var triggeredAt: Date
    /// Every message of the shot so far, in arrival order (append-only).
    public var messages: [MevoShotMessage]
    /// The number of result messages so far (0 at the trigger).
    public var revision: Int
    /// Open, or how it ended.
    public var state: State
    /// Latest early estimate (0xE8).
    public var early: MevoFlightResultV1?
    /// Latest full flight result (0xD4) that is not a model failure.
    public var flight: MevoFlightResult?
    /// Latest club result (0xED).
    public var club: MevoClubResult?
    /// Latest spin result (0xEF).
    public var spin: MevoSpinResult?
    /// The settings the device was configured with when the shot came.
    public var settings: MevoSettings?
    /// A label for the caller to stamp on the snapshots it keeps (for example who hit the shot).
    /// The library never sets it.
    public var golferID: String?

    /// Every result message, in order (revisions included).
    public var results: [MevoShotMessage] { messages.filter { $0.datum != nil } }

    /// How long before its trigger text arrived the device says the swing was: the "N ms" of
    /// "BALL TRIGGER: 36 ms back, at Epoch … us" (or "BALL TRIGGER: 63 ms"). Nil when the text has
    /// no such number (a club-only shot started by club data).
    public var triggerLead: Duration? { Self.lead(in: triggerText) }

    /// When the swing was, on this device's wall clock: ``triggeredAt`` less ``triggerLead``. It
    /// leaves out the device's own clock, which can be a second off after the handshake (the time
    /// sync sends whole seconds), so a camera can be keyed off it to within the network's delay.
    /// Nil when the lead isn't known.
    public var impactAt: Date? {
        triggerLead.map {
            triggeredAt.addingTimeInterval(-(Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18))
        }
    }

    /// "… TRIGGER: 36 ms …" as 36 ms; nil without one, or for a number past two seconds.
    static func lead(in text: String) -> Duration? {
        guard let start = text.range(of: "TRIGGER:") else { return nil }
        let rest = text[start.upperBound...].drop { $0 == " " }
        let digits = rest.prefix { $0.isNumber }
        guard !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix(" ms"), let ms = Int(digits), ms < 2_000 else {
            return nil
        }
        return .milliseconds(ms)
    }

    /// The early result stood alone: no usable D4.
    public var isEstimateOnly: Bool { flight == nil && early != nil }

    /// Triggered but no ball tracked: an E8 with no ball speed and no D4.
    public var isNoRead: Bool { flight == nil && (early?.isNoRead ?? false) }

    /// Started by club data with no ball trigger.
    public var isClubOnly: Bool { trigger == .club }
}

/// Groups received messages into shots. Feed it every received envelope in order, with the client
/// event of the poll that took it.
///
/// Nothing is dropped: a message that arrives outside any shot is kept in `unattached` for the
/// caller to take (`takeUnattached`). A "CLUB TRIGGER" starts a club-only shot, as a "BALL
/// TRIGGER" starts a ball shot. Club data (0xED, 0xEE) outside a shot also starts a club-only
/// shot (a swing with no ball and no trigger text), unless a ball shot ended less than
/// `lateWindow` before (then it is a late message of that shot and goes to `unattached`). A
/// club-only shot ends at the client's shot completion, the next trigger, the connection's end,
/// or `clubOnlySettle` after its last club message (`tick`).
public struct MevoShotAssembler: Sendable {
    /// A club-only shot with no club message for this long has ended.
    public static let clubOnlySettle: Duration = .seconds(3)
    /// Club data this soon after a ball shot ended belongs to that shot, not a new club-only one.
    public static let lateWindow: Duration = .seconds(3)

    /// The open shot, if any.
    public private(set) var current: MevoShotRecord?
    /// Messages that arrived outside any shot, oldest first, not yet taken.
    public private(set) var unattached: [MevoShotMessage] = []
    private var count = 0
    private var lastShotEnded: Duration?
    private var lastClubMessage: Duration?
    private let wallClock: @Sendable (Duration) -> Date
    /// The settings to stamp on new shots.
    public var settings: MevoSettings?

    /// - Parameter wallClock: Converts a monotonic receipt time to a wall-clock date.
    public init(wallClock: @escaping @Sendable (Duration) -> Date) {
        self.wallClock = wallClock
    }

    /// Takes the messages that arrived outside any shot.
    public mutating func takeUnattached() -> [MevoShotMessage] {
        defer { unattached.removeAll() }
        return unattached
    }

    /// Returns the snapshots to publish (oldest first): a shot ended by this envelope, then the
    /// shot it starts or revises.
    public mutating func observe(_ env: MevoEnvelope?, event: MevoClientEvent?) -> [MevoShotRecord] {
        var out: [MevoShotRecord] = []
        if let env {
            let message = MevoShotMessage(
                source: env.source, type: env.type, payload: env.payload, message: env.message,
                received: env.received, receivedAt: wallClock(env.received))
            if case .shotText(let text) = env.message, text.isTrigger {
                if var open = current {
                    open.state = .endedByNextTrigger
                    out.append(open)
                }
                count += 1
                var shot = MevoShotRecord(
                    id: UUID(), number: count, triggerText: text, triggered: env.received,
                    triggeredAt: message.receivedAt, messages: [message], revision: 0, state: .open,
                    settings: settings)
                if text.isClubTrigger {
                    shot.trigger = .club
                    lastClubMessage = env.received
                }
                current = shot
                out.append(shot)
            } else if current == nil, message.isClubData,
                lastShotEnded.map({ env.received - $0 >= Self.lateWindow }) ?? true
            {
                count += 1
                var shot = MevoShotRecord(
                    id: UUID(), number: count, triggerText: "", triggered: env.received,
                    triggeredAt: message.receivedAt, messages: [message], revision: 0, state: .open,
                    settings: settings)
                shot.trigger = .club
                lastClubMessage = env.received
                if let datum = message.datum {
                    Self.apply(datum, to: &shot)
                    shot.revision += 1
                }
                current = shot
                out.append(shot)
            } else if var shot = current {
                shot.messages.append(message)
                if shot.isClubOnly, message.isClubData { lastClubMessage = env.received }
                if let datum = message.datum {
                    Self.apply(datum, to: &shot)
                    shot.revision += 1
                    out.append(shot)
                }
                current = shot
            } else {
                unattached.append(message)
            }
        }
        if case .shotComplete = event, var shot = current {
            shot.state = .complete
            out.append(shot)
            current = nil
            lastShotEnded = shot.messages.last?.received
        }
        return out
    }

    private static func apply(_ datum: MevoShotDatum, to shot: inout MevoShotRecord) {
        switch datum {
        case .early(let r): shot.early = r
        case .flight(let r): if !r.isModelFailure { shot.flight = r }
        case .club(let r): shot.club = r
        case .spin(let r): shot.spin = r
        }
    }

    /// Ends a club-only shot that has had no club message for `clubOnlySettle`.
    public mutating func tick(now: Duration) -> MevoShotRecord? {
        guard var shot = current, shot.isClubOnly, let last = lastClubMessage, now - last >= Self.clubOnlySettle else {
            return nil
        }
        shot.state = .settled
        current = nil
        lastShotEnded = now
        return shot
    }

    /// The connection ended: the open shot, if any, ends with what it has.
    public mutating func connectionLost() -> MevoShotRecord? {
        guard var shot = current else { return nil }
        shot.state = .connectionLost
        current = nil
        return shot
    }
}

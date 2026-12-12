// EPT LaunchKit. Not a port: telling when the Mevo+ camera stops tracking shots, from its GVP port
// (1258). Detection only; `MevoConnection.restartCamera()` is an unproven way to bring the camera back.

import Foundation

/// Watches the camera port for shots the camera didn't track.
///
/// With FS Golf's per-shot requests (``MevoGVPTrigger`` and the expected tracks), the camera answers
/// each TRIGGER with a RESULT about 2 s later (1.6 to 3.1 s seen). On one Mevo+ (AVR 0.39, GVP 1.25)
/// in Raw Fusion it once stopped tracking for about an hour: on every shot it logged "Too few RAW
/// files found" about a second after the TRIGGER and sent no RESULT, while the radar's results came
/// as usual. This reports each shot as tracked or not, so an app can say so. It doesn't act on it:
/// ``MevoConnection/restartCamera()`` restarts the camera the way that once brought one back, which
/// isn't proven, and whether to try it is the caller's choice.
///
/// Clock-free, like ``MevoClient``: tell it each TRIGGER sent and each message received, with the
/// time on the caller's monotonic clock, and poll it for shots whose RESULT never came.
public struct MevoCameraTrackingMonitor: Sendable {
    /// What became of one shot.
    public enum Outcome: Equatable, Sendable {
        /// The camera sent a RESULT for it.
        case tracked
        /// The camera logged "Too few RAW files found" while the shot was waiting, and sent no RESULT.
        case tooFewRawFiles
        /// No RESULT came within ``resultTimeout``.
        case noResult
    }

    /// One shot's outcome.
    public struct Report: Equatable, Sendable {
        /// The TRIGGER's GUID.
        public var guid: String
        public var outcome: Outcome

        public init(guid: String, outcome: Outcome) {
            self.guid = guid
            self.outcome = outcome
        }

        /// The camera tracked the shot.
        public var isTracked: Bool { outcome == .tracked }
    }

    /// How long after its TRIGGER a shot's RESULT may come: twice the slowest seen.
    public static let defaultResultTimeout: Duration = .seconds(6)

    /// How long after its TRIGGER a shot's RESULT may come before the shot is reported ``Outcome/noResult``.
    public var resultTimeout: Duration
    /// Whether the camera tracked the latest shot reported (or sent a RESULT since); nil before any.
    public private(set) var isTracking: Bool?
    /// Shots waiting for their RESULT, oldest first.
    private var waiting: [(guid: String, sent: Duration)] = []

    public init(resultTimeout: Duration = MevoCameraTrackingMonitor.defaultResultTimeout) {
        self.resultTimeout = resultTimeout
    }

    /// The GUIDs of the shots waiting for their RESULT, oldest first.
    public var waitingShots: [String] { waiting.map(\.guid) }

    /// A TRIGGER was sent at `time`.
    public mutating func triggerSent(_ trigger: MevoGVPTrigger, at time: Duration) {
        waiting.removeAll { $0.guid == trigger.guid }
        waiting.append((trigger.guid, time))
    }

    /// A message came from the camera. A RESULT reports its shot tracked; "Too few RAW files found"
    /// reports the oldest waiting shot untracked.
    public mutating func received(_ message: MevoGVPMessage, at time: Duration) -> [Report] {
        switch message {
        case .result(let result):
            isTracking = true
            guard let index = waiting.firstIndex(where: { $0.guid == result.guid }) else { return [] }
            waiting.remove(at: index)
            return [Report(guid: result.guid, outcome: .tracked)]
        case .log(let log) where log.isTooFewRawFiles:
            guard !waiting.isEmpty else { return [] }
            isTracking = false
            return [Report(guid: waiting.removeFirst().guid, outcome: .tooFewRawFiles)]
        default:
            return []
        }
    }

    /// The shots whose RESULT is overdue at `time`, reported ``Outcome/noResult``.
    public mutating func poll(at time: Duration) -> [Report] {
        let overdue = waiting.filter { time - $0.sent >= resultTimeout }
        guard !overdue.isEmpty else { return [] }
        waiting.removeAll { time - $0.sent >= resultTimeout }
        isTracking = false
        return overdue.map { Report(guid: $0.guid, outcome: .noResult) }
    }

    /// When the next waiting shot's RESULT is overdue; nil when none waits.
    public var nextDeadline: Duration? { waiting.first.map { $0.sent + resultTimeout } }
}

extension MevoGVPLog {
    /// The camera found too few frames to process a shot: "Too few RAW files found". It sends no
    /// RESULT for that shot.
    public var isTooFewRawFiles: Bool { message.contains("Too few RAW files found") }
}

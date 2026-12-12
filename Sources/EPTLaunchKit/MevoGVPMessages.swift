// EPT LaunchKit. Not a port: the messages on the Mevo+ camera's GVP port (TCP 1258), as FS Golf and
// a Mevo+ (AVR 0.39, camera software GVP 1.25, Raw Fusion) exchanged them over one session of about
// 250 shots. Each is one JSON object ended by a NUL (`MevoGVPSplitter`); FS Golf writes the keys in
// sorted order, and so does `wire`. Field meanings are as observed; "not known" means just that.
//
// Per shot, FS Golf sends TRIGGER and CONFIG at the radar's ball trigger, then the two expected
// tracks once it has the radar's flight and club results. The camera answers with STATUS and LOG
// lines as it works, then RESULT (its ball and club points) and MT_VIDEO_AVAILABLE (the shot's video,
// saved on the device). None of these carries identity or licence data.

import Foundation

/// A message on the camera's GVP port, decoded.
public enum MevoGVPMessage: Equatable, Sendable {
    /// From the app: asks for the camera's CONFIG (``MevoGVPSplitter/configRequest``).
    case configRequest
    /// Either way: the camera's configuration, or one the app sets.
    case config(MevoGVPConfig)
    /// From the camera: the state of its frame buffer.
    case status(MevoGVPStatus)
    /// From the camera: a log line.
    case log(MevoGVPLog)
    /// From the app: a shot happened; process it.
    case trigger(MevoGVPTrigger)
    /// From the app: where in the image to look for the ball or the club head.
    case expectedTrack(MevoGVPExpectedTrack)
    /// From the camera: the ball and club points it found for a shot.
    case result(MevoGVPResult)
    /// From the camera: the shot's video is saved on the device.
    case videoAvailable(MevoGVPVideoAvailable)
    /// Another type, or a message that didn't decode as its type: its type, when it has one.
    case other(type: String?)

    /// Decodes one message as `MevoGVPSplitter.feed` returns it.
    public static func decode(_ message: String) -> MevoGVPMessage {
        let type = MevoGVPSplitter.type(of: message)
        let data = Data(message.utf8)
        func decoded<T: Decodable>(_: T.Type) -> T? { try? JSONDecoder().decode(T.self, from: data) }
        let result: MevoGVPMessage? =
            switch type {
            case "CONFIG_REQUEST": .configRequest
            case "CONFIG": decoded(MevoGVPConfig.self).map { .config($0) }
            case "STATUS": decoded(MevoGVPStatus.self).map { .status($0) }
            case "LOG": decoded(MevoGVPLog.self).map { .log($0) }
            case "TRIGGER": decoded(MevoGVPTrigger.self).map { .trigger($0) }
            case MevoGVPExpectedTrack.Kind.ball.rawValue, MevoGVPExpectedTrack.Kind.club.rawValue:
                decoded(MevoGVPExpectedTrack.self).map { .expectedTrack($0) }
            case "RESULT": decoded(MevoGVPResult.self).map { .result($0) }
            case "MT_VIDEO_AVAILABLE": decoded(MevoGVPVideoAvailable.self).map { .videoAvailable($0) }
            default: nil
            }
        return result ?? .other(type: type)
    }

    /// The shot's GUID, for the messages that carry one.
    public var guid: String? {
        switch self {
        case .trigger(let m): m.guid
        case .expectedTrack(let m): m.guid
        case .result(let m): m.guid
        case .videoAvailable(let m): m.guid
        default: nil
        }
    }
}

extension MevoGVPSplitter {
    /// A message as it goes on the wire: JSON with sorted keys, then a NUL.
    static func wire(_ message: some Encodable) -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Every message type here encodes; a failure would be a bug in this file.
        return Array((try? encoder.encode(message)) ?? Data()) + [0]
    }
}

/// The camera's calibration as the GVP messages carry it. FS Golf and the camera sent all zeros in
/// every CONFIG and RESULT seen.
public struct MevoGVPCalibration: Codable, Equatable, Sendable {
    public var fx: Double = 0
    public var fy: Double = 0
    public var cx: Double = 0
    public var cy: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    /// Eight distortion coefficients.
    public var distCoeffs: [Double] = Array(repeating: 0, count: 8)
    public var position: [Double] = [0, 0, 0]
    public var rotation: [Double] = [0, 0, 0]

    /// All zeros, as FS Golf sends it.
    public init() {}
}

/// CONFIG (version 5): the camera's configuration. The camera sends its own after a CONFIG_REQUEST;
/// FS Golf sends one after connecting and again with every TRIGGER, setting the region of interest
/// to the camera mode's image size (640×480 in Raw Fusion, 1024×768 for its setup screen's view).
public struct MevoGVPConfig: Codable, Equatable, Sendable {
    /// Frames kept around the trigger. FS Golf sends 0 and 0; the camera reported 10 and 200.
    public struct Buffer: Codable, Equatable, Sendable {
        public var bufferSizePreTrigger: Int
        public var bufferSizePostTrigger: Int

        public init(bufferSizePreTrigger: Int = 0, bufferSizePostTrigger: Int = 0) {
            self.bufferSizePreTrigger = bufferSizePreTrigger
            self.bufferSizePostTrigger = bufferSizePostTrigger
        }
    }

    /// The image region the camera works on, pixels.
    public struct Camera: Codable, Equatable, Sendable {
        public var roiX: Int
        public var roiY: Int
        public var roiWidth: Int
        public var roiHeight: Int
        public var roiMaxWidth: Int
        public var roiMaxHeight: Int
        /// True in every CONFIG seen.
        public var isFreeRun: Bool
        public var rotationDegCW: Int

        public init(
            roiX: Int = 0, roiY: Int = 0, roiWidth: Int, roiHeight: Int, roiMaxWidth: Int = 0, roiMaxHeight: Int = 0,
            isFreeRun: Bool = true, rotationDegCW: Int = 0
        ) {
            self.roiX = roiX
            self.roiY = roiY
            self.roiWidth = roiWidth
            self.roiHeight = roiHeight
            self.roiMaxWidth = roiMaxWidth
            self.roiMaxHeight = roiMaxHeight
            self.isFreeRun = isFreeRun
            self.rotationDegCW = rotationDegCW
        }

        enum CodingKeys: String, CodingKey {
            case roiX = "ROI_x"
            case roiY = "ROI_y"
            case roiWidth = "ROI_width"
            case roiHeight = "ROI_height"
            case roiMaxWidth = "ROI_maxWidth"
            case roiMaxHeight = "ROI_maxHeight"
            case isFreeRun, rotationDegCW
        }
    }

    /// Processing of the live preview. Off in every CONFIG FS Golf sent.
    public struct LivePreview: Codable, Equatable, Sendable {
        public var roiCenterU: Int
        public var roiCenterV: Int
        public var roiWidth: Int
        public var roiHeight: Int
        public var enabled: Bool
        public var rotationDegCW: Int

        public init(
            roiCenterU: Int = 0, roiCenterV: Int = 0, roiWidth: Int = 0, roiHeight: Int = 0, enabled: Bool = false,
            rotationDegCW: Int = 0
        ) {
            self.roiCenterU = roiCenterU
            self.roiCenterV = roiCenterV
            self.roiWidth = roiWidth
            self.roiHeight = roiHeight
            self.enabled = enabled
            self.rotationDegCW = rotationDegCW
        }

        enum CodingKeys: String, CodingKey {
            case roiCenterU = "ROI_center_u"
            case roiCenterV = "ROI_center_v"
            case roiWidth = "ROI_width"
            case roiHeight = "ROI_height"
            case enabled, rotationDegCW
        }
    }

    public private(set) var type = "CONFIG"
    public var version = 5
    public var bufferConfiguration = Buffer()
    public var cameraCalibration = MevoGVPCalibration()
    public var cameraConfiguration: Camera
    public var livePreviewProcessingConfiguration = LivePreview()
    public var frameNumberInfoEnabled = true
    public var loggingEnabled = true
    /// The camera saves each shot's video (MT_VIDEO_AVAILABLE).
    public var saveVideosEnabled = true

    /// A CONFIG as FS Golf sends it, for a region of interest of `width` × `height` at the origin.
    public init(width: Int, height: Int) {
        cameraConfiguration = Camera(roiWidth: width, roiHeight: height)
    }

    /// What FS Golf sends in Raw Fusion: a 640×480 region of interest.
    public static let rawFusion = MevoGVPConfig(width: 640, height: 480)

    /// The message to send on the GVP port.
    public var wire: [UInt8] { MevoGVPSplitter.wire(self) }
}

/// STATUS: the camera's frame buffers. Per shot the one buffer went TRIGGERED, CONVERTING,
/// PROCESSING, SAVING and back to IDLE; after a shot with too few frames (see ``MevoGVPLog``) it went
/// from CONVERTING straight to IDLE.
public struct MevoGVPStatus: Codable, Equatable, Sendable {
    public struct Buffer: Codable, Equatable, Sendable {
        public var bufferIndex: Int
        /// "IDLE", "TRIGGERED", "CONVERTING", "PROCESSING", "SAVING".
        public var status: String
    }

    public var version: Int
    public var bufferStatus: [Buffer]
}

/// LOG: a line from the camera's software, "[GVP][date time][used/total MB][component] text".
public struct MevoGVPLog: Codable, Equatable, Sendable {
    /// 1 for most lines, 2 for the video encoder's; the only level-0 line seen was "Too few RAW files
    /// found".
    public var level: Int
    public var message: String
    public var version: Int

    /// The bracketed fields at the start of ``message``, in order, and what follows them.
    private var parts: (fields: [Substring], rest: Substring) {
        var rest = message[...]
        var fields: [Substring] = []
        while rest.first == "[", let end = rest.firstIndex(of: "]") {
            fields.append(rest[rest.index(after: rest.startIndex) ..< end])
            rest = rest[rest.index(after: end)...]
        }
        return (fields, rest)
    }

    /// The line without its bracketed fields: "Found 12 ball points".
    public var text: String { String(parts.rest).trimmingCharacters(in: .whitespaces) }

    /// The component that logged it: "SimpleObjectTracker", "Comms", "SHMBuffer (…)".
    public var component: String? {
        let fields = parts.fields
        return fields.count >= 4 ? String(fields[3]) : nil
    }

    /// The camera software's memory use when it logged the line, megabytes.
    public var memoryUsedMB: Double? {
        let fields = parts.fields
        guard fields.count >= 3, let slash = fields[2].firstIndex(of: "/") else { return nil }
        return Double(fields[2][..<slash])
    }
}

/// TRIGGER (version 6): the app's request to process a shot. FS Golf sends it on every shot, a few
/// tens of milliseconds after the radar's BALL TRIGGER text, with a CONFIG straight after.
public struct MevoGVPTrigger: Codable, Equatable, Sendable {
    public private(set) var type = "TRIGGER"
    public var version = 6
    /// The shot's identifier, a braced lowercase UUID: every later message about the shot carries it.
    public var guid: String
    /// When the shot happened, Unix seconds on the device's clock: FS Golf sends the "at Epoch … us"
    /// of the radar's trigger text, in seconds. The camera's RESULT timestamps are on the same clock.
    public var epochTime: Double
    public var frameNumber = 0
    public var skipTracking = false
    /// Where the camera saves the shot's video: FS Golf sends the GUID.
    public var savePath: String
    public var reprocessPath = ""
    public var triggerTimeOffset = 0

    /// A TRIGGER as FS Golf sends it.
    public init(guid: String = MevoGVPTrigger.newGUID(), epochTime: Double) {
        self.guid = guid
        self.epochTime = epochTime
        savePath = guid
    }

    /// A TRIGGER for a shot from its trigger text ("BALL TRIGGER: 36 ms back, at Epoch
    /// 1797000000500000 us …"); nil when the text has no epoch.
    public init?(guid: String = MevoGVPTrigger.newGUID(), triggerText: String) {
        guard let epoch = Self.epoch(in: triggerText) else { return nil }
        self.init(guid: guid, epochTime: epoch)
    }

    /// A new shot identifier in FS Golf's form, "{…}".
    public static func newGUID() -> String { "{" + UUID().uuidString.lowercased() + "}" }

    /// The "at Epoch … us" of a trigger text, in seconds.
    public static func epoch(in triggerText: String) -> Double? {
        guard let range = triggerText.range(of: #"Epoch \d+ us"#, options: .regularExpression) else { return nil }
        let digits = triggerText[range].dropFirst("Epoch ".count).dropLast(" us".count)
        return Double(digits).map { $0 / 1_000_000 }
    }

    /// The message to send on the GVP port.
    public var wire: [UInt8] { MevoGVPSplitter.wire(self) }
}

/// MT_GOLF_EXPECTED_TRACK (the ball) and MT_GOLF_EXPECTED_CLUB_TRACK (the club head), version 1:
/// where in the image the camera should look. FS Golf sends both for a shot 0.2–1.8 s after its
/// TRIGGER, once it has the radar's results, working them out from the radar's ball or club track
/// and its own model of the camera, which it doesn't send. The camera logs "Setting expected track"
/// and tracks from there. In every shot seen that came with a RESULT, both had been sent.
public struct MevoGVPExpectedTrack: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case ball = "MT_GOLF_EXPECTED_TRACK"
        case club = "MT_GOLF_EXPECTED_CLUB_TRACK"
    }

    /// Ball or club head.
    public private(set) var type: Kind
    public var version = 1
    /// The TRIGGER's GUID.
    public var guid: String
    /// Seconds from the TRIGGER's `epochTime` at which the track starts.
    public var startTime: Double
    /// How long the track lasts, seconds. FS Golf sent up to 0.1 s for the ball and 0.05 or 0.1 s for
    /// the club.
    public var duration: Double
    /// Image column, pixels, as a polynomial in time: five coefficients, lowest power first.
    public var polyU: [Double]
    /// Image row, pixels, as a polynomial in time: five coefficients, lowest power first.
    public var polyV: [Double]
    /// Five numbers. FS Golf sent 1, the radar's ball (or club) speed in m/s, the radar calibration
    /// distance in metres, 0 and 0.
    public var polyRadius: [Double]

    public init(
        _ kind: Kind, guid: String, startTime: Double, duration: Double, polyU: [Double], polyV: [Double],
        polyRadius: [Double]
    ) {
        type = kind
        self.guid = guid
        self.startTime = startTime
        self.duration = duration
        self.polyU = polyU
        self.polyV = polyV
        self.polyRadius = polyRadius
    }

    /// The message to send on the GVP port.
    public var wire: [UInt8] { MevoGVPSplitter.wire(self) }
}

/// RESULT (version 1): the points the camera found for a shot, about 2 s after its TRIGGER (1.6–3.1
/// s seen), one track per kind of object. Seen from a Mevo+ in Raw Fusion at 180 fps:
/// - track 0: the ball in flight, 4 to 16 points from just after impact;
/// - track 1: the club head, 7 to 17 points from about 16 ms before impact to 45 ms after;
/// - track 2: the ball at rest, one point 0.1 s before the trigger;
/// - tracks 3, 4 and 6: one point each, meaning not known; tracks 5, 7 and 8: always empty.
public struct MevoGVPResult: Codable, Equatable, Sendable {
    /// One object's points, in parallel arrays.
    public struct Track: Codable, Equatable, Sendable {
        public var trackId: Int
        /// Image column of each point, pixels.
        public var u: [Double]
        /// Image row of each point, pixels.
        public var v: [Double]
        /// The blob's radius, pixels.
        public var radius: [Double]
        public var frameNumber: [Int]
        /// Unix seconds, on the TRIGGER's `epochTime` clock.
        public var timestamp: [Double]
        /// A roundness up to 1 on the ball's track (0) and track 6; other numbers on other tracks
        /// (tens on the club head's).
        public var circularityFactor: [Double]
        public var shutterTimeMS: [Double]

        /// The number of points.
        public var count: Int { u.count }

        enum CodingKeys: String, CodingKey {
            case trackId, u, v, radius, frameNumber, timestamp, circularityFactor
            case shutterTimeMS = "shutterTime_ms"
        }
    }

    public var version: Int
    /// The TRIGGER's GUID.
    public var guid: String
    /// All zeros in every RESULT seen.
    public var cameraCalibration: MevoGVPCalibration
    public var tracks: [Track]

    /// The track with this id, if the result has it.
    public func track(_ id: Int) -> Track? { tracks.first { $0.trackId == id } }
    /// The ball in flight (track 0).
    public var ball: Track? { track(0) }
    /// The club head (track 1).
    public var club: Track? { track(1) }
}

/// MT_VIDEO_AVAILABLE (version 1): the shot's video is saved on the device, under the TRIGGER's
/// `savePath`.
public struct MevoGVPVideoAvailable: Codable, Equatable, Sendable {
    public var version: Int
    /// The TRIGGER's GUID.
    public var guid: String
    /// The video's path on the device.
    public var absolutePath: String
    public var relativePath: String
}

// EPT LaunchKit. Parsers for the Mevo+ camera's two side services, as ironsight's docs/CAMERA.md
// describes them: the GVP JSON protocol on TCP port 1258 (UTF-8 JSON objects, each ended by a
// NUL) and the MJPEG stream on HTTP port 8080 (multipart/x-mixed-replace). Parsing only. The GVP
// port's messages, including the per-shot requests FS Golf sends there, are in MevoGVPMessages.swift.

import Foundation

/// The GVP port's messages: NUL-ended JSON objects, several to a read or one across several.
public struct MevoGVPSplitter: Sendable {
    /// The GVP JSON service's TCP port.
    public static let port: UInt16 = 1258
    /// Asks for the current camera config (answered by CONFIG and STATUS).
    public static let configRequest: [UInt8] = Array(#"{"type":"CONFIG_REQUEST","version":1}"#.utf8) + [0]

    private var buffer: [UInt8] = []

    public init() {}

    /// The complete messages in `bytes` and what came before, as text; a partial one waits.
    public mutating func feed(_ bytes: [UInt8]) -> [String] {
        buffer += bytes
        var out: [String] = []
        while let end = buffer.firstIndex(of: 0) {
            let text = String(decoding: buffer[..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(...end)
            if !text.isEmpty { out.append(text) }
        }
        return out
    }

    /// A message's "type" ("CONFIG", "STATUS", "LOG", "RESULT", "MT_VIDEO_AVAILABLE"); nil when it
    /// is not a JSON object with one. ``MevoGVPMessage/decode(_:)`` decodes the whole message.
    public static func type(of message: String) -> String? {
        object(message)?["type"] as? String
    }

    /// MT_VIDEO_AVAILABLE's paths and shot GUID.
    public static func videoAvailable(_ message: String) -> (
        guid: String?, absolutePath: String?, relativePath: String?
    )? {
        guard let json = object(message), json["type"] as? String == "MT_VIDEO_AVAILABLE" else { return nil }
        return (json["guid"] as? String, json["absolutePath"] as? String, json["relativePath"] as? String)
    }

    static func object(_ message: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any]
    }
}

/// An HTTP MJPEG stream (multipart/x-mixed-replace): the response head, then parts each with
/// their own headers and a JPEG. Frames are found by the boundary when the head gives one, and
/// by the JPEG start and end markers otherwise.
public struct MevoMJPEGParser: Sendable {
    /// The MJPEG stream's HTTP port.
    public static let port: UInt16 = 8080

    private var buffer: [UInt8] = []
    private var headDone = false
    /// The HTTP status line ("HTTP/1.0 200 OK").
    public private(set) var statusLine: String?
    /// The Content-Type header.
    public private(set) var contentType: String?
    /// The multipart boundary, without the leading "--".
    public private(set) var boundary: String?

    public init() {}

    /// The GET the probe sends.
    public static func request(host: String, path: String = "/") -> [UInt8] {
        Array("GET \(path) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n\r\n".utf8)
    }

    /// The complete JPEGs in what has arrived so far.
    public mutating func feed(_ bytes: [UInt8]) -> [[UInt8]] {
        buffer += bytes
        if !headDone {
            guard let end = Self.find([13, 10, 13, 10], in: buffer, from: 0) else { return [] }
            let head = String(decoding: buffer[..<end], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            statusLine = lines.first
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "content-type" else { continue }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                contentType = value
                if let range = value.range(of: "boundary=", options: .caseInsensitive) {
                    var b = String(value[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    if let semicolon = b.firstIndex(of: ";") { b = String(b[..<semicolon]) }
                    if b.hasPrefix("--") { b.removeFirst(2) }
                    boundary = b
                }
            }
            buffer.removeSubrange(..<(end + 4))
            headDone = true
        }
        var frames: [[UInt8]] = []
        // Each JPEG runs from its start marker (FF D8) to its end marker (FF D9). The parts' own
        // headers and boundaries lie between them.
        while let start = Self.find([0xFF, 0xD8], in: buffer, from: 0) {
            guard let end = Self.find([0xFF, 0xD9], in: buffer, from: start + 2) else {
                if start > 0 { buffer.removeSubrange(..<start) }
                break
            }
            frames.append(Array(buffer[start ..< end + 2]))
            buffer.removeSubrange(..<(end + 2))
        }
        return frames
    }

    /// A JPEG's width and height from its start-of-frame marker; nil when there is none.
    public static func size(ofJPEG jpeg: [UInt8]) -> (width: Int, height: Int)? {
        var i = 2
        while i + 9 < jpeg.count {
            guard jpeg[i] == 0xFF else { i += 1; continue }
            let marker = jpeg[i + 1]
            if marker == 0xFF { i += 1; continue }
            if marker == 0xD8 || (0xD0 ... 0xD7).contains(marker) || marker == 0x01 { i += 2; continue }
            let length = Int(jpeg[i + 2]) << 8 | Int(jpeg[i + 3])
            // SOF0–SOF15, except DHT (C4), JPG (C8) and DAC (CC).
            if (0xC0 ... 0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                let height = Int(jpeg[i + 5]) << 8 | Int(jpeg[i + 6])
                let width = Int(jpeg[i + 7]) << 8 | Int(jpeg[i + 8])
                return (width, height)
            }
            if marker == 0xDA { return nil }
            i += 2 + length
        }
        return nil
    }

    static func find(_ needle: [UInt8], in haystack: [UInt8], from: Int) -> Int? {
        guard needle.count <= haystack.count, from <= haystack.count - needle.count else { return nil }
        var i = from
        while i <= haystack.count - needle.count {
            if haystack[i] == needle[0], Array(haystack[i ..< i + needle.count]) == needle { return i }
            i += 1
        }
        return nil
    }
}

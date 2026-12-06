// EPT LaunchKit: a Swift port of ironsight's Mevo+ client (https://github.com/divotmaker/ironsight,
// commit e03bca49). ironsight is (c) 2026 Eric Thill, MIT OR Apache-2.0; see NOTICE and
// THIRD-PARTY-ironsight.txt. Ported from src/addr.rs, src/frame.rs, src/codec.rs, src/error.rs.

import Foundation

/// Addresses on the Mevo+'s internal bus.
public enum MevoBus: UInt8, Sendable, CustomStringConvertible {
    /// The client application (us).
    case app = 0x10
    /// The Raspberry Pi camera processor.
    case pi = 0x12
    /// The AVR microcontroller (radar I/O, battery, shot results).
    case avr = 0x30
    /// The digital signal processor (radar core).
    case dsp = 0x40

    public var description: String {
        switch self {
        case .app: "APP"
        case .pi: "PI"
        case .avr: "AVR"
        case .dsp: "DSP"
        }
    }
}

/// Why bytes from the device could not be read. Never carries payload bytes, which can identify
/// the unit (serial number, network name).
public enum MevoWireError: Error, Equatable, Sendable, CustomStringConvertible {
    case frameTooShort(length: Int)
    case missingStart(UInt8)
    case missingEnd
    case invalidEscape(code: UInt8, offset: Int)
    case checksumMismatch(expected: UInt16, computed: UInt16)
    case unknownBusAddress(UInt8)
    /// A payload shorter than its message type needs.
    case payloadTooShort(message: String, need: Int, got: Int)
    case unexpectedLength(message: String, expected: Int, got: Int)

    public var description: String {
        switch self {
        case .frameTooShort(let length): "frame too short (\(length) bytes, minimum 7)"
        case .missingStart(let got): String(format: "missing start marker (got 0x%02X)", got)
        case .missingEnd: "missing end marker"
        case .invalidEscape(let code, let offset):
            String(format: "invalid escape 0xFD 0x%02X at offset %d", code, offset)
        case .checksumMismatch(let expected, let computed):
            String(format: "checksum mismatch (expected 0x%04X, computed 0x%04X)", expected, computed)
        case .unknownBusAddress(let address): String(format: "unknown bus address 0x%02X", address)
        case .payloadTooShort(let message, let need, let got):
            "payload too short for \(message): need \(need) bytes, got \(got)"
        case .unexpectedLength(let message, let expected, let got):
            "unexpected payload length for \(message): expected \(expected), got \(got)"
        }
    }
}

// MARK: - Codecs

/// Big-endian field codecs. Signed values are two's complement.
public enum MevoCodec {
    /// A signed 16-bit integer at `offset`. `name` labels the error when the data is too short.
    public static func int16(_ data: [UInt8], _ offset: Int, _ name: String = "INT16") throws(MevoWireError) -> Int16 {
        try check(data, offset, 2, name)
        return Int16(bitPattern: UInt16(data[offset]) << 8 | UInt16(data[offset + 1]))
    }

    /// An unsigned 16-bit integer at `offset`.
    public static func uint16(_ data: [UInt8], _ offset: Int, _ name: String = "UINT16") throws(MevoWireError) -> UInt16
    {
        try check(data, offset, 2, name)
        return UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    /// A signed 24-bit integer, sign-extended.
    public static func int24(_ data: [UInt8], _ offset: Int, _ name: String = "INT24") throws(MevoWireError) -> Int32 {
        try check(data, offset, 3, name)
        let raw = Int32(data[offset]) << 16 | Int32(data[offset + 1]) << 8 | Int32(data[offset + 2])
        return raw >= 0x80_0000 ? raw - 0x100_0000 : raw
    }

    /// An unsigned 32-bit integer at `offset`.
    public static func uint32(_ data: [UInt8], _ offset: Int, _ name: String = "UINT32") throws(MevoWireError) -> UInt32
    {
        try check(data, offset, 4, name)
        return UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8
            | UInt32(data[offset + 3])
    }

    /// FLOAT40: `[exp_hi exp_lo mant_hi mant_mid mant_lo]`, value = mantissa · 2^(exponent − 23), with
    /// a signed 16-bit exponent and a signed 24-bit mantissa. Zero is five zero bytes.
    public static func float40(_ data: [UInt8], _ offset: Int, _ name: String = "FLOAT40") throws(MevoWireError)
        -> Double
    {
        try check(data, offset, 5, name)
        let exponent = try int16(data, offset)
        let mantissa = try int24(data, offset + 2)
        if mantissa == 0 { return 0 }
        return Double(mantissa) * exp2(Double(exponent) - 23)
    }

    /// A signed 24-bit integer at `offset` divided by `scale` (fixed point).
    public static func int24(_ data: [UInt8], _ offset: Int, scale: Double) throws(MevoWireError) -> Double {
        Double(try int24(data, offset)) / scale
    }

    /// A signed 16-bit integer at `offset` divided by `scale` (fixed point).
    public static func int16(_ data: [UInt8], _ offset: Int, scale: Double) throws(MevoWireError) -> Double {
        Double(try int16(data, offset)) / scale
    }

    /// Appends a signed 16-bit integer.
    public static func append(int16 value: Int16, to buffer: inout [UInt8]) {
        let bits = UInt16(bitPattern: value)
        buffer += [UInt8(bits >> 8), UInt8(bits & 0xFF)]
    }

    /// Appends an unsigned 16-bit integer.
    public static func append(uint16 value: UInt16, to buffer: inout [UInt8]) {
        buffer += [UInt8(value >> 8), UInt8(value & 0xFF)]
    }

    /// The low three bytes of `value`.
    public static func append(int24 value: Int32, to buffer: inout [UInt8]) {
        let bits = UInt32(bitPattern: value)
        buffer += [UInt8((bits >> 16) & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8(bits & 0xFF)]
    }

    /// Appends an unsigned 32-bit integer.
    public static func append(uint32 value: UInt32, to buffer: inout [UInt8]) {
        buffer += [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// FLOAT40 as ironsight writes it, emulating C `frexp()`: the fraction in [0.5, 1) scaled to a
    /// 23-bit mantissa (truncated), the exponent `ieee − 1022`.
    public static func append(float40 value: Double, to buffer: inout [UInt8]) {
        if value == 0 {
            buffer += [0, 0, 0, 0, 0]
            return
        }
        let bits = value.bitPattern
        let negative = bits >> 63 != 0
        let ieeeExponent = Int16((bits >> 52) & 0x7FF)
        let ieeeMantissa = bits & 0x000F_FFFF_FFFF_FFFF
        let magnitude = Int32(truncatingIfNeeded: ((1 << 52) | ieeeMantissa) >> 30)
        append(int16: ieeeExponent - 1022, to: &buffer)
        append(int24: negative ? -magnitude : magnitude, to: &buffer)
    }

    static func check(_ data: [UInt8], _ offset: Int, _ need: Int, _ name: String) throws(MevoWireError) {
        if data.count < offset + need { throw .payloadTooShort(message: name, need: offset + need, got: data.count) }
    }
}

// MARK: - Frames

/// One frame: `F0 [stuffed(DEST SRC TYPE PAYLOAD… CS_HI CS_LO)] F1`. FD escapes F0, F1, FD and FA
/// as FD 01…04; the 16-bit checksum is the sum of the stuffed bytes before it.
public struct MevoFrame: Equatable, Sendable {
    /// The receiving bus.
    public var destination: MevoBus
    /// The sending bus.
    public var source: MevoBus
    /// The message type (`MevoType`).
    public var type: UInt8
    /// The message bytes, unstuffed.
    public var payload: [UInt8]

    public init(destination: MevoBus, source: MevoBus, type: UInt8, payload: [UInt8]) {
        self.destination = destination
        self.source = source
        self.type = type
        self.payload = payload
    }

    static let start: UInt8 = 0xF0, end: UInt8 = 0xF1, escape: UInt8 = 0xFD

    /// Parses one complete wire frame, markers included.
    public init(wire: [UInt8]) throws(MevoWireError) {
        guard wire.count >= 7 else { throw .frameTooShort(length: wire.count) }
        guard wire[0] == Self.start else { throw .missingStart(wire[0]) }
        guard wire[wire.count - 1] == Self.end else { throw .missingEnd }
        let interior = Array(wire[1 ..< wire.count - 1])
        var unstuffed: [(byte: UInt8, offset: Int)] = []
        unstuffed.reserveCapacity(interior.count)
        var i = 0
        while i < interior.count {
            if interior[i] == Self.escape {
                guard i + 1 < interior.count else { throw .invalidEscape(code: 0, offset: i) }
                let decoded: UInt8
                switch interior[i + 1] {
                case 0x01: decoded = 0xF0
                case 0x02: decoded = 0xF1
                case 0x03: decoded = 0xFD
                case 0x04: decoded = 0xFA
                default: throw .invalidEscape(code: interior[i + 1], offset: i)
                }
                unstuffed.append((decoded, i))
                i += 2
            } else {
                unstuffed.append((interior[i], i))
                i += 1
            }
        }
        guard unstuffed.count >= 5 else { throw .frameTooShort(length: wire.count) }
        let n = unstuffed.count
        let received = UInt16(unstuffed[n - 2].byte) << 8 | UInt16(unstuffed[n - 1].byte)
        let computed = interior[..<unstuffed[n - 2].offset].reduce(UInt16(0)) { $0 &+ UInt16($1) }
        guard received == computed else { throw .checksumMismatch(expected: received, computed: computed) }
        guard let destination = MevoBus(rawValue: unstuffed[0].byte) else {
            throw .unknownBusAddress(unstuffed[0].byte)
        }
        guard let source = MevoBus(rawValue: unstuffed[1].byte) else { throw .unknownBusAddress(unstuffed[1].byte) }
        self.init(
            destination: destination, source: source, type: unstuffed[2].byte,
            payload: unstuffed[3 ..< n - 2].map(\.byte))
    }

    /// The frame on the wire, stuffed, with its checksum.
    public var wire: [UInt8] {
        let data = Self.stuff([destination.rawValue, source.rawValue, type] + payload)
        let sum = data.reduce(UInt16(0)) { $0 &+ UInt16($1) }
        return [Self.start] + data + Self.stuff([UInt8(sum >> 8), UInt8(sum & 0xFF)]) + [Self.end]
    }

    static func stuff(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        for b in bytes {
            switch b {
            case 0xF0: out += [escape, 0x01]
            case 0xF1: out += [escape, 0x02]
            case 0xFD: out += [escape, 0x03]
            case 0xFA: out += [escape, 0x04]
            default: out.append(b)
            }
        }
        return out
    }
}

/// Splits a byte stream into wire frames, buffering a partial frame across reads (TCP segments
/// split frames anywhere). Bytes before a start marker are dropped. A frame that never ends is
/// dropped once the buffer passes `limit` bytes, so a bad stream cannot grow it without bound.
public struct MevoFrameSplitter: Sendable {
    private var buffer: [UInt8] = []
    /// The most bytes an unterminated frame may buffer before it is dropped.
    public let limit: Int
    /// Bytes thrown away: garbage before a start marker, or an unterminated frame over the limit.
    public private(set) var discarded = 0

    public init(limit: Int = 64 * 1024) {
        self.limit = limit
    }

    /// Adds received bytes and returns the complete wire frames in them, markers included.
    public mutating func feed(_ data: some Sequence<UInt8>) -> [[UInt8]] {
        buffer.append(contentsOf: data)
        var frames: [[UInt8]] = []
        while true {
            guard let start = buffer.firstIndex(of: MevoFrame.start) else {
                discarded += buffer.count
                buffer.removeAll(keepingCapacity: true)
                break
            }
            if start > 0 {
                discarded += start
                buffer.removeFirst(start)
            }
            guard let end = buffer.dropFirst().firstIndex(of: MevoFrame.end) else {
                if buffer.count > limit {
                    discarded += buffer.count
                    buffer.removeAll(keepingCapacity: true)
                }
                break
            }
            frames.append(Array(buffer[...end]))
            buffer.removeFirst(end + 1)
        }
        return frames
    }
}

extension Array where Element == UInt8 {
    /// Lowercase hex, two digits a byte.
    public var mevoHex: String { map { String(format: "%02x", $0) }.joined() }

    /// Bytes from hex, ignoring whitespace; nil on an odd count or a non-hex character.
    public init?(mevoHex text: String) {
        let digits = text.filter { !$0.isWhitespace }
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = bytes
    }
}

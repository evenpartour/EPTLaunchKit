// Ported from ironsight's frame.rs, codec.rs, addr.rs and protocol/mod.rs tests ((c) 2026 Eric
// Thill, MIT; see THIRD-PARTY-ironsight.txt), plus the reference vectors it dumped for this port.

import Foundation
import Testing

@testable import EPTLaunchKit

@Suite("Mevo+ frames and codecs") struct MevoWireTests {
    /// WIRE.md 1.2: status poll APP→DSP, payload [01 01].
    static let workedExample: [UInt8] = [0xF0, 0x40, 0x10, 0xAA, 0x01, 0x01, 0x00, 0xFC, 0xF1]

    @Test func parsesTheWorkedExample() throws {
        let frame = try MevoFrame(wire: Self.workedExample)
        #expect(
            frame.destination == .dsp && frame.source == .app && frame.type == 0xAA && frame.payload == [0x01, 0x01])
    }

    @Test func encodesTheWorkedExample() {
        #expect(
            MevoFrame(destination: .dsp, source: .app, type: 0xAA, payload: [0x01, 0x01]).wire == Self.workedExample)
    }

    @Test func roundTrips() throws {
        let frame = MevoFrame(destination: .avr, source: .app, type: 0xB0, payload: [0x01, 0x01])
        #expect(try MevoFrame(wire: frame.wire) == frame)
        let empty = MevoFrame(destination: .avr, source: .app, type: 0x69, payload: [])
        #expect(try MevoFrame(wire: empty.wire).payload.isEmpty)
    }

    @Test func stuffsAllFourEscapes() throws {
        let frame = MevoFrame(destination: .dsp, source: .app, type: 0x01, payload: [0xF0, 0xF1, 0xFD, 0xFA])
        #expect(frame.wire.contains(0xFD))
        #expect(frame.wire.dropFirst().dropLast().allSatisfy { $0 != 0xF0 && $0 != 0xF1 })
        #expect(try MevoFrame(wire: frame.wire).payload == [0xF0, 0xF1, 0xFD, 0xFA])
    }

    /// A checksum whose own bytes need escaping is stuffed too, and the checksum covers the
    /// stuffed data.
    @Test func checksumBytesAreStuffed() throws {
        // Find a payload whose checksum has an F0..FD byte.
        for b in UInt8(0) ... 255 {
            let frame = MevoFrame(destination: .avr, source: .app, type: 0xBF, payload: [b, 0x05])
            let interior = MevoFrame.stuff([0x30, 0x10, 0xBF, b, 0x05])
            let sum = interior.reduce(UInt16(0)) { $0 &+ UInt16($1) }
            if [0xF0, 0xF1, 0xFD, 0xFA].contains(UInt8(sum & 0xFF)) {
                #expect(
                    frame.wire.suffix(3) == [0xFD, [0xF0: 1, 0xF1: 2, 0xFD: 3, 0xFA: 4][UInt8(sum & 0xFF)]!, 0xF1])
                #expect(try MevoFrame(wire: frame.wire) == frame)
                return
            }
        }
        Issue.record("no payload gave a checksum to escape")
    }

    @Test func rejectsBadFrames() {
        var bad = Self.workedExample
        bad[7] = 0
        #expect(throws: MevoWireError.checksumMismatch(expected: 0x0000, computed: 0x00FC)) { try MevoFrame(wire: bad) }
        #expect(throws: MevoWireError.frameTooShort(length: 2)) { try MevoFrame(wire: [0xF0, 0xF1]) }
        #expect(throws: MevoWireError.missingStart(0x00)) {
            try MevoFrame(wire: [0x00] + Self.workedExample.dropFirst())
        }
        #expect(throws: MevoWireError.invalidEscape(code: 0x09, offset: 3)) {
            try MevoFrame(wire: [0xF0, 0x40, 0x10, 0xAA, 0xFD, 0x09, 0x00, 0x00, 0xF1])
        }
        // An unknown bus address is an error, not a crash (the connection logs it and carries on).
        let unknownBus = MevoFrame.stuff([0x40, 0x77, 0xAA])
        let sum = unknownBus.reduce(UInt16(0)) { $0 &+ UInt16($1) }
        #expect(throws: MevoWireError.unknownBusAddress(0x77)) {
            try MevoFrame(wire: [0xF0] + unknownBus + [UInt8(sum >> 8), UInt8(sum & 0xFF), 0xF1])
        }
    }

    @Test func splitterHandlesPartialMultipleAndGarbage() {
        var splitter = MevoFrameSplitter()
        #expect(splitter.feed(Self.workedExample) == [Self.workedExample])
        #expect(splitter.feed(Self.workedExample.prefix(5)).isEmpty)
        #expect(splitter.feed(Self.workedExample.dropFirst(5)) == [Self.workedExample])
        let second: [UInt8] = [0xF0, 0x30, 0x10, 0xAA, 0x01, 0x01, 0x00, 0xEC, 0xF1]
        #expect(splitter.feed(Self.workedExample + second).count == 2)
        #expect(splitter.feed([0x00, 0xFF, 0x42] + Self.workedExample) == [Self.workedExample])
        // Byte by byte.
        var frames: [[UInt8]] = []
        for byte in Self.workedExample + second { frames += splitter.feed([byte]) }
        #expect(frames == [Self.workedExample, second])
    }

    /// A start marker that never ends cannot grow the buffer without bound.
    @Test func splitterCapsAnUnterminatedFrame() {
        var splitter = MevoFrameSplitter(limit: 100)
        #expect(splitter.feed([0xF0] + [UInt8](repeating: 0x11, count: 150)).isEmpty)
        #expect(splitter.discarded == 151)
        #expect(splitter.feed(Self.workedExample) == [Self.workedExample])
    }

    @Test func int24SignExtends() throws {
        #expect(try MevoCodec.int24([0xFF, 0xFF, 0xFF], 0) == -1)
        #expect(try MevoCodec.int24([0x80, 0x00, 0x00], 0) == -0x80_0000)
        #expect(try MevoCodec.int24([0x7F, 0xFF, 0xFF], 0) == 0x7F_FFFF)
        for value: Int32 in [0, 1, -1, 0x7F_FFFF, -0x80_0000, 42, -42] {
            var b: [UInt8] = []
            MevoCodec.append(int24: value, to: &b)
            #expect(try MevoCodec.int24(b, 0) == value)
        }
        for value: Int16 in [0, 1, -1, .max, .min] {
            var b: [UInt8] = []
            MevoCodec.append(int16: value, to: &b)
            #expect(try MevoCodec.int16(b, 0) == value)
        }
        #expect(throws: MevoWireError.payloadTooShort(message: "INT24", need: 3, got: 2)) {
            try MevoCodec.int24([1, 2], 0)
        }
    }

    /// The FLOAT40 table in WIRE.md.
    @Test func float40Table() throws {
        let cases: [([UInt8], Double, Double)] = [
            ([0, 0, 0, 0, 0], 0, 0), ([0x00, 0x01, 0x40, 0x00, 0x00], 1, 1e-10),
            ([0x00, 0x04, 0x64, 0x00, 0x00], 12.5, 1e-10),
            ([0x00, 0x02, 0xB6, 0x66, 0x67], -2.3, 1e-6), ([0x00, 0x07, 0x64, 0x00, 0x00], 100, 1e-10),
            ([0xFF, 0xFB, 0x68, 0x09, 0xE2], 0.0254, 1e-6),
        ]
        for (bytes, value, tolerance) in cases {
            #expect(abs(try MevoCodec.float40(bytes, 0) - value) <= tolerance)
        }
        var one: [UInt8] = []
        MevoCodec.append(float40: 1, to: &one)
        #expect(one == [0x00, 0x01, 0x40, 0x00, 0x00])
        for value in [1.0, -1, 12.5, 100, 0.0254, -2.3, 0.001, 999.999] {
            var b: [UInt8] = []
            MevoCodec.append(float40: value, to: &b)
            #expect(abs((try MevoCodec.float40(b, 0) - value) / value) < 1e-6)
        }
    }

    /// FLOAT40 and INT24 encodings byte for byte as ironsight writes them.
    @Test func codecMatchesIronsight() throws {
        let vectors = try Vectors.shared
        for v in vectors.codec.float40 {
            var b: [UInt8] = []
            MevoCodec.append(float40: v.value, to: &b)
            #expect(b.mevoHex == v.hex, "\(v.value)")
        }
        for v in vectors.codec.int24 {
            var b: [UInt8] = []
            MevoCodec.append(int24: v.value, to: &b)
            #expect(b.mevoHex == v.hex, "\(v.value)")
        }
    }

    /// Every command the client sends, byte for byte as ironsight encodes it.
    @Test func commandsMatchIronsight() throws {
        let commands: [String: MevoFrame] = [
            "statusDsp": MevoCommand.statusPoll(pi: false).frame(to: .dsp),
            "statusAvr": MevoCommand.statusPoll(pi: false).frame(to: .avr),
            "statusPi": MevoCommand.statusPoll(pi: true).frame(to: .pi),
            "modeSet9": MevoCommand.modeSet(9).frame(to: .avr),
            "arm": MevoCommand.avrConfig(arm: true).frame(to: .avr),
            "gate": MevoCommand.avrConfig(arm: false).frame(to: .avr),
            "paramRead0C": MevoCommand.paramRead(0x0C).frame(to: .avr),
            "ballType1": MevoCommand.paramValue(id: 0x06, .int24(1)).frame(to: .avr),
            "teeHeight": MevoCommand.paramValue(id: 0x26, .float40(0.0381)).frame(to: .avr),
            "radarCal": MevoCommand.radarCal(MevoRadarCal(rangeMM: 2438, heightMM: 25)).frame(to: .avr),
            "dspQuery": MevoCommand.dspQuery.frame(to: .dsp),
            "configQuery": MevoCommand.configQuery.frame(to: .avr),
            "avrConfigQuery": MevoCommand.avrConfigQuery.frame(to: .avr),
            "devInfo": MevoCommand.devInfo.frame(to: .pi),
            "prodInfo8": MevoCommand.prodInfo(0x08).frame(to: .dsp),
            "netConfigPw": MevoCommand.netConfig(password: true).frame(to: .pi),
            "calParam": MevoCommand.calParam.frame(to: .avr),
            "calData": MevoCommand.calDataFactory.frame(to: .avr),
            "timeSync": MevoCommand.timeSync(epoch: 1_765_000_000).frame(to: .avr),
            "camState1": MevoCommand.camState(1).frame(to: .pi),
            "camWarmup": MevoCommand.camConfig(.warmup).frame(to: .pi),
            "camConfigReq": MevoCommand.camConfigRequest.frame(to: .pi),
            "shotDataAck": MevoCommand.shotDataAck.frame(to: .avr),
            "shotResultReq": MevoCommand.shotResultRequest.frame(to: .avr),
        ]
        let vectors = try Vectors.shared
        #expect(Set(vectors.commands.map(\.name)) == Set(commands.keys))
        for v in vectors.commands {
            #expect(commands[v.name]?.wire.mevoHex == v.hex, "\(v.name)")
        }
    }

    /// Exactly these 17 types carry identity, and these 3 are bulk shot data.
    @Test func identityAndBulkTypes() {
        let identity = (0 ... 255).map(UInt8.init).filter(MevoType.carriesIdentity)
        #expect(
            identity == [
                0x23, 0x48, 0x67, 0x87, 0x89, 0x90, 0x9B, 0xA2, 0xAA, 0xC8, 0xD0, 0xD1, 0xD2, 0xD3, 0xDE, 0xE7, 0xFD,
            ])
        #expect((0 ... 255).map(UInt8.init).filter(MevoType.isBulkShotData) == [0xD9, 0xEC, 0xEE])
        for t: UInt8 in [0xD4, 0xE8, 0xED, 0xEF, 0xE5, 0xE3, 0xBF, 0x95, 0x94, 0xB0, 0xA5, 0xA4] {
            #expect(!MevoType.carriesIdentity(t) && !MevoType.isBulkShotData(t))
        }
    }

    /// The Wi-Fi frame is not decoded and its bytes are not kept; nor is any identity frame's
    /// payload; and the DSP device info keeps neither its text nor the serial in it.
    @Test func identityPayloadsAreDropped() throws {
        var wifi = [UInt8](repeating: 0, count: 54)
        wifi.replaceSubrange(21 ..< 29, with: Array("HOMENETW".utf8))
        wifi.replaceSubrange(37 ..< 43, with: Array("SECRET".utf8))
        let env = try MevoEnvelope(
            wire: MevoFrame(destination: .app, source: .pi, type: 0xDE, payload: wifi).wire, received: .zero)
        #expect(env.message == .netConfig && env.payload.isEmpty)
        #expect(!"\(env)".contains("SECRET") && !"\(env)".contains("HOMENETW"))

        var info = [UInt8](repeating: 0, count: 76)
        info[0] = 0x4B
        info.replaceSubrange(28 ..< 37, with: Array("FS Mevo 2".utf8))
        info.replaceSubrange(44 ..< 51, with: Array("BM17.04".utf8))
        info.replaceSubrange(60 ..< 70, with: Array("SER1234567".utf8))
        let dev = try MevoEnvelope(
            wire: MevoFrame(destination: .app, source: .dsp, type: 0xE7, payload: info).wire, received: .zero)
        guard case .devInfo(let decoded) = dev.message else { Issue.record("not dev info"); return }
        #expect(dev.payload.isEmpty)
        #expect(decoded.firmwareTag == "BM17.04" && decoded.model == "FS Mevo" && !decoded.isXi)
        #expect(!"\(dev)".contains("SER1234567"))
    }

    @Test func devInfoVersionAndDate() {
        let avr = MevoDevInfo.decode(FakeMevo.devInfo(["0.39   M2 TR 03", "Jun 17 2026", "12:21:08"]))
        #expect(avr.version == "0.39" && avr.buildDate == "Jun 17 2026")
        let padded = MevoDevInfo.decode(FakeMevo.devInfo(["2.07    FSCOPE", "Apr  2 2018", "12:00:00"]))
        #expect(padded.version == "2.07" && padded.buildDate == "Apr 2 2018")
        #expect(MevoDevInfo.decode(FakeMevo.devInfo(["FSCOPE Jan 32 2020", "", ""])).buildDate == nil)
        var xi = [UInt8](repeating: 0, count: 99)
        xi.replaceSubrange(83 ..< 97, with: Array("0.38 FS Xi    ".utf8))
        #expect(MevoDevInfo.decode(xi).isXi)
    }

    @Test func textsLoseControlCharacters() {
        #expect(MevoMessage.text(Array("\n\rARMED\0".utf8)) == "ARMED")
        #expect(MevoMessage.text([0x0A] + Array("PROCESSED".utf8) + [0]) == "PROCESSED")
        #expect(MevoMessage.text([0, 1, 2]) == "")
    }

    @Test func dspStatusDecodesBatteryAndArmedState() throws {
        let frame = MevoFrame(
            destination: .app, source: .dsp, type: 0xAA,
            payload: FakeMevo.dspStatus(battery: 96, temperature: 31.5, externalPower: true, state: 6))
        guard case .dspStatus(let status) = try MevoMessage.decode(frame) else {
            Issue.record("not a DSP status"); return
        }
        #expect(
            status.batteryPercent == 96 && status.externalPower == true && status.temperatureC == 31.5 && status.isArmed
        )
        // The Gen2 layout keeps the state only.
        let gen2 = MevoFrame(
            destination: .app, source: .dsp, type: 0xAA, payload: [0x46, 0x02] + [UInt8](repeating: 0, count: 69))
        #expect(try MevoMessage.decode(gen2) == .dspStatus(MevoDspStatus(version: 0x46, state: 2)))
    }
}

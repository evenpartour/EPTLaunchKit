// Reference vectors dumped from ironsight (e03bca49, (c) 2026 Eric Thill, MIT; see
// THIRD-PARTY-ironsight.txt) by Tools/launchkit_vectors.rs, a harness written for this port: codec
// values, command encodings, fixture decodes, and transcripts of the Rust client run against
// `FakeDevice::mevo_plus()`. Every identity value in them is FakeDevice's made-up one.

import Foundation

@testable import EPTLaunchKit

struct Vectors: Decodable, Sendable {
    struct Codec: Decodable, Sendable {
        struct Float: Decodable, Sendable { var value: Double; var hex: String }
        struct Int24: Decodable, Sendable { var value: Int32; var hex: String }
        var float40: [Float]
        var int24: [Int24]
    }

    struct Command: Decodable, Sendable { var name: String; var hex: String }

    struct Fixture: Decodable, Sendable {
        var name: String
        var type: UInt8
        var payload: String
    }

    struct Transcript: Decodable, Sendable {
        struct Step: Decodable, Sendable {
            var poll: Int
            var tMs: Int
            var recv: String?
            var sent: [String]
            var event: String?
            var error: String?
        }

        struct Op: Decodable, Sendable {
            var poll: Int
            var op: String
            var mode: UInt8?
        }

        var name: String
        var about: String
        var polls: Int
        var result: String
        var ops: [Op]
        var steps: [Step]
    }

    var codec: Codec
    var commands: [Command]
    var fixtures: [Fixture]
    var transcripts: [Transcript]

    static let url = Bundle.module.url(
        forResource: "ironsight-vectors", withExtension: "json", subdirectory: "Fixtures")!

    private static let loaded = Result { try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)) }

    static var shared: Vectors {
        get throws { try loaded.get() }
    }

    func payload(_ name: String) -> [UInt8] {
        [UInt8](mevoHex: fixtures.first { $0.name == name }!.payload)!
    }

    func transcript(_ name: String) -> Transcript {
        transcripts.first { $0.name == name }!
    }

    /// The fixtures' decodes as ironsight serialised them (serde field names).
    static func decodedFixtures() throws -> [String: [String: Any]] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var out: [String: [String: Any]] = [:]
        for case let fixture as [String: Any] in root["fixtures"] as! [Any] {
            out[fixture["name"] as! String] = fixture["decoded"] as? [String: Any]
        }
        return out
    }
}

import Foundation
import Testing

@testable import EPTLaunchKit

/// The handshake's time sync sent at the start of a whole second (`MevoClient.timeSyncWallClock`):
/// the device takes whole seconds, so sent at once its clock starts up to a second behind.
@Suite("Mevo+ time sync on the second") struct MevoTimeSyncTests {
    /// ironsight's full session up to its time sync, then this client waits for the second.
    @Test func waitsForTheNextWholeSecond() throws {
        let transcript = try Vectors.shared.transcript("full_session")
        // 0.25 s into a second when the handshake starts.
        let base = 1_765_000_000.25
        var client = MevoClient(epoch: { 1_765_000_000 })
        client.timeSyncWallClock = { base + $0.seconds }
        client.handshake()
        var t = 0
        var steps = transcript.steps.makeIterator()
        var step = steps.next()
        // Replay until ironsight sends its time sync.
        while let current = step {
            if current.sent.contains(where: { try! MevoFrame(wire: [UInt8](mevoHex: $0)!).type == MevoType.timeSync }) {
                break
            }
            t = current.tMs
            if let recv = current.recv { client.receive(wire: [UInt8](mevoHex: recv)!, at: .milliseconds(t)) }
            _ = try client.poll(at: .milliseconds(t))
            client.outbox.removeAll()
            step = steps.next()
        }
        let syncStep = try #require(step)
        t = syncStep.tMs
        if let recv = syncStep.recv { client.receive(wire: [UInt8](mevoHex: recv)!, at: .milliseconds(t)) }
        _ = try client.poll(at: .milliseconds(t))
        // Where ironsight sends it, this client waits.
        #expect(!client.outbox.contains { $0.type == MevoType.timeSync })
        let wall = base + Double(t) / 1000
        let next = wall.rounded(.down) + 1
        let due = try #require(client.timeSyncDue)
        #expect(abs(due.seconds - Double(t) / 1000 - (next - wall)) < 0.000_001)
        // Not a moment early.
        _ = try client.poll(at: due - .milliseconds(1))
        #expect(!client.outbox.contains { $0.type == MevoType.timeSync })
        // Then once, carrying the second that has just begun.
        _ = try client.poll(at: due)
        let syncs = client.outbox.filter { $0.type == MevoType.timeSync }
        #expect(syncs.count == 1)
        let sent = try #require(syncs.first)
        let epoch = sent.payload[2 ..< 6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        #expect(epoch == UInt32(next))
        #expect(client.timeSyncDue == nil)
    }

    /// Without a wall clock the time sync goes at once, as ironsight sends it (the transcripts
    /// cover the bytes); nothing is ever due.
    @Test func atOnceByDefault() {
        var client = MevoClient()
        client.handshake()
        #expect(client.timeSyncDue == nil)
        #expect(client.timeSyncWallClock == nil)
        #expect(!MevoConnectionPolicy.standard.alignsTimeSyncToSecond)
    }
}

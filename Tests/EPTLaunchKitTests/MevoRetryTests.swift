import Foundation
import Network
import Synchronization
import Testing

@testable import EPTLaunchKit

/// A clock whose sleeps pass at once, moving its time on by the sleep.
private final class VirtualClock: MevoClock, Sendable {
    private let time = Mutex(Duration.zero)
    func now() -> Duration { time.withLock { $0 } }
    func sleep(for duration: Duration) async throws {
        time.withLock { $0 += duration }
        await Task.yield()
    }
}

/// A Mevo+ that's switched off: after five minutes of not reaching it, the reader tries only
/// every minute, not every 15 s all day; a new run (a settings change, live reading turned off and
/// on) starts again at once.
@Suite("Mevo+ slower retry", .timeLimit(.minutes(1)))
struct MevoRetryTests {
    @Test func theScheduleSlowsAfterFiveMinutesUnreached() {
        let policy = MevoConnectionPolicy.standard
        let off = MevoConnectionError.connectFailed("refused")
        #expect(policy.delay(after: off, failures: 0, unreached: .seconds(1)) == .seconds(1))
        #expect(policy.delay(after: off, failures: 20, unreached: .seconds(299)) == .seconds(15))
        #expect(policy.delay(after: off, failures: 20, unreached: .seconds(300)) == .seconds(60))
        #expect(policy.delay(after: .connectTimedOut, failures: 20, unreached: .seconds(900)) == .seconds(60))
        // A device that answers and then drops isn't off: the quick back-off stays.
        #expect(policy.delay(after: .silent, failures: 3, unreached: .seconds(900)) == .seconds(4))
        #expect(policy.delay(after: .inUseByAnotherApp, failures: 0, unreached: .seconds(900)) == .seconds(300))
    }

    /// Against a port nothing listens on, in virtual time.
    @Test func aRunAgainstNothingBacksOffToAMinute() async throws {
        // Port 1 (tcpmux): nothing listens there on a Mac, so connecting is refused.
        let port: UInt16 = 1
        let clock = VirtualClock()
        let connection = MevoConnection(clock: clock, armMemory: MevoVolatileArmMemory())
        let run = Task { await connection.run(host: "127.0.0.1", port: port) }
        var waits: [(at: Duration, wait: Duration)] = []
        for await event in connection.events {
            if case .waiting(let wait) = event {
                waits.append((clock.now(), wait))
                if waits.filter({ $0.wait == .seconds(60) }).count >= 3 { break }
            }
        }
        await connection.stop()
        run.cancel()
        await run.value

        let firstSlow = try #require(waits.firstIndex { $0.wait == .seconds(60) })
        #expect(waits[..<firstSlow].allSatisfy { $0.wait <= .seconds(15) })
        #expect(waits[firstSlow].at >= .seconds(300))
        #expect(waits[firstSlow...].allSatisfy { $0.wait == .seconds(60) })
        #expect(waits.first?.wait == .seconds(1))

        // A new run (the settings changed) tries again at once, with the quick back-off.
        let again = MevoConnection(clock: clock, armMemory: MevoVolatileArmMemory())
        let second = Task { await again.run(host: "127.0.0.1", port: port) }
        var first: Duration?
        for await event in again.events {
            if case .waiting(let wait) = event { first = wait; break }
        }
        await again.stop()
        second.cancel()
        await second.value
        #expect(first == .seconds(1))
    }
}

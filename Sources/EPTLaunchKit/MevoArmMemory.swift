// EPT LaunchKit. Not a port: ironsight has no memory of who armed the device.

import Foundation
import Synchronization

/// Remembers, per host, that this app armed the Mevo+ last and has not disarmed it cleanly since.
///
/// The device cannot say who armed it. If the app is killed while the Mevo+ is armed, or the
/// connection drops, the Mevo+ stays armed, and the next connect would otherwise take it for
/// another app's (such as FS Golf) and leave it alone. With this memory, a device we armed last is taken
/// back: disarmed, configured and armed again.
///
/// The memory can be wrong: if another app took the device over after we lost it and armed it
/// again, we take it back from that app. The host is the only key; nothing from the device (no
/// serial) is stored.
public protocol MevoArmMemory: Sendable {
    /// Whether this app armed the device at `host` last and has not disarmed it cleanly since.
    func armedByUs(host: String) -> Bool
    /// Records that this app armed (`true`) or cleanly disarmed (`false`) the device at `host`.
    func setArmedByUs(_ armed: Bool, host: String)
}

/// Kept in `UserDefaults` under `<keyPrefix><host>`.
public struct MevoDefaultsArmMemory: MevoArmMemory {
    /// The default key prefix.
    public static let defaultKeyPrefix = "EPTLaunchKit.armedByUs."

    private let suiteName: String?
    private let keyPrefix: String

    /// - Parameters:
    ///   - suiteName: The defaults suite; nil is the app's standard defaults.
    ///   - keyPrefix: Prepended to the host to make the key. An app that stored this memory under
    ///     another prefix before can pass it to keep what it remembered.
    public init(suiteName: String? = nil, keyPrefix: String = MevoDefaultsArmMemory.defaultKeyPrefix) {
        self.suiteName = suiteName
        self.keyPrefix = keyPrefix
    }

    private var defaults: UserDefaults { suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard }
    private func key(_ host: String) -> String { keyPrefix + host }

    public func armedByUs(host: String) -> Bool { defaults.bool(forKey: key(host)) }

    public func setArmedByUs(_ armed: Bool, host: String) {
        if armed { defaults.set(true, forKey: key(host)) } else { defaults.removeObject(forKey: key(host)) }
    }
}

/// Forgets everything when the process ends; for tests and previews.
public final class MevoVolatileArmMemory: MevoArmMemory {
    private let hosts = Mutex<Set<String>>([])

    /// - Parameter armedByUs: Hosts to start out remembering as armed by this app.
    public init(armedByUs: Set<String> = []) {
        hosts.withLock { $0 = armedByUs }
    }

    public func armedByUs(host: String) -> Bool { hosts.withLock { $0.contains(host) } }

    public func setArmedByUs(_ armed: Bool, host: String) {
        hosts.withLock { hosts in
            if armed { hosts.insert(host) } else { hosts.remove(host) }
        }
    }
}

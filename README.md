# EPT LaunchKit

[![CI](https://github.com/evenpartour/EPTLaunchKit/actions/workflows/ci.yml/badge.svg)](https://github.com/evenpartour/EPTLaunchKit/actions/workflows/ci.yml)

Swift library for FlightScope Mevo+ launch monitors (not affiliated with FlightScope).

EPT LaunchKit connects to a Mevo+ over its Wi-Fi network or via FlightScope's Strapless WiFi, runs the device's handshake, configures
it, arms it and streams shots: ball flight, club and spin results, as the device revises them.
It is written in Swift with no dependencies beyond Foundation, Network and os, for iOS 18, iPadOS 18,
macOS 15 and tvOS 18.

It is a Swift port of [ironsight](https://github.com/divotmaker/ironsight) by Eric Thill
(MIT OR Apache-2.0), the Rust client library for the Mevo+ protocol. The protocol knowledge is
ironsight's; this port is checked byte for byte against transcripts of ironsight's client, except
where it departs on purpose (`MevoTranscriptTests.departures`).

## Disclaimer

This project is not affiliated with or endorsed by FlightScope (Pty) Ltd. "Mevo" and
"FlightScope" are trademarks of their owner, used here only to say which device the library
works with.

## What the numbers are

EPT LaunchKit passes on what the Mevo+ itself sends, decoded but not corrected. It does not model
ball flight. Indoors, in limited-flight mode, the radar sees only the first few metres of flight.
So carry, total, curve, lateral and spin axis are the device's own estimates from the launch, and
club path, face and swing plane are its own reads.

They are not the numbers FlightScope's own app shows for the same shot. The app runs its own
ball-flight model, with temperature and other weather settings, and corrects the club data when
the camera tracks the shot (Fusion). Side by side on the same swings, the app's carry differed from
the device's by several yards on full swings, longer on the driver and shorter on full wedges. Its
club path and swing plane differed by a few degrees, by an amount that depends on the club.

Ball speed, launch angles and spin are the device's measurements, and they agree closely with the
app's. If your software needs ball flight accurate to the yard, start from those and plan to build
and validate your own flight model and club-data corrections on top, against a reference you trust.

## Tested hardware

| Device | Status |
| --- | --- |
| Mevo+, AVR firmware 0.39, limited-flight mode | Tested |
| Mevo+, AVR firmware 0.39, club-only mode (12) with no ball | Tested: each swing gives club speed, path, attack angle and swing plane |
| Mevo+, other detection modes (outdoor, indoor, putting, chipping) | Untested, experimental |
| Mevo+ Fusion and raw Fusion camera modes (need the Pro Package) | Untested, experimental |
| Mevo Gen2 | Untested, experimental |
| Xi | Untested. Its setup differs from the Mevo+ (ironsight supports it with its own steps), and those steps aren't ported yet, so for now the client stops at the handshake rather than send an Xi Mevo+ settings |

Reports from other hardware and firmware are welcome: open a
[device report](https://github.com/evenpartour/EPTLaunchKit/issues/new?template=device-report.yml).
A device moves to "Tested" only with a cleaned capture added as a test (see
[CONTRIBUTING.md](CONTRIBUTING.md#device-claims-need-evidence)).

## Detection modes

`MevoSettings(mode:)` takes a detection mode number; `MevoMode` names the known ones and
`MevoMode.named("club-only")` reads a name or a number. From ironsight's notes and a scan of modes
0–20 on a Mevo+ (AVR firmware 0.39):

| Mode | `MevoMode` | What it is | Status |
| --- | --- | --- | --- |
| 1 | `indoor` | Indoor, short flight | Untested |
| 3 | `putting` | Putting (max 30 m/s) | Untested |
| 4 | `shortIndoor4` | Listed by ironsight as "club swing only", but arms like putting (max 30 m/s, no club trigger) | Tested: not useful with no ball |
| 5 | `chipping` | Short game in FS Golf: chips and pitches, MaxVel 120 m/s | Seen: FS Golf's Short game arms it, and 15 wedge shots of 30–110 yd read normally; not yet armed by EPTLaunchKit |
| 8 | `fullOutdoor` | Outdoor in FS Golf: the ball flies freely | Untested |
| 9 | `limitedFlight` | Limited flight in FS Golf: nets and screens | Tested |
| 12 | `clubOnly` | Club swing only, for speed training with no ball | Tested |
| 6, 7, 13–20 | — | Arm exactly as 9 | Scanned only |

Modes 8, 11 and 12 arm with the club trigger on; the others with it off.

## Install

Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/evenpartour/EPTLaunchKit", from: "0.5.0"),
],
targets: [
    .target(name: "MyApp", dependencies: ["EPTLaunchKit"]),
]
```

Or in Xcode: File > Add Package Dependencies, and enter `https://github.com/evenpartour/EPTLaunchKit`.

Your app must be on the Mevo+'s Wi-Fi network. On iOS, add `NSLocalNetworkUsageDescription` to
your Info.plist.

## Quick start

```swift
import EPTLaunchKit

let connection = MevoConnection()

// Shots arrive as snapshots: one at "BALL TRIGGER", one per result revision (the Mevo+ sends an
// early estimate, then revises it), and a last one when the shot ends. Every snapshot of one
// shot has the same `id`.
let reader = Task {
    for await shot in connection.shots {
        if let flight = shot.flight {
            print("shot \(shot.number) rev \(shot.revision): ball \(flight.launchSpeed) m/s, carry \(flight.carryDistance) m")
        } else if let early = shot.early {
            print("shot \(shot.number) rev \(shot.revision): estimate \(early.ballVelocity) m/s")
        }
        if shot.state != .open { print("shot \(shot.number) ended: \(shot.state)") }
    }
}

// The Mevo+'s own access point serves the protocol on TCP port 5100.
let device = try await connection.connect(host: "192.0.2.10")
print("connected to \(device.modelName), AVR \(device.avrVersion ?? "?")")

// Limited flight (nets and screens), the ball 2.4 m from the device, both on one flat floor.
try await connection.configure(MevoSettings(mode: MevoMode.limitedFlight,
                                            radarCal: MevoRadarCal(rangeMM: 2438, heightMM: 0)))
try await connection.arm()

// … hit some shots …

await connection.disarm()   // disarms the device and closes the connection
await connection.finish()   // ends the streams
await reader.value
```

Values are in the device's units (metres, metres per second, degrees, rpm) and signs: lateral
directions (azimuth, sidespin, club path, face angle, spin axis) are positive to the **left** of
the target line seen from behind the ball.

To keep a session going with reconnects and back-off, call `run(host:settings:)` instead of the
individual steps, and `stop()` to end it. `events` reports progress (connecting, configured,
armed, statuses, disconnects) and log lines.

### When was the swing?

Each shot's `triggeredAt` is when its trigger text reached you; the text says how long before that
the device saw the swing ("BALL TRIGGER: 36 ms back, …"). `shot.impactAt` is the two together: the
swing on your own clock, to within the network's delay. It doesn't use the device's clock, which can
be a second off after the handshake. Key a camera's clip off it: the Mevo+ says *that* a swing
happened, and to roughly ±50 ms *when*.

### The club in hand

FS Golf tells the Mevo+ which kind of club the golfer holds: AVR param 0x16, −1 for its 300 g
training club, 0 for a driver or wood, 1 for an iron or hybrid, 2 for a wedge. Set
`MevoSettings.clubClass` to send it with the configuration, and call
`connection.configureClubClass(.iron)` when the golfer changes club: like FS Golf, it disarms,
writes the param alone and arms again. What the device does with it isn't documented. Left nil,
nothing is sent, as ironsight does.

### Another app is using the device

A Mevo+ that is already armed when you connect is normally in use by another app (such as FS
Golf). `connect` leaves it alone and throws `MevoConnectionError.inUseByAnotherApp`, unless this
app armed it last and lost it (remembered by `MevoArmMemory`), or you pass `takeOver: true` for a
user's explicit request.

### Is the camera tracking?

With Raw Fusion and the camera port's per-shot requests (`MevoGVPTrigger`, the expected tracks),
the camera answers each shot with a RESULT about 2 s later. It can stop without a word: one Mevo+
logged "Too few RAW files found" on every shot for about an hour and sent no RESULT, while the
radar's results came as usual. `MevoCameraTrackingMonitor` watches for that: tell it each TRIGGER
sent and each camera message received, poll it, and it reports every shot as tracked or not.

Raw Fusion needs one camera restart after it is configured: without it, one Mevo+ (AVR 0.39) tracked
none of 33 shots, and with it the next 3 of 3. The library does this itself when it sends Raw Fusion
after the warm-up.

To try to bring back a camera that stopped tracking later, call `connection.restartCamera()`. It
disarms, sends camera states 0 and 3 around the camera configuration, and arms again. That use rests
on one observed recovery and isn't proven; [docs/protocol-notes.md](docs/protocol-notes.md) has what
was seen.

### Lower levels

- `MevoClient` is the protocol state machine, with no I/O and no clock: feed it frames, poll it,
  send what it queues. Use it to drive another transport or to test in virtual time.
- `MevoShotAssembler` groups received messages into shots, keeping every revision.
- `MevoFrame`, `MevoFrameSplitter`, `MevoCodec`, `MevoCommand` and `MevoMessage` are the wire
  format and messages.
- `MevoRawFrame` (`MevoConnection(captureFrames: true)`) records every frame as it arrives.
- `MevoGVPSplitter` and `MevoMJPEGParser` parse the camera's side services (ports 1258 and 8080).
  `MevoGVPMessage` decodes the camera port's messages: the per-shot TRIGGER, CONFIG and expected
  tracks FS Golf sends (`MevoGVPTrigger`, `MevoGVPConfig`, `MevoGVPExpectedTrack`, each with the
  bytes to send), and the camera's STATUS, LOG, RESULT (its ball and club points) and
  MT_VIDEO_AVAILABLE.
- [docs/protocol-notes.md](docs/protocol-notes.md) records what has been observed beyond what the
  library models, such as how FS Golf sets up a Mevo+ for Raw Fusion.

## Privacy

Frames that can identify the device, its owner's network or the host are never kept: status
(hardware IDs), device and product info (serial number), the Wi-Fi configuration (network name and
password, which the handshake must request), Wi-Fi scans, calibration, the sensor activation
certificate and the time sync. Their payloads are dropped as soon as they are decoded to the little
the session needs (a version number, a firmware tag), so they never reach logs, streams, shot
records or raw frame captures. The Wi-Fi frame is not decoded at all.

## Responsible use

This project exists solely to enable interoperability between the FlightScope Mevo+ and
third-party software. As with ironsight:

**It must not be used to:**

- circumvent licensing or subscription requirements on FlightScope products;
- unlock paid features (Pro Package, Fusion tracking, etc.) without purchase;
- bypass any access controls on FlightScope software or services.

The sensor activation exchange is not decoded, forged or tampered with. Issues or pull requests
proposing circumvention of licensing will be closed.

## Development

```sh
swift build
swift test
```

The tests need no device: they run the client against ironsight's reference vectors and
transcripts (`Tests/EPTLaunchKitTests/Fixtures/ironsight-vectors.json`), and the connection
against a fake Mevo+ over loopback. `Tools/launchkit_vectors.rs` regenerates the vectors from an
ironsight checkout; see the comment at its top.

Before you push, the same checks CI runs:

```sh
swift build -Xswiftc -warnings-as-errors
swift test -Xswiftc -warnings-as-errors
swift format lint --strict --recursive Sources Tests
Tools/privacy-scan.sh
```

## Contributing

Contributions are welcome, from golfers who code as much as from developers. Read
[CONTRIBUTING.md](CONTRIBUTING.md) first: open an issue before a big change, sign off your commits
(`git commit -s`), and keep personal data out. Everyone taking part follows the
[Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately, as
[SECURITY.md](SECURITY.md) explains.

## Licence

Licensed under either of

- MIT licence ([LICENSE-MIT](LICENSE-MIT))
- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))

at your option, like ironsight. See [NOTICE](NOTICE) and
[THIRD-PARTY-ironsight.txt](THIRD-PARTY-ironsight.txt) for ironsight's notices.

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in
the work by you, as defined in the Apache-2.0 licence, shall be dual-licensed as above, without
any additional terms or conditions.

# Changelog

## 0.5.1 (2026-12-27)

- **Raw Fusion's camera tracks shots.** The Raw Fusion configuration after the warm-up is now sent as a camera restart:
  the camera is stopped, configured and started. Configured over the running standard camera, as before, it said it was
  running but tracked nothing ("Failed to open the header" on every shot). It takes about 3 s more.
- **A camera that refuses to stop still gets Raw Fusion.** In that restart after the warm-up, a refused camera state 0
  goes straight on to the configuration and camera start; it used to end the restart there, and the Mevo+ armed without
  Raw Fusion. `restartCamera(_:)` asked for by the app still stops at a refusal.
- Protocol notes: AVR param 0x07 (38474) turns on the ball's radar points (0xEC); the library still writes it only through
  `MevoSettings.extraParams`.

## 0.5.0 (2026-12-12)

- `MevoClubClass` and `MevoSettings.clubClass`: the kind of club in hand, AVR param 0x16 (−1 for
  FS Golf's 300 g training club, 0 driver and woods, 1 irons and hybrids, 2 wedges), as FS Golf
  writes it on every configuration of a Mevo+. Nil by default, which writes nothing, as before.
- `MevoClient.configureClubClass(_:)` and `MevoConnection.configureClubClass(_:)`: a club change as
  FS Golf makes it: disarm, the param alone (gate, write, commit, no mode or radar cal), then arm
  again. `run` keeps the club class across reconnects. A change asked for between a shot's trigger
  and its PROCESSED waits for the shot to finish; it used to take PROCESSED for itself, so the shot
  never finished and the session ended 30 s later.
- `MevoGVPMessage`: the camera port's (1258) messages as FS Golf and a Mevo+ (AVR 0.39, Raw Fusion)
  exchange them, decoded. From the app, per shot: `MevoGVPTrigger` (from the radar's trigger text:
  FS Golf sends its "at Epoch" time), `MevoGVPConfig` and `MevoGVPExpectedTrack` (ball and club),
  each with the bytes to send. From the camera: `MevoGVPStatus`, `MevoGVPLog`, `MevoGVPResult` (the
  ball and club points it found) and `MevoGVPVideoAvailable`. These are ordinary shot requests, the
  same FS Golf makes; nothing on this port touches identity or licensing.
- [docs/protocol-notes.md](docs/protocol-notes.md): protocol observations beyond what the library
  models. The first is FS Golf's Raw Fusion setup of a Mevo+ (AVR 0.39): the AVR params it writes
  and in what order, its radar calibration, and how its camera setup differs from ironsight's. Its
  Raw Fusion configuration is `MevoCamConfig.rawFusion` byte for byte, which a test now pins. The
  library's own sequence is unchanged.
- Documented: `MevoClubResult.swingPlaneHorizontal` and `swingPlaneVertical` are what FS Golf calls
  Swing H and Swing V, and FS Golf shows them as they are for a swing with no ball (with a ball and
  Raw Fusion camera tracking it shows its own). On a Mevo+ the club path is Swing H + attack angle ÷
  tan(Swing V), within 0.03° on 95% of 484 club results; a test pins the layout and the relation.
- `MevoCameraTrackingMonitor`: tells when the Mevo+ camera stops tracking shots. Each TRIGGER is
  reported tracked when its RESULT comes, or not when the camera logs "Too few RAW files found"
  (`MevoGVPLog.isTooFewRawFiles`) or no RESULT comes within 6 s; `isTracking` says how the latest
  shot went. One Mevo+ in Raw Fusion stopped tracking for about an hour this way. It only detects;
  `restartCamera` (below) is an unproven way to bring the camera back.
- `MevoCameraState` and `sendCameraState(_:)` on `MevoClient` and `MevoConnection`: camera state N
  to the Pi (0x81 `[01 NN]`), such as the 0 FS Golf sends around its configurations and arms and the
  3 it sends after its camera configuration. What the states mean isn't known.
- `restartCamera` on `MevoClient` and `MevoConnection`: a camera restart after FS Golf's cold start,
  which once brought back a camera that had stopped tracking shots. After any shot in progress it
  disarms, sends camera state 0 three times a second apart, the camera configuration and camera
  state 3, then arms again. A refused or unanswered step is a warning, as for a camera configuration.
  From one observed recovery: not proven to work, and not yet tried on a device.

## 0.4.0 (2026-12-08)

- `MevoFlightPath`: where the ball is during its flight, from the trajectory polynomials of a full
  result (0xD4), in metres with the side positive **right** (the device's is positive left):
  `position(at:)`, `landing`, `apex`, `points(count:)` and `forwardFraction(at:)`. Nil for a model
  failure, a ball that didn't fly, or a path that doesn't land within 1 m or 5% of the carry. On a
  Mevo+ it landed within 3 cm of the device's own landing spot.
- `MevoClubResult.pathMeasured`: flag bit 0x2000, set when the club's path and attack angle were
  measured (clear on a slow chip, where both read 0 and FS Golf shows "-").
- `MevoShotNumbers` and `MevoShotRecord.numbers`: a shot's numbers as a golfer reads them, in FS
  Golf's units (mph, yards, feet) and signs, directions positive **right** (the device's are positive
  left). Ball, flight, spin and club numbers, curve, descent angle, face to path and spin loft (the 3D
  angle, which matched FS Golf's within 0.12° on 232 shots); `isEstimated` when only the early 0xE8
  result was usable. A value the device didn't measure is nil, never 0.
- `MevoConnectionPolicy.alignsTimeSyncToSecond` and `MevoClient.timeSyncWallClock`: send the
  handshake's time sync at the start of a whole second, so the device's clock starts within the
  link's latency of the host's instead of up to a second behind (it takes whole seconds). Off by
  default, which keeps ironsight's behaviour.

## 0.3.0 (2026-12-08)

- `MevoLowPoint` and `MevoClubResult.lowPoint(clubLengthInches:)`: the swing's low point, which
  the Mevo+ doesn't send, from the attack angle, the vertical swing plane and the club's length, as
  FS Golf works it out (R = 0.5 × length + 23.4 in). Nil when the swing plane reads outside 20–90°.

## 0.2.0 (2026-12-07)

- `MevoSettings.extraParams`: further INT24 AVR params written after the usual three on each
  configuration, for experiments (it found that param 0x08 turns the club trigger on). Empty by
  default, so nothing changes unless it's set.
- A raw frame's ack or refusal names the command type that was sent (0xB0 for the arm), not the
  device's copy with its top bit cleared (0x30).
- `MevoShotRecord.triggerLead` and `impactAt`: how long before the trigger text arrived the device
  saw the swing ("BALL TRIGGER: 36 ms back, …"), and so when the swing was on the caller's clock,
  without the device's own clock (a second off after a whole-second time sync). For keying video off
  the launch monitor.
- **Club-only is mode 12, not 4.** `MevoMode.clubOnly` was ironsight's 4, which on a Mevo+ (AVR 0.39)
  arms like putting with the club trigger off, so no-ball swings were missed. Mode 12 arms with the
  club trigger on. Mode 4 stays available as `MevoMode.shortIndoor4`.
- A "CLUB TRIGGER" text now starts a shot, like "BALL TRIGGER": the client reports `trigger` and the
  assembler opens a club-only shot that completes with the club result. `MevoType.clubTriggerNotice`
  (0x36), the empty frame before a trigger, is named.
- `MevoSpinResult.isMeasured`: whether the device measured the spin (`pmSpinConfidence` ≥ 200)
  or reported an estimate from launch (`launchSpin`). On one Mevo+ indoors, 76 of 92 shots, and 18
  of 20 chips, were estimates. `pmSpinConfidence` and `launchSpin` are documented as found.
- The default hitting surface height is 0, not 25 mm: `MevoSettings()` and the README now send a
  ball on the same flat surface as the device, which FS Golf sends as 0. 25 mm (1 in) was ironsight's
  default and told the Mevo+ the ball sat an inch higher than it does on a level setup. The Mevo+
  manual allows up to 3 in (76 mm) and never a negative height; `MevoRadarCal.heightMM` says so.
- A refused arm is tried again after half a second (`MevoSeq.armRetryInterval`), not at once: a
  Mevo+ refuses the arm while it settles after a configuration or camera change, and trying at once
  made about 100 refusals in a few seconds. The `arm_refused` transcript is no longer replayed, since
  ironsight retries at once; a client test covers the wait.
- visionOS dropped from the supported platforms: the package supports iOS 18, macOS 15 and tvOS 18.
  Swift Package Manager may still build it for visionOS, but nobody tests it there.
- Contribution docs: CONTRIBUTING.md, a Code of Conduct (Contributor Covenant 2.1), SECURITY.md,
  issue and pull request templates.
- CI checks on every pull request: build and test with warnings as errors, iOS and tvOS builds,
  API compatibility with the last release, formatting (`swift format`, config in `.swift-format`),
  a privacy scan (`Tools/privacy-scan.sh`) and a sign-off (DCO) check (`Tools/dco-check.sh`).
- The code is formatted with `swift format` (layout only, no behaviour change).

## 0.1.0 (2026-12-06)

First release: a Swift port of [ironsight](https://github.com/divotmaker/ironsight)'s Mevo+ client
(commit e03bca49), extracted from an app where it has been used with a Mevo+ on AVR firmware 0.39.

- Wire format: frame stuffing and checksums, a frame splitter for TCP streams, the INT16, INT24,
  UINT32 and FLOAT40 codecs.
- Messages: every command the client sends, decodes of status, acknowledgements, device info,
  camera configuration, flight (0xD4, 0xE8), club (0xED) and spin (0xEF) results.
- `MevoClient`: a clock-free, I/O-free state machine for the handshake, AVR configuration, camera
  configuration (standard, Fusion and raw Fusion presets after a 15 s warm-up), arming, keepalives,
  shot handling with re-arm, and disarm. Checked byte for byte against transcripts of ironsight.
- `MevoConnection`: an actor over Network.framework with connect, configure, arm and disarm
  steps, or a supervised `run` with reconnects and back-off; shots as an `AsyncStream` with a
  snapshot per result revision.
- Detection modes by name, club-only shots (club data with no ball trigger).
- `MevoArmMemory`: takes back a device this app armed and lost, leaves another app's alone.
- `MevoRawFrame`: every received frame, identity payloads withheld.
- Parsers for the camera's GVP JSON service (port 1258) and MJPEG stream (port 8080).
- Privacy: identity frames (serial, Wi-Fi name and password, certificates, host clock) are never
  kept, logged or published.

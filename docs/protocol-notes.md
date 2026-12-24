# Protocol notes

What has been observed about the Mevo+ protocol beyond what this library models, so that others can
build on it. Each note says what was seen, on which device and firmware, and how sure it is. Nothing
here is something the library does unless it says so.

## FS Golf's Raw Fusion setup of a Mevo+

Seen on one Mevo+ (AVR firmware 0.39, camera software GVP 1.25) with the Pro Package, by recording
every frame between FS Golf and the device over one session: about 250 shots in limited flight
(mode 9), chipping (mode 5, FS Golf's short game) and club-only (mode 12, its Swing Training with no
ball), with Raw Fusion on. The configuration and the camera setup that
follow FS Golf's handshake differ from ironsight's, as below.

### The AVR configuration

FS Golf uses the same pattern as this library: the config gate (0xB0 `[01 00]`), then each write
(a param, the mode or the radar cal) followed by another 0xB0 `[01 00]` to commit it. It writes
more params, some of them twice. A full configuration at connect, in order:

0x01, 0x27, mode, radar cal, 0x07, 0x08, 0x0F, 0x16, 0x06, 0x25, 0x28, 0x29, 0x26, 0x28, 0x07, mode,
0x25, 0x01, 0x08, radar cal, radar cal, 0x07.

A mode change writes a shorter list: some of the params, the radar cal and the mode.

| Param | Type | FS Golf's value | This library |
| --- | --- | --- | --- |
| 0x01 | INT24 | 0 | not written |
| 0x06 | INT24 | 0 | `ballType`, 0 (standard ball) |
| 0x07 | INT24 | 38472 or 38474, the last one 38474 in every session seen; see below | only through `extraParams` |
| 0x08 | INT24 | 1 | only through `extraParams` |
| 0x0F | FLOAT40 | 0.6 | `trackFraction`, 1.0 |
| 0x16 | INT24 | the club in hand: −1 its 300 g training club, 0 driver and woods, 1 irons and hybrids, 2 wedges | not written |
| 0x25 | INT24 | 257 (0x0101) | not written |
| 0x26 | FLOAT40 | 0.0 | `teeHeightM`, 0.0381 |
| 0x27 | FLOAT40 | 18.0 | not written |
| 0x28 | FLOAT40 | 1.0 | not written |
| 0x29 | FLOAT40 | 0.0 | not written |

**0x07 turns on the ball's radar points (0xEC).** On one Mevo+ (AVR 0.39, 2026-12-23) with no FS Golf session
since it was switched on, 59 shots in a row came without a single 0xEC message; with 0x07 = 38474 written, all of
the next 33 had them. The device keeps the value until it is switched off, so a session after FS Golf's has them
without writing it. What else the number does isn't known. The points are needed to tell the camera where to look
(its expected tracks on port 1258).

Every value but 0x07's and 0x16's was the same in every configuration of the session, in all three
modes. When the golfer picks another club, FS Golf disarms, writes 0x16 alone (gate, write, commit)
and arms again; the device usually took that arm 0.3 to 4 s later, after up to two refusals
(0x94).

The radar calibration (0xA4) carries the ball's distance from the device as set in FS Golf, and a
hitting surface height of 0 in every configuration seen (2445 mm in limited flight and 2430 mm in
chipping for most of the session).

### The camera

- **Raw Fusion:** the 0x82 configuration FS Golf sends is ironsight's raw Fusion preset
  (`MevoCamConfig.rawFusion`) byte for byte: 640×480 at 180 fps, raw camera mode 7, Fusion on. A
  test pins it. The Pi's readback (0x83) sometimes reports exposure 0 where −5 was sent.
- **No 15 s warm-up:** FS Golf sends Raw Fusion directly, or a 1024×768 configuration and Raw
  Fusion a fraction of a second after it; it never waited ironsight's 15 s
  (`MevoConnectionPolicy.cameraWarmup` set to zero comes close). It also sends the
  1024×768 one for the camera view on its setup screen, and Raw Fusion again after it. That
  configuration is not `MevoCamConfig.warmup`: JPEG quality 20, 20 fps, streaming at 20 fps, a ring
  buffer of 3000 ms before the trigger and 1000 ms after, a raw shutter speed of 0 and every other
  raw-camera field −1.
- **Camera start:** after the readback FS Golf sends camera state (0x81) `[01 03]`, twice, where
  this library sends `[01 01]`, then PI param 0x02 = 0, three times, where this library sends 10.
- **Raw Fusion needs a restart.** Configured over the running standard camera, without stopping it first, the camera
  answers and says it runs, but every shot ends in the camera logs "Failed to open the header" and "Failed to parse
  header.32k", with no `RESULT`: 0 of 33 shots on 2026-12-23. After `restartCamera()` (camera state 0 three times, the
  configuration, camera state 3) the camera logs "Setting preview timer to 500ms interval" about 14 s later, its memory
  use falls by about 40 MB, as with FS Golf, and it tracked the next 3 of 3. It holds until the device is switched off.
  This library now sends Raw Fusion as a restart.
- **Camera state polls:** around each configuration and arm FS Golf sends 0x81 `[01 00]`, often
  several in a row. The Pi acks each and answers with a 0x81 of its own, `[01 01]` or `[01 00]`.
  What the states mean is not known. `MevoConnection.sendCameraState(_:)` sends one.
- **The camera's port 1258:** FS Golf opens it right after the handshake, sends `CONFIG_REQUEST` and
  a `CONFIG`, and talks to it on every shot.

This library otherwise sends ironsight's sequence; it sends camera states 0 and 3 only in a restart or
when asked (`sendCameraState(_:)`). These notes are for anyone matching FS Golf more closely.

## Why the camera matters for club data

Seen in the same session. FS Golf's club data comes from two places, and which one depends on the
camera:

- **When the camera tracked the shot** (a `RESULT` arrived on port 1258), FS Golf shows its own
  swing direction, swing plane, attack angle, club path and face, not the device's. They differed from
  the device's own reads (0xED) by an amount that depends on the club, root mean square over the
  session: swing plane by about 2.9° on a 5-iron and 7.9° on the driver, club path by 2.5–2.8° on
  irons and 1.0° on the driver. The spin axis and lateral follow: on the 5-iron, the device's spin
  axis was 6.1° from FS Golf's and its lateral 12.7 yd.
- **When it didn't** (no `RESULT`, or a camera `LOG` saying too few raw files were found), FS Golf
  showed the device's own numbers, to within rounding.
- **Tracking can stop mid-session** with no setting change: a run of shots
  got no `RESULT` while the radar kept reporting.
- **Getting it back looked like a camera restart.** Through that outage the camera's memory (the
  used/total MB in its `LOG` lines) stayed at 357–360 MB between shots, against 290–320 MB while
  tracking, and FS Golf reconnecting three times didn't change it. When FS Golf started cold, it
  sent camera state 0 (0x81) repeatedly, then the Raw Fusion configuration (0x82) and camera state
  3; memory fell from 376 to 274 MB within half a second and the next shot was tracked. One recovery,
  so a lead rather than a rule; a memory floor that stays high may also warn before tracking fails.

  In detail, counting from its first camera state 0: FS Golf sent it eight times in 0.2 s while the
  device was armed, disarmed the device, and sent it again 0.4, 0.9 and 1.9 s in, with one camera
  state 3 and PI param 0x02 = 0 between. The device refused the arm four times and took it 4.7 s in.
  Armed, FS Golf sent the Raw Fusion configuration with its readback, then camera state 3 twice; the
  Pi answered both with camera state 0, where it otherwise answered 1. Over the next 3 s FS Golf
  repeated the configuration, camera state 3 and param 0x02 = 0 several times. The memory fell in
  the half second after the first Raw Fusion configuration.

  `MevoConnection.restartCamera()` replays a simpler form of it: disarmed throughout, camera state 0
  three times a second apart, the session's camera configuration with its readback, camera state 3,
  then the arm. It works on a device after a Raw Fusion setup (see "The camera"); it has not been tried on
  a camera that had stopped tracking.

So the device's 0xED numbers alone are not what FS Golf shows on tracked shots, and nothing in the
radar's messages was seen to say whether a shot was tracked: port 1258 does. Anyone who may later want to
compare or recompute club data should keep the camera port's messages with each shot. Shots recorded
without them can't be told apart.

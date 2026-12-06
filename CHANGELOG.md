# Changelog

## Unreleased

- visionOS dropped from the supported platforms: the package supports iOS 18, macOS 15 and tvOS 18.
  Swift Package Manager may still build it for visionOS, but nobody tests it there.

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

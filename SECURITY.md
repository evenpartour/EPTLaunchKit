# Security

## Reporting a problem

Please **don't open a public issue** for a security problem. Report it privately instead:

1. Go to the repository's **Security** tab on GitHub.
2. Click **Report a vulnerability**.
3. Describe the problem and how to reproduce it. A failing test or a short (cleaned) capture
   helps a lot.

Only the maintainer sees the report. You'll get a reply as soon as possible, and credit in the
fix's changelog entry if you'd like it.

## What counts

Anything where the library could hurt the person using it or their device, for example:

- a way the library could leak a device's Wi-Fi name or password, its serial number, or other
  identity data into logs, streams, shot records or raw frame captures;
- a crash, hang or runaway memory use caused by malformed or hostile frames from the network
  (the library talks to whatever answers on the Wi-Fi network);
- anything that would let another device on the network control a Mevo+ through an app using the
  library without the user knowing.

Ordinary bugs (wrong numbers, a missed shot) are not security problems: open a
[bug report](https://github.com/evenpartour/EPTLaunchKit/issues/new?template=bug.yml).

Ways around FlightScope's licensing or paid features are out of scope; see "Responsible use" in
the [README](README.md#responsible-use).

## Supported versions

Fixes go into the latest 0.x release only. Please update to it before reporting.

| Version | Supported |
| --- | --- |
| Latest 0.x release | Yes |
| Older releases | No |

# Contributing to EPT LaunchKit

## Welcome

Thanks for wanting to help. You don't need to be a professional developer: if you know some code
and love golf, you're exactly who this project is for. This page tells you how to make a change,
what the automatic checks look for, and how to fix them when they complain.

Questions are fine. Open an issue and ask.

Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md): be kind, be patient.

## Ways to help

- **Device reports.** Tried the library with a Mevo+, a Mevo Gen2, an Xi or a firmware version
  the [README's table](README.md#tested-hardware) doesn't list? Open a
  [device report](https://github.com/evenpartour/EPTLaunchKit/issues/new?template=device-report.yml),
  whether it worked or not. This is the most useful thing you can do.
- **Bug reports.** Something wrong or crashing? Open a
  [bug report](https://github.com/evenpartour/EPTLaunchKit/issues/new?template=bug.yml).
- **Ideas.** Want a feature? Open a
  [feature request](https://github.com/evenpartour/EPTLaunchKit/issues/new?template=feature.yml).
- **Code and docs.** Fix a bug, add a test, make the README clearer.

## Before you start

**For anything bigger than a small fix, open an issue first** and say what you'd like to do. A
maintainer will reply, and you'll know the idea is welcome before you spend an evening on it.

Typos, broken links, a missing test or a one-line bug fix: just send the pull request.

Keep each pull request to **one thing**. Small pull requests are reviewed quickly; big ones wait.
A bug fix comes with a test that fails without the fix.

## Making a change

You need a Mac with Xcode 26 or newer (Swift 6.3 or newer).

1. **Fork** the repository on GitHub (the Fork button, top right), then get your copy:

   ```sh
   git clone https://github.com/YOUR-NAME/EPTLaunchKit.git
   cd EPTLaunchKit
   ```

2. **Turn on automatic sign-off once** (see [Sign-off](#sign-off) for what it is):

   ```sh
   git config core.hooksPath Tools/hooks
   ```

3. **Make a branch** for your change:

   ```sh
   git switch -c fix-spin-axis
   ```

4. **Change the code**, then build and run the tests. No device is needed for the tests.

   ```sh
   swift build -Xswiftc -warnings-as-errors
   swift test -Xswiftc -warnings-as-errors
   ```

5. **Tidy up before you push**: format the code, scan for personal data, and add a line to
   `CHANGELOG.md` (see [Versions and the changelog](#versions-and-the-changelog)).

   ```sh
   swift format --in-place --recursive Sources Tests
   Tools/privacy-scan.sh
   ```

6. **Commit and push**, then open a pull request on GitHub (it offers a button after you push):

   ```sh
   git commit -s -m "Fix the spin axis sign for left-handed players"
   git push -u origin fix-spin-axis
   ```

   The pull request form has a short checklist. Fill it in, and link the issue
   (write `Fixes #12`).

## Sign-off

Every commit needs a line like this at the end of its message:

```
Signed-off-by: Your Name <you@example.com>
```

It means you agree to the [Developer Certificate of Origin](https://developercertificate.org):
in short, you wrote the change (or have the right to send it) and you're happy for it to be
shared under the project's licence. The email must be the same as the commit's author email
(`git config user.email`).

Ways to add it:

- **Each time:** `git commit -s` adds the line for you.
- **Automatically, from the command line:** run this once in your copy of the repository, and
  every commit gets the line:

  ```sh
  git config core.hooksPath Tools/hooks
  ```

  (It uses the small script `Tools/hooks/prepare-commit-msg`.)
- **Automatically, in VS Code:** Settings, search for "Always Sign Off", and tick
  **Git: Always Sign Off**.
- **Editing on GitHub's website:** the repository signs off web edits for you, with your
  GitHub email.

**Forgot?** The "Sign-off (DCO)" check will fail and tell you. To fix it:

```sh
# only the last commit
git commit --amend --no-edit -s
git push --force-with-lease

# several commits
git fetch origin
git rebase --signoff origin/main
git push --force-with-lease
```

## What the checks do

When you open a pull request, GitHub runs these checks. All must be green before it can be
merged. Click **Details** next to a red one to see what went wrong; the last lines say how to
fix it.

| Check | What it does | How to fix it |
| --- | --- | --- |
| **Build and test** | Builds the library and runs every test on macOS. Warnings count as errors. It also runs the next two, each as its own step. | Run `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors`, fix what they print. |
| **Build for iOS**, **Build for tvOS** | Builds the library for iPhone/iPad and Apple TV. | Usually macOS-only code. Wrap it in `#if os(macOS)` or use something every platform has. |
| **Build and test**: the public API | Compares the public API (the names and types apps use) with the last release, so apps don't break by surprise. | Keep the old names and add new ones beside them. If the break is on purpose, add a line starting with `**Breaking**` under `## Unreleased` in `CHANGELOG.md`. |
| **Build and test**: formatting | Checks the code is laid out the project's way (rules in `.swift-format`). | Run `swift format --in-place --recursive Sources Tests` and commit the result. |
| **Privacy scan** | Looks for personal data: IP addresses, MAC addresses, emails, Wi-Fi names and passwords. | Replace each one it lists with a made-up value (see [Personal data](#no-personal-data)). Run `Tools/privacy-scan.sh` to check. |
| **Sign-off (DCO)** | Checks every commit has a `Signed-off-by:` line matching its author. | See [Sign-off](#sign-off) above. |

Stuck on a check? Say so in the pull request. Someone will help.

## Review and merge

- A maintainer reviews every pull request. **One approval** and green checks, and it can be
  merged.
- Reviews may ask for changes. Push more commits to the same branch; there's no need to open a
  new pull request.
- Pull requests are **squash-merged**: all your commits become one on `main`, with the pull
  request's title as its message. So don't worry about tidy commit history, but do give the pull
  request a clear title.

## Responsible use

This project exists only to let the FlightScope Mevo+ work with other software. As with
ironsight, pull requests and issues that would:

- get around licensing or subscription requirements on FlightScope products,
- unlock paid features (the Pro Package, Fusion tracking and so on) without buying them, or
- bypass any access control on FlightScope software or services

will be closed. The sensor activation exchange is not decoded, forged or tampered with.

## No personal data

Never commit anything that identifies a person, a device or a home network, in code, tests,
fixtures, docs or comments:

- device serial numbers;
- Wi-Fi network names and passwords;
- IP addresses, other than `127.0.0.1` (this computer) and the documentation range `192.0.2.x`
  for a made-up device;
- MAC addresses and email addresses;
- real captures that haven't been cleaned.

**Cleaning a capture** means replacing the serial, Wi-Fi name and password, IP addresses and any
other identifying bytes with made-up values (such as `TEST-SERIAL-01`) before you add it. The
library's own raw frame capture (`MevoConnection(captureFrames: true)`) already withholds the
identity frames; check the rest by eye.

`Tools/privacy-scan.sh` catches the common cases, and CI runs it on every pull request, but it
can't catch everything. You are responsible for what you commit.

## Device claims need evidence

The README's [tested hardware](README.md#tested-hardware) table only says "Tested" when there's
proof in the repository:

- To mark a device, firmware or mode as tested, add a **cleaned capture** from it as a test that
  passes.
- Without one, it stays "Untested" or "Untested, experimental", even if it worked for you. Your
  device report is still very welcome: it tells others it's worth trying.

## Versions and the changelog

The project uses [semantic versioning](https://semver.org): version numbers are
MAJOR.MINOR.PATCH.

- While the version starts with **0.**, a **minor** release (0.1 to 0.2) may break the public API.
  It must say so in the changelog. A patch release (0.1.0 to 0.1.1) never does.
- **Every pull request adds a line to `CHANGELOG.md` under `## Unreleased`**, saying in plain
  words what changed for someone using the library. (If there's no `## Unreleased` heading at
  the top, add one.)
- A change that breaks existing code starts its line with `**Breaking**` and says what users
  should do instead.

The maintainer picks the version number and tags the release.

## Licence of your contributions

EPT LaunchKit is licensed under MIT OR Apache-2.0, at the user's option. Under
[GitHub's terms of service](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service#6-contributions-under-repository-license)
("inbound = outbound"), and as the README says, anything you contribute is licensed the same way:
MIT OR Apache-2.0, without any additional terms or conditions. You keep the copyright to your
work. The sign-off line confirms you have the right to contribute it.

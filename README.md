# devicectl-doctor

Says why your iPhone does not connect to Xcode or `devicectl`, and what to do next. It usually takes a second or two.

```
$ devicectl-doctor --redact --device <name>
iPhone 15 Pro, iOS 26.0

Most likely cause: Connection
  The iPhone is paired, but devicectl cannot reach it by cable or network: it may be off, asleep, or on another Wi-Fi.
  Next: Unlock it and connect it with a data cable. For wireless use, put it on the same Wi-Fi as the Mac.
  Guide: https://getquare.com/guides/devices/device-not-showing-in-xcode/?utm_source=devicectl-doctor

Passed: Xcode, devicectl, Device list, Pairing and trust, iOS vs Xcode.
Not checked: Developer Mode, Lock, Developer disk image.
Other devices, not diagnosed: 2. Pick one with --device <name>.
Took 0.3 s.
```

## Install

Needs macOS 13 or later and Xcode 15 or later, selected with `xcode-select`.

```
brew install miguelangelxramirez/tap/devicectl-doctor
```

Or from a checkout: `swift build -c release`, then run `.build/release/devicectl-doctor`.

## What it checks

In this order; the first one that fails is reported as the most likely cause.

1. Xcode: which one `xcode-select` points to, and whether it includes `devicectl`
2. `devicectl`: whether it answers
3. Device list: whether your iPhone is on it, or only visible on USB
4. Pairing and trust
5. Connection: cable or network, and whether the iPhone really answers
6. Developer Mode
7. Lock
8. iOS version against Xcode's SDK
9. Developer disk image, on the iPhone and on the Mac

With several devices it diagnoses one: the one on the cable first, then iPhones before iPads, then the one that is reachable, then the last one connected. Use `--device` to choose.

## Options and exit codes

`--device <name>`, `--json`, `--redact`, `--verbose`, `--timeout <seconds>` (per `devicectl` call, 5 to 120, 10 by default).

| Code | Meaning |
| --- | --- |
| 0 | No blocking problem (there may be a warning, such as a locked iPhone) |
| 1 | Problem found |
| 2 | No problem found, but something could not be checked |
| 64 | Wrong usage |

Posting in a forum? Use `--json` or `--redact`: neither includes device names, UDIDs, ECIDs or serial numbers. The default text shows device names.

## What it does not do

- It changes nothing: no pairing, no mounting, no settings, no `sudo`. It sends nothing over the internet. `devicectl` itself does talk to your iPhone, by cable or local network.
- It does not look at signing, provisioning or your app. If every check passes and the install still fails, see [Failed to install the app on the device](https://getquare.com/guides/devices/failed-to-install-app-on-device/?utm_source=devicectl-doctor).
- It cannot tell a charge-only cable from a missing one, or see VPN and firewall problems.
- An iOS version newer than Xcode's SDK only produces a warning: Apple's support table has the final word. iOS 16 or earlier is a problem, because `devicectl` needs iOS 17.
- When something cannot be known, it says so.
- Tested live with Xcode 27.1 and an iPhone on iOS 27.3 over Wi-Fi. Unpaired, Developer Mode off, USB and disk image failures are tested with fixtures only, so [reports with `--json` output](https://github.com/miguelangelxramirez/devicectl-doctor/issues) are welcome.

Built for [QUARE](https://getquare.com/?utm_source=devicectl-doctor). MIT license.

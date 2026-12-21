# Security

## Reporting a vulnerability

Please report security problems privately through GitHub's
[private vulnerability reporting](https://github.com/shahiyan7/MirrorDesk/security/advisories/new)
rather than in a public issue. Include steps to reproduce and the macOS version. You'll get a
reply within a week.

## What MirrorDesk exposes

**On the local network (iPhone over Wi-Fi).** MirrorDesk advertises an AirPlay receiver over
Bonjour and listens on an ephemeral TCP port, like an Apple TV does. Any device on the same
network can see it. Defenses:

- An iPhone's screen is shown only after you allow it (Settings → General → Security). "Always
  allow" remembers the iPhone's pairing key, which it must prove it holds in pair-verify, not its
  self-reported name or device ID.
- A stream key is only derived after pair-verify succeeds.
- At most 12 control connections at once; silent connections time out after 60 seconds.
- Request bodies are capped at 1 MB and video packets at 16 MB.
- The video port accepts only the iPhone that opened the session; the timing port answers only
  that iPhone, so it can't be used to reflect traffic.
- All network input is parsed in Swift with bounds checks before it reaches the C FairPlay code,
  which only ever sees fixed-size buffers (16, 164 and 72 bytes).

The AirPlay stream itself is AES-encrypted with a key from FairPlay and the pairing exchange.
Legacy AirPlay pairing does not authenticate the receiver to the iPhone; that's a property of the
protocol, as with any AirPlay receiver without a passcode.

**Android.** MirrorDesk talks only to the local adb server (`127.0.0.1:5037`). Wireless debugging
uses adb's own TLS pairing. Commands MirrorDesk runs on a phone are fixed strings; no network or
user input is put into a shell command. The pairing QR code contains a one-time password, so the
Connect window asks macOS to keep it out of screen sharing and recordings (honored by most, not
all, capture tools; close it before sharing your screen to be sure).

While mirroring over Wi-Fi, MirrorDesk turns on the phone's low-latency Wi-Fi mode and, while
presenting, SystemUI demo mode. Both are undone when mirroring stops or the app quits.

## Third-party code

| Component | Source | Verification |
|---|---|---|
| `Resources/scrcpy-server` | [scrcpy v5.1](https://github.com/Genymobile/scrcpy/releases/tag/v5.1), unmodified, Apache-2.0 | SHA-256 `7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739`, matching the release's `SHA256SUMS.txt` |
| `Sources/PlayFair` | UxPlay `lib/playfair`, GPL-3.0 | source |

Verify the bundled server yourself:

```sh
shasum -a 256 Resources/scrcpy-server
```

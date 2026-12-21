# MirrorDesk

Mirror several Android phones and iPhones on your Mac at once, in a single window you can share in a meeting.

macOS can mirror one iPhone. MirrorDesk is for mobile developers who need to demo an app on real devices: two Androids, an Android next to an iPhone, or a whole row of them.

![MirrorDesk showing two Android screens](docs/screenshot.png)

## Features

- **One window, every phone.** Screens are arranged automatically and follow rotation. Share that window in Meet, Zoom, Teams or Slack.
- **Presentation Mode** (⇧⌘P) hides names and buttons so only the phones are visible.
- **Control Android from the Mac:** click, drag, scroll, type, ⌘C / ⌘V. Right-click or Esc goes back.
- **Finger touches are shown** on Android, so viewers can follow what you tap.
- **Made for presenting.** Present (⇧⌘P) leaves only the phones on a neutral stage, with device frames and a ripple wherever you click. Android phones switch to a clean status bar (9:41, full battery, no notification icons) and switch back when you stop.
- **Phone audio** through the Mac, off by default so it doesn't echo in calls (Android 11 or later).
- **Hide a phone, or open it in its own window.** Screenshots are saved to the Desktop.
- **No cables needed.** iPhones mirror over Wi-Fi with Screen Mirroring (MirrorDesk shows up like an Apple TV). Android phones pair once by scanning a QR code, then reconnect by themselves.
- Or plug in and it appears; unplug and it goes. Nothing stays installed on the phone.

iPhones are **view-only**: Apple provides no public way to send touches to one from a Mac.

## Requirements

- macOS 14 or later, with Xcode or its command line tools to build
- For Android: `adb`, from Android Studio or `brew install android-platform-tools`
- For Wi-Fi: the phones and the Mac on the same network. Some office and hotel networks block devices from seeing each other; a phone hotspot works as a fallback.
- For cables: ones that carry data, not charge-only ones

## Build and run

```bash
git clone https://github.com/shahiyan7/MirrorDesk.git
cd MirrorDesk
./scripts/build-app.sh
open dist/MirrorDesk.app
```

Everything starts from **Connect a Phone…** (⌘N), which has a tab for each way to connect and shows whether it's ready. Settings (⌘,) has the stage background, device frames, click ripples and Android video quality.

The first time it runs, allow MirrorDesk to **find devices on your local network**. Without that, neither phone type can connect over Wi-Fi. (Change it later in System Settings → Privacy & Security → Local Network.)

### iPhone or iPad over Wi-Fi

Open Control Center → **Screen Mirroring** → **MirrorDesk**. Nothing to install on the phone. Several iPhones can mirror at once.

### Android over Wi-Fi (Android 11 or later)

1. Settings → About phone → tap **Build number** seven times to unlock Developer options.
2. In MirrorDesk: **Devices → Pair Android over Wi-Fi…** shows a QR code.
3. On the phone: Developer options → tap the words **Wireless debugging** to open it, turn it on, then **Pair device with QR code**, and scan it.

Scan it from there, not with the camera app or the Quick Settings QR scanner: those read it as a Wi-Fi network and say "Can't connect to Wi-Fi network".

To disconnect a wireless phone, click ⓧ under it (or use the Phones menu). For Android this turns off Wireless debugging on the phone; switch it back on to reconnect, no new pairing needed. Cabled phones disconnect when you unplug them.

That's needed once per phone. From then on it connects by itself whenever Wireless debugging is on and it's on the same Wi-Fi. Phones that can't scan can use **Devices → Connect Android with a Pairing Code…**

### With a cable

- **Android:** Developer options → turn on **USB debugging** (on Xiaomi also **USB debugging (Security settings)**, or control won't work). Plug in and tap **Allow**.
- **iPhone:** allow **Camera** access when MirrorDesk asks (macOS treats a USB-connected iPhone screen as a camera; your webcam is never used). Plug in, unlock and tap **Trust**.

## How it works

```
Android ── scrcpy-server ── adb (USB or Wi-Fi) ── H.264/HEVC ──┐
iPhone ─── AirPlay (Wi-Fi) ── H.264 ── VideoToolbox ───────────├─ AVSampleBufferDisplayLayer ── Stage window
iPhone ─── USB ── CoreMediaIO / AVFoundation ── frames ────────┘
```

It is written in Swift and AppKit with no third-party libraries. Bundled: the scrcpy server, which runs on the Android phone, and PlayFair, the C code for AirPlay's FairPlay key exchange.

- **iPhone over Wi-Fi** follows the open-source AirPlay receivers [RPiPlay](https://github.com/FD-/RPiPlay) and [UxPlay](https://github.com/FDH2/UxPlay): Bonjour advertising, legacy pairing (Ed25519/X25519), FairPlay, NTP timing and an AES-CTR encrypted H.264 stream, all reimplemented in Swift with CryptoKit and CommonCrypto except PlayFair.
- **Android over Wi-Fi** uses Android's own Wireless debugging: QR pairing over Bonjour (`_adb-tls-pairing._tcp`), then automatic reconnection (`_adb-tls-connect._tcp`).

- **No polling, no helper processes on the Mac.** MirrorDesk speaks the adb server's socket protocol itself. Device changes are pushed to it, and streams need no forwarded ports.
- **No copying of video.** Each packet is received into the memory that is handed to the hardware decoder; NAL start codes are rewritten in place.
- **No playback buffer.** Frames are shown as soon as they are decoded. Late audio is dropped instead of adding delay.
- **The UI never blocks video.** Each stream has its own thread, and input is sent from a separate queue.
- **It recovers by itself.** Dropped connections are retried, and a decoder reset requests a new key frame.

| Path | Contents |
|---|---|
| `Sources/MirrorCore` | adb client, wire protocol, video assembly, sessions, layout, AirPlay receiver, Bonjour, Wi-Fi pairing |
| `Sources/PlayFair` | FairPlay key exchange (C, GPL-3.0) |
| `Sources/MirrorDesk` | The app |
| `Sources/mirrorprobe` | Command-line check of the Android path |
| `Tests` | Unit tests (`swift test`) |

To diagnose an Android device without the UI (it connects, swipes the screen, and saves a frame):

```bash
swift run -c release mirrorprobe <serial> Resources/scrcpy-server frame.png h264 5 audio
```

## Status

Version 0.1.

- **Android:** tested on an Android 16 emulator: H.264, HEVC, receiving audio, two sessions at once, clicks, rotation and separate windows. (The screenshot above is one emulator mirrored twice.) Not yet tested: physical phones, Wi-Fi, typing, clipboard and saving screenshots.
- **iPhone over Wi-Fi (AirPlay):** every protocol step is covered by tests that play the iPhone's side over real sockets, but FairPlay key decryption can only be checked with a real iPhone, and **it has not been tried with one yet**. The app logs each step: `log stream --predicate 'subsystem == "com.shahiyan7.mirrordesk"'`.
- **Android QR pairing:** implemented, **not yet tested with a real phone**.
- **iPhone over USB:** implemented, **not yet tested with a real device**.

Known limits:

- iPhone over Wi-Fi has no sound yet, and its picture is at most 1080 pixels tall: the receiver offers a 1920×1080 screen, the size UxPlay uses by default.
- AirPlay is not a public protocol. An iOS update could change it; UxPlay has generally been updated quickly when that happens.
- Screens an app marks as secure (banking, some password fields) are black on Android. Android enforces this.
- Local builds are signed ad hoc, so macOS may ask for Camera access again after a rebuild.
- Distributing the app to other Macs needs an Apple Developer ID: set `SIGN_IDENTITY` when building, then notarize it.

## Security

MirrorDesk listens on your local network so iPhones can find it, so by default it asks before showing any iPhone's screen, and remembers only iPhones you choose to always allow. See [SECURITY.md](SECURITY.md) for what is exposed, the defenses, and how to report a vulnerability.

## License

MirrorDesk is free software under the **GNU GPL v3** (see [LICENSE](LICENSE)), because it includes PlayFair (GPL-3.0): anyone you give the app to must be able to get its source code. Keep that in mind before selling it as closed source.

## Credits

iPhone over Wi-Fi uses PlayFair (FairPlay key exchange, GPL-3.0, see `Sources/PlayFair/LICENSE.md`) and FairPlay reply tables from RPiPlay/UxPlay (LGPL-2.1). The protocol work of RPiPlay and UxPlay made this possible.

Android capture uses the server from [scrcpy](https://github.com/Genymobile/scrcpy) 5.1 by Genymobile and Romain Vimont, included unmodified under the Apache License 2.0 (see `Resources/scrcpy-LICENSE.txt`).

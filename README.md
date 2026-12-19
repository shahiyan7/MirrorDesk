# MirrorDesk

Mirror several Android phones and iPhones on your Mac at once, in a single window you can share in a meeting.

macOS can mirror one iPhone. MirrorDesk is for mobile developers who need to demo an app on real devices: two Androids, an Android next to an iPhone, or a whole row of them.

![MirrorDesk showing two Android screens](docs/screenshot.png)

## Features

- **One window, every phone.** Screens are arranged automatically and follow rotation. Share that window in Meet, Zoom, Teams or Slack.
- **Presentation Mode** (⇧⌘P) hides names and buttons so only the phones are visible.
- **Control Android from the Mac:** click, drag, scroll, type, ⌘C / ⌘V. Right-click or Esc goes back.
- **Finger touches are shown** on Android, so viewers can follow what you tap.
- **Phone audio** through the Mac, off by default so it doesn't echo in calls (Android 11 or later).
- **Hide a phone, or open it in its own window.** Screenshots are saved to the Desktop.
- **Android over Wi-Fi**, including pairing with a code.
- Plug in and it appears; unplug and it goes. Nothing stays installed on the phone.

iPhones are **view-only**: Apple provides no public way to send touches to one from a Mac.

## Requirements

- macOS 14 or later, with Xcode or its command line tools to build
- For Android: `adb`, from Android Studio or `brew install android-platform-tools`
- Cables that carry data, not charge-only ones

## Build and run

```bash
git clone https://github.com/shahiyan7/MirrorDesk.git
cd MirrorDesk
./scripts/build-app.sh
open dist/MirrorDesk.app
```

### Connect an Android phone

1. Settings → About phone → tap **Build number** seven times.
2. Developer options → turn on **USB debugging**. On Xiaomi, also turn on **USB debugging (Security settings)**, or control won't work.
3. Plug it in and tap **Allow** on the phone.

For Wi-Fi, use **Devices → Connect Android over Wi-Fi…**

### Connect an iPhone or iPad

1. Allow **Camera** access when MirrorDesk asks. macOS treats a USB-connected iPhone screen as a camera; your webcam is never used.
2. Plug it in, unlock it and tap **Trust**.

## How it works

```
Android ── scrcpy-server ── adb socket ── H.264/HEVC ──┐
                                                       ├─ AVSampleBufferDisplayLayer ── Stage window
iPhone ─── USB ── CoreMediaIO / AVFoundation ── frames ┘
```

It is written in Swift and AppKit with no third-party libraries. The only bundled component is the scrcpy server, which runs on the Android phone.

- **No polling, no helper processes on the Mac.** MirrorDesk speaks the adb server's socket protocol itself. Device changes are pushed to it, and streams need no forwarded ports.
- **No copying of video.** Each packet is received into the memory that is handed to the hardware decoder; NAL start codes are rewritten in place.
- **No playback buffer.** Frames are shown as soon as they are decoded. Late audio is dropped instead of adding delay.
- **The UI never blocks video.** Each stream has its own thread, and input is sent from a separate queue.
- **It recovers by itself.** Dropped connections are retried, and a decoder reset requests a new key frame.

| Path | Contents |
|---|---|
| `Sources/MirrorCore` | adb client, wire protocol, video assembly, sessions, layout |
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
- **iPhone:** implemented, but **not yet tested with a real device**.

Known limits:

- Screens an app marks as secure (banking, some password fields) are black on Android. Android enforces this.
- Local builds are signed ad hoc, so macOS may ask for Camera access again after a rebuild.
- Distributing the app to other Macs needs an Apple Developer ID: set `SIGN_IDENTITY` when building, then notarize it.

## Credits

Android capture uses the server from [scrcpy](https://github.com/Genymobile/scrcpy) 5.1 by Genymobile and Romain Vimont, included unmodified under the Apache License 2.0 (see `Resources/scrcpy-LICENSE.txt`).

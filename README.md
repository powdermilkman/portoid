<p align="center"><img src="docs/icon.png" width="128" alt="Portoid icon"></p>

<h1 align="center">Portoid</h1>

> **AI disclosure:** Portoid was written largely by an AI coding assistant, directed by me and
> tested on my own phone and Mac. It controls your phone and can store its PIN, so look through
> the code and judge for yourself before relying on it.

Android apps from your phone, each in its own Mac window. A menu bar app for macOS 14+,
built and tested with a Pixel 10 Pro Fold (GrapheneOS, Android 17) on Wireless debugging.

<p align="center">
  <img src="docs/menu.png" width="420" alt="The menu bar menu: phone status, CPU, memory, storage and power, search, open windows">
</p>

Each app gets its own window. With Settings → "Resize the phone’s display with the window"
on, the app's screen on the phone follows the window's size, so apps lay themselves out for it.

<p align="center">
  <img src="docs/calculator.png" width="200" alt="Calculator in a tall window">
  <img src="docs/clock.png" width="330" alt="Clock in a square window">
</p>
<p align="center">
  <img src="docs/calculator-wide.png" width="560" alt="The same Calculator in a wide window, switched to its landscape layout">
</p>

There's also a [Linux version](linux/README.md), made for GNOME on Wayland.

## Install

Download `Portoid-<version>.zip` from [Releases](https://github.com/powdermilkman/portoid/releases),
unzip it and move Portoid.app to /Applications. Release builds are unsigned, so the first time
macOS won't open it: open it once, then go to System Settings → Privacy & Security and click
**Open Anyway**. Because they're unsigned, macOS treats each update as a new app and asks
again for Bluetooth, Location and Notifications access, and the Finder sidebar and Share menu
may not work; build it yourself with a (free) Apple developer certificate to avoid that.
Portoid installs its phone app on the phone itself.

To build it yourself instead: needs `brew install android-platform-tools` (and `scrcpy`, only for the optional scrcpy
window engine), the Android command-line tools for building the phone-side parts, and a
phone paired for Wireless debugging.

## Build

    ./build.sh            # build/Portoid.app, signed with your Apple Development cert
    ./build.sh --install  # also copies it to /Applications

It signs with the first Developer ID Application or Apple Development identity in your
keychain (a free Apple developer account is enough); set `SIGN_IDENTITY` to pick another.
The app group used by the Finder sidebar and the Share menu is made from that certificate's
Team ID; set `TEAM_ID` if it can't be read. To use your own bundle IDs, change
`me.tinius.portoid` throughout.

Releases are built by GitHub Actions (`.github/workflows/release.yml`) when a `v*` tag is
pushed: `git tag v0.2 && git push origin v0.2`. They're unsigned (`SIGN_IDENTITY=-`). One
repository secret is needed: `COMPANION_KEYSTORE`, the phone app's keystore as base64, so every
release's phone app is signed with the same key (`COMPANION_KEYSTORE=<path>` does the same for
local builds). `PORTOID_VERSION` sets the version.

The app icon is drawn by `Support/make-icon.swift`; `FULLBLEED=1 swift Support/make-icon.swift Support/Portoid.icon/Assets/phone.png 1024 FG` makes the layer in `Support/Portoid.icon` (Icon Composer format: silver background in light mode, graphite in dark).

Test builds (`PORTOID_TESTS=1 ./build.sh`) add self-tests and `PW_*` environment switches:
`Portoid.app/Contents/MacOS/Portoid --self-test [package]` connects, lists apps, opens one
window for 8 s and closes it; `--self-test --launcher-test` renders the menu to
`$TMPDIR/portoid-launcher.png`. Ordinary builds ignore them.

## What it does

- **Launcher** (menu bar, ⌥Space): every app with its real icon, pinned and frequent apps
  (this week's phone usage plus what you open here), open windows, recent photos and
  downloads to drag out, and the phone's battery level, also shown in the menu bar.
- **App windows**: each app runs on its own virtual display on the phone, so it works while
  the phone stays locked in your pocket. Each window is its own Mac app with the Android
  app's name and icon in the Dock and ⌘-Tab.
- **Phone screen** (iPhone-shaped button at the bottom of the launcher): the phone's own main
  screen in one window, with touch, keyboard, scrolling, pinch and the clipboard, for anything
  that doesn't fit one app per window. It shows the screen as it is: when the phone is locked
  you see its lock screen (unlock it in the window), and when the screen is off the window is
  black until it's turned on (right-click is Back, which also wakes it). Portoid never turns the
  screen on or off for it. The window keeps the phone's shape and follows rotation and a Fold
  opening or closing. No sound.
- **Phone camera** (camera button): the phone's back camera in a window, view only (it's not a
  Mac webcam). The title-bar buttons, or Camera → Switch Camera (⇧⌘F) and Rotate (⌘R), switch
  to the front camera and turn the picture; the rotation is remembered for each camera. Needs
  Android 12. No sound.
- **Spotlight and links**: the launcher's apps are in Spotlight (⌘Space, "Signal", Return opens it
  in a window; Settings → General to turn off). `portoid://open/<package or app name>` does the
  same from Shortcuts, Raycast or Alfred.
- **Notifications** reach the Mac in about 0.3 s with the app's icon, Reply and the app's own
  buttons; clicking one opens the app.
- **Hotspot** (hotspot button at the bottom of the launcher): turns on the phone's hotspot and
  joins it. With adb connected it asks directly; with no network at all it asks Portoid's phone
  app over Bluetooth LE (requests are signed with a secret shared over adb). A small helper on
  the phone does the switching, so after the phone restarts it needs one Wi-Fi or USB connection
  before Bluetooth requests work. The phone app also switches wireless debugging back on after a
  restart, so the Mac reconnects by itself on a trusted Wi-Fi.
- **Clipboard** is shared both ways, without a window open (password-manager copies are skipped).
- **Files**: the phone's storage is in Finder's sidebar, with thumbnails made on the phone.
  Drop files on an app's window to hand them to that app (into the open conversation in
  Messages, for example; ⌥-drop opens its share screen instead); drop an APK to install it.
- **Send to Phone**: in the Share menu (Finder, Safari, Photos, any app's Share button) and in
  Services (right-click files, a link or selected text). Files go to the phone's Download
  folder (never over a file already there), links open on the phone, text goes on its clipboard.
- **Unlock**: if the phone hasn't been unlocked since a reboot (apps can't start then), it
  types your PIN after Touch ID. The PIN is in the login Keychain. When an app in a window asks
  for a fingerprint, Portoid can pick "Use PIN" and type it after Touch ID; it types only into
  the system's own PIN screen, then turns the phone's screen back off if it was off.
- **Windows without Wireless debugging:** Android turns debugging off while the phone runs its own
  hotspot. App windows still open then, over an encrypted port that the helper on the phone opens
  when asked over Bluetooth. Needs one earlier connection with debugging since the phone last
  restarted. File drops, call audio, app shortcuts, recent photos and the phone screen and camera
  windows still need debugging or USB.
- **Walk-away lock** (off by default): locks the Mac when the phone goes out of Bluetooth range.

## How it's built

- `Sources/Portoid`: the launcher (SwiftUI in an NSPopover).
- `Sources/PortoidViewer`: the app windows. A Swift client for scrcpy's server
  protocol: VideoToolbox decoding into IOSurface buffers, drawn with Metal; a jitter buffer
  paces frames to the display; input is stamped with macOS event times. Also runs as the
  background clipboard bridge (`--clipboard`).
- `scrcpy-server/`: scrcpy 5.1's phone-side server (Apache 2.0, see its LICENSE), built from
  source with two additions: `InputPacer` replays touches at their original spacing, and
  `top_inset` gives the display a cutout across the top, so apps keep their controls out from
  under the Mac title bar as they do with a camera notch.
- `Sources/PhoneFiles`: the Finder File Provider extension, speaking adb's sync protocol.
- `Sources/PhoneShare`: the Share menu extension. Extensions are sandboxed and can't run adb, so it
  copies what was shared into the app group's `Outbox/<id>/` with a `manifest.json` and opens
  `portoid://send/<id>`; Portoid sends it and deletes the folder.
- `helper/`: Java run with `app_process` as the shell user (scrcpy's pattern, nothing
  installed): app icons, file thumbnails, and a per-display wake lock that keeps a window's
  display on while the phone is locked.
- `companion/`: a small Android app, installed automatically: the notification listener
  (live notifications, replies, buttons), calls, the Bluetooth service, dropped files and an
  optional accessibility service for typing and the fingerprint prompt. Its commands can only
  be sent from the adb shell.

## Connection

`adb devices -l` can list the same phone more than once (IP:port and the mDNS name); the
best transport is used with `-s`: USB, then IP:port, then mDNS. If none is ready it looks up
the current Wireless debugging port with Bonjour and runs `adb connect`. If the phone stops
trusting the Mac, the menu offers a QR code to pair again. It checks every 20 s and after
the Mac wakes.

## Logs

`~/Library/Logs/Portoid/`: one log per app window (`<package>.log`), plus
`connection.log`, `notifications.log`, `clipboard.log`, `finder.log` and others. They record
what happened, not message text or names, and are trimmed when they pass 2 MB.

## Security notes

- Anything that can reach adb on this Mac (any local process, through adb's server on
  127.0.0.1:5037) can control the phone; that's how adb works. Portoid's own forwards are
  bound to loopback.
- Files you drop on a window sit in Portoid's phone app for up to 6 hours; an app can read one
  only with its random name, which is handed to the app you dropped it on.
- Files, links and text shared from the phone with "Open on Mac" can come from any phone app;
  files are marked as downloaded, so Gatekeeper checks them.

## License

MIT (see `LICENSE`), except `scrcpy-server/`, a modified copy of scrcpy's server under the
Apache License 2.0 (see `scrcpy-server/LICENSE` and `scrcpy-server/NOTICE`).

## Known limits

- **Typing accented letters and emoji:** Android injects key presses through its key map, which has
  no keys for é, ñ, emoji and other non-ASCII characters. They are skipped (the server log says
  which); scrcpy's dead-key fallback was removed because it scrambled text fields.
- **⌘V into a window while the phone is locked:** Android refuses clipboard reads while locked, so
  pasting into an app in a window may do nothing until the phone is unlocked (unconfirmed: all
  tests so far ran with the phone locked). The clipboard bridge has the same limit for phone → Mac.
- **Apps that ignore the title-bar cutout** draw under the title bar; turn on "Title Bar Above App"
  for them from the app's menu in the launcher.

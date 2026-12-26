# Portoid for Linux

The same thing as the Mac app, for a Linux desktop: Android apps from your phone, each in its own
window, plus notifications, calls, clipboard and files. Python, GTK 4/libadwaita and GStreamer;
nothing to compile. The phone's side is the Mac version's, unchanged.

Made on Fedora 45 with GNOME 51 (Wayland) and a Pixel 10 Pro Fold. Other desktops are untested.

## Install

    linux/install.sh            # for this user, no root; run it again to update
    linux/install.sh --remove

On GNOME, log out and back in once for the icon and menu in the top bar.

It checks for the packages it needs and names the ones missing. The phone's parts (scrcpy's
server, the helper and the phone app) come from the v0.2 release, checked against its SHA-256.

Then open Portoid and choose **Pair a Phone…**. Closing the window leaves it running for
notifications and calls; Quit is in its menu.

    portoid open com.android.settings     portoid send photo.jpg https://example.com
    portoid screen | camera | ring        portoid call 5550100199   (asks before dialling)

## What's different from the Mac

| Mac | Linux |
| --- | --- |
| Menu bar item | The same in GNOME's top bar, through an extension of Portoid's own; every app, contacts and recent files are in a window, **Open Portoid** |
| ⌥Space | Super+Alt+Space, off until you turn it on (GNOME) |
| Spotlight | Phone apps in the app grid and its search, off by default |
| Apps drawn under the title bar | Title bar above the app, in the app's colour (an option brings the other back) |
| Reply inside the notification | A Reply button that opens a small window: GNOME has no text field there |
| Finder extension | The phone mounted in Files, as `<phone>.localhost`, with thumbnails for photos and, if ffmpeg is installed, videos |
| Share menu, Services | Files → right-click → Scripts → Send to Phone, or `portoid send` |
| Touch ID | A fingerprint through fprintd, else the password prompt |
| Now Playing | MPRIS, so media keys and `playerctl` work while the phone plays |

In a window: right-click is Back, middle click Home, Alt+Left Back, Alt+Home Home, Alt+Up recent
apps, F11 full screen, Ctrl+W close. Other Ctrl+letter shortcuts go to the Android app.

## Using it next to a Mac

Everything works from both at once. For Bluetooth and the walk-away lock that needs version 1.4 of the
phone app, which keeps a key for each computer; older ones keep only the Mac's, and Portoid here says
so rather than replacing it. Both are off until you turn them on.

## Security

- The phone's PIN is in the desktop keyring. Portoid asks for a fingerprint or password before
  using it, but the check is Portoid's own: any program running as you can read an unlocked
  keyring. The Mac's Keychain enforces it; this doesn't. Don't save the PIN if that matters to you.
- The Files mount is a WebDAV server on 127.0.0.1 with a random address, kept in `~/.config/portoid`. Programs
  running as you can see it; other computers can't reach it. Deleting there deletes on the phone.
- As on the Mac, anything on this computer that can reach adb can control the phone.

## How it's built

`portoid/hub.py` runs the services, `launcher.py` is the window, and `viewer.py` is one app window
(its own process, so the dock shows the Android app). `extension/` is the top bar's icon and menu, which
shows what `menu.py` sends it. The rest are named for what they do. The
clipboard has a process of its own under XWayland, because Wayland shows the clipboard only to the
focused window. Logs are in `~/.local/state/portoid`, settings in `~/.config/portoid`.

    python3 -m unittest discover -s linux/tests      # no phone needed

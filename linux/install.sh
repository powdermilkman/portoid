#!/bin/bash
# Installs Portoid for this user (no root): ~/.local/share/portoid, ~/.local/bin/portoid and a desktop entry.
#   ./install.sh             install or update
#   ./install.sh --remove    remove it (settings in ~/.config/portoid stay)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

VERSION=0.2
ZIP_SHA256=ac4e5ba1b94887c886de3be3928b0d6283925b78fb3b167ba8973ff7d080f594
ID=me.tinius.portoid
DATA=${XDG_DATA_HOME:-$HOME/.local/share}
APP=$DATA/portoid/app
PHONE=$DATA/portoid/phone
BIN=$HOME/.local/bin/portoid
ENTRY=$DATA/applications/$ID.desktop
ICONS=$DATA/icons/hicolor
SCRIPT="$DATA/nautilus/scripts/Send to Phone"
EXT=portoid@tinius.me
EXTDIR=$DATA/gnome-shell/extensions/$EXT

# Adds the top bar extension to GNOME's list of enabled ones, or takes it off. (gnome-extensions can't
# enable one that GNOME hasn't seen yet, and it looks only at login.)
extension() {
    python3 - "$1" "$EXT" <<'PY'
import sys
from gi.repository import Gio
source = Gio.SettingsSchemaSource.get_default()
if source and source.lookup("org.gnome.shell", True):
    s = Gio.Settings.new("org.gnome.shell")
    names = [n for n in s.get_strv("enabled-extensions") if n != sys.argv[2]]
    s.set_strv("enabled-extensions", names + [sys.argv[2]] * (sys.argv[1] == "on"))
    s.sync()
PY
}

if [ "${1:-}" = --remove ]; then
    [ -x "$BIN" ] && "$BIN" quit 2>/dev/null || true
    [ -d "$EXTDIR" ] && extension off
    rm -rf "$APP" "$PHONE" "$EXTDIR"
    rm -f "$BIN" "$ENTRY" "$DATA/applications/$ID".app.*.desktop "$SCRIPT" \
        "$ICONS/128x128/apps/$ID.png" "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/$ID.desktop"
    update-desktop-database -q "$DATA/applications" 2>/dev/null || true
    echo "Removed. The phone app stays on the phone; uninstall it there if you no longer use it."
    exit
fi

# What it needs from the distribution.
missing=$(python3 - <<'PY' || true
import importlib
need = []
try:
    import gi
except ImportError:
    print("pygobject"); raise SystemExit
for ns, v in (("Gtk", "4.0"), ("Adw", "1"), ("Gst", "1.0"), ("GstVideo", "1.0"), ("Secret", "1"), ("NM", "1.0")):
    try:
        gi.require_version(ns, v)
    except ValueError:
        need.append(ns)
try:
    importlib.import_module("cryptography")
except ImportError:
    need.append("cryptography")
if "Gst" not in need:
    from gi.repository import Gst
    Gst.init(None)
    need += [e for e in ("gtk4paintablesink", "avdec_h264", "h264parse", "webrtcdsp", "pulsesink") if not Gst.ElementFactory.find(e)]
print(" ".join(need))
PY
)
if [ -n "$missing" ]; then
    echo "Missing: $missing"
    echo "Fedora:        sudo dnf install python3-gobject gtk4 libadwaita python3-cryptography libsecret NetworkManager-libnm gstreamer1-plugin-gtk4 gstreamer1-plugin-libav gstreamer1-plugins-{good,bad-free,bad-free-extras}"
    echo "Debian/Ubuntu: sudo apt install python3-gi python3-cryptography gir1.2-{gtk-4.0,gtk-3.0,adw-1,secret-1,nm-1.0,gst-plugins-base-1.0} gstreamer1.0-{gtk4,libav,plugins-good,plugins-bad,pulseaudio}"
    exit 1
fi
if ! command -v adb >/dev/null && [ ! -x "$DATA/portoid/bin/adb" ]; then
    echo "Missing: adb (Fedora: sudo dnf install android-tools; Debian/Ubuntu: sudo apt install adb)"
    exit 1
fi

# The phone's side: from a build in this repository (../build.sh on a Mac makes one), else from the release.
mkdir -p "$PHONE" "$(dirname "$BIN")" "$DATA/applications" "$(dirname "$SCRIPT")" "$ICONS/128x128/apps"
if [ "$(cat "$PHONE/release" 2>/dev/null)" != "$VERSION" ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    echo "Downloading the phone's side of Portoid $VERSION…"
    curl -fsSL -o "$tmp/p.zip" "https://github.com/powdermilkman/portoid/releases/download/v$VERSION/Portoid-$VERSION.zip"
    echo "$ZIP_SHA256  $tmp/p.zip" | sha256sum -c --quiet
    for f in scrcpy-server scrcpy-server.version icon-helper.jar companion.apk companion.version; do
        python3 -I - "$tmp/p.zip" "$f" "$PHONE/$f" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
name = next(n for n in z.namelist() if n.endswith("/Contents/Resources/" + sys.argv[2]))
open(sys.argv[3], "wb").write(z.read(name))
PY
    done
    echo "$VERSION" > "$PHONE/release"
fi

rm -rf "$APP"
mkdir -p "$APP"
cp -r portoid "$APP/"
rm -rf "$APP/portoid/__pycache__"
cat > "$BIN" <<EOF
#!/bin/sh
PYTHONPATH="$APP" exec python3 -m portoid "\$@"
EOF
chmod +x "$BIN"
cp portoid/icons/hicolor/128x128/apps/$ID.png "$ICONS/128x128/apps/"
cat > "$ENTRY" <<EOF
[Desktop Entry]
Type=Application
Name=Portoid
Comment=Android apps from your phone, each in its own window
Exec=$BIN %U
Icon=$ID
Categories=Utility;
Keywords=android;phone;notifications;call;
StartupNotify=true
MimeType=x-scheme-handler/portoid;x-scheme-handler/tel;
Actions=screen;camera;

[Desktop Action screen]
Name=Phone Screen
Exec=$BIN screen

[Desktop Action camera]
Name=Phone Camera
Exec=$BIN camera
EOF
cat > "$SCRIPT" <<EOF
#!/bin/bash
# Files → right-click → Scripts → Send to Phone
mapfile -t files < <(printf %s "\$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS")
exec "$BIN" send "\${files[@]}"
EOF
chmod +x "$SCRIPT"
update-desktop-database -q "$DATA/applications" 2>/dev/null || true
gtk-update-icon-cache -q "$ICONS" 2>/dev/null || true

# The top bar's icon and menu, on GNOME. Turned on the first time only, so turning it off lasts.
if command -v gnome-shell >/dev/null; then
    first=; same=
    [ -d "$EXTDIR" ] || first=1
    diff -rq "extension/$EXT" "$EXTDIR" >/dev/null 2>&1 && same=1
    mkdir -p "$(dirname "$EXTDIR")"
    rm -rf "$EXTDIR"
    cp -r "extension/$EXT" "$EXTDIR"
    [ -z "$first" ] || extension on
    [ -n "$same" ] || echo "Log out and back in for the icon and menu in the top bar."
fi
echo "Installed. Open Portoid from the app grid, or run: portoid"

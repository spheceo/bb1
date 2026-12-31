#!/usr/bin/env bash
# Builds bb1 for Linux and installs it for this user: ~/.local/bin/bb1, an entry in the app list
# (with its icon), "Send with bb1" in the file manager's right-click menu (GNOME Files, Dolphin, Nemo,
# Thunar), and optionally sharing at login.
#
#   scripts/install-linux.sh                    build and install
#   scripts/install-linux.sh --share-at-login   also share this computer whenever you log in
#   scripts/install-linux.sh --uninstall        remove it (settings in ~/.config/bb1 stay)
#
# Needs (Ubuntu 25.04 or later / Debian 13; names differ on other distributions):
#   sudo apt install libsdl3-dev libavcodec-dev libavformat-dev libavutil-dev libswscale-dev \
#                    libswresample-dev libavfilter-dev libavdevice-dev libpipewire-0.3-dev libclang-dev clang \
#                    libwebkit2gtk-4.1-dev libgtk-3-dev libopus-dev
#   and Bun (https://bun.sh) or Node.js, for the window's UI (apps/ui).
set -euo pipefail
cd "$(dirname "$0")/.."

BIN="$HOME/.local/bin"
APPS="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
ICONS="$DATA/icons/hicolor/256x256/apps"
AUTOSTART="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"

# Where each file manager looks for things to add to its right-click menu.
SEND_NAME="Send with bb1"
NAUTILUS_EXTENSION="$DATA/nautilus-python/extensions/bb1-send.py"
NAUTILUS_SCRIPT="$DATA/nautilus/scripts/$SEND_NAME"
DOLPHIN="$DATA/kio/servicemenus/bb1-send.desktop"
NEMO="$DATA/nemo/actions/bb1-send.nemo_action"
THUNAR="$DATA/Thunar/sendto/bb1-send.desktop"
remove_send_menus() { rm -f "$NAUTILUS_EXTENSION" "$NAUTILUS_SCRIPT" "$DOLPHIN" "$NEMO" "$THUNAR"; }

if [[ "${1:-}" == "--uninstall" ]]; then
  rm -f "$BIN/bb1" "$APPS/bb1.desktop" "$ICONS/bb1.png" "$AUTOSTART/bb1-host.desktop" "$AUTOSTART/bb1.desktop"
  remove_send_menus
  echo "bb1 removed. Your pairings and settings are still in ~/.config/bb1."
  exit 0
fi

missing=()
for lib in sdl3 libavcodec libswscale libpipewire-0.3 webkit2gtk-4.1 opus; do
  pkg-config --exists "$lib" || missing+=("$lib")
done
if (( ${#missing[@]} )); then
  echo "Missing development libraries: ${missing[*]}"
  echo "On Ubuntu: sudo apt install libsdl3-dev libavcodec-dev libavformat-dev libavutil-dev libswscale-dev libswresample-dev libavfilter-dev libavdevice-dev libpipewire-0.3-dev libclang-dev clang libwebkit2gtk-4.1-dev libgtk-3-dev libopus-dev"
  exit 1
fi

# The window's UI (apps/ui, React): built with Bun (or npm) into one page the binary embeds.
BUN="$(command -v bun || echo "$HOME/.bun/bin/bun")"
if [[ -x "$BUN" ]]; then
  (cd ../ui && "$BUN" install --frozen-lockfile && "$BUN" run build)
elif command -v npm >/dev/null; then
  (cd ../ui && npm install && npm run build)
else
  echo "Building bb1's window needs Bun (https://bun.sh) or Node.js."
  exit 1
fi

cargo build --release --bin bb1
mkdir -p "$BIN" "$APPS" "$ICONS"
install -m 755 target/release/bb1 "$BIN/bb1.new" && mv -f "$BIN/bb1.new" "$BIN/bb1"
install -m 644 res/bb1.png "$ICONS/bb1.png"
cat > "$APPS/bb1.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=bb1
Comment=Use your other computers, or share this one
Exec=$BIN/bb1
Icon=bb1
Terminal=false
Categories=Network;RemoteAccess;
StartupWMClass=bb1
EOF

# "Send with bb1" on a right-click. Only small files in this user's own folders; file managers that
# aren't here ignore them.
remove_send_menus
mkdir -p "$(dirname "$DOLPHIN")" "$(dirname "$NEMO")" "$(dirname "$THUNAR")"
# GNOME Files: right in the menu with nautilus-python, else under Scripts.
if compgen -G "/usr/lib*/nautilus/extensions-*/libnautilus-python.so" >/dev/null || compgen -G "/usr/lib/*/nautilus/extensions-*/libnautilus-python.so" >/dev/null; then
  mkdir -p "$(dirname "$NAUTILUS_EXTENSION")"
  cat > "$NAUTILUS_EXTENSION" <<EOF
import subprocess
from gi.repository import GObject, Nautilus


class Bb1Send(GObject.GObject, Nautilus.MenuProvider):
    def get_file_items(self, *args):
        files = [f for f in args[-1] if f.get_uri_scheme() == "file"]
        if not files or len(files) != len(args[-1]):
            return []
        item = Nautilus.MenuItem(name="Bb1Send::send", label="$SEND_NAME")
        item.connect("activate", lambda *_: subprocess.Popen(["$BIN/bb1", "send", "--"] + [f.get_location().get_path() for f in files]))
        return [item]
EOF
else
  mkdir -p "$(dirname "$NAUTILUS_SCRIPT")"
  printf '#!/bin/sh\nexec "%s" send -- "$@"\n' "$BIN/bb1" > "$NAUTILUS_SCRIPT"
  chmod 755 "$NAUTILUS_SCRIPT"
fi
cat > "$DOLPHIN" <<EOF
[Desktop Entry]
Type=Service
MimeType=application/octet-stream;inode/directory;
Actions=send
X-KDE-Priority=TopLevel

[Desktop Action send]
Name=$SEND_NAME
Icon=bb1
Exec="$BIN/bb1" send -- %F
EOF
chmod 755 "$DOLPHIN" # Dolphin only trusts entries marked as programs
cat > "$NEMO" <<EOF
[Nemo Action]
Name=$SEND_NAME
Comment=Send to one of your computers
Exec="$BIN/bb1" send -- %F
Icon-Name=bb1
Selection=notnone
Extensions=any;
EOF
cat > "$THUNAR" <<EOF
[Desktop Entry]
Type=Application
Name=bb1
Icon=bb1
Exec="$BIN/bb1" send -- %F
MimeType=application/octet-stream;inode/directory;
EOF

if [[ "${1:-}" == "--share-at-login" ]]; then
  mkdir -p "$AUTOSTART"
  cat > "$AUTOSTART/bb1-host.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=bb1 sharing
Comment=Share this computer with bb1
Exec=$BIN/bb1 --host
Icon=bb1
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
  echo "This computer is shared whenever you log in (remove $AUTOSTART/bb1-host.desktop to stop)."
fi
command -v update-desktop-database >/dev/null && update-desktop-database "$APPS" >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null && gtk-update-icon-cache -q "$DATA/icons/hicolor" >/dev/null 2>&1 || true
echo "Installed: $BIN/bb1 ($("$BIN/bb1" --version)). Open bb1 from your apps, or run bb1."
echo "To send files: right-click them and pick \"$SEND_NAME\", or drop them on bb1."
if systemctl is-active --quiet ufw 2>/dev/null; then
  echo "This computer has a firewall (ufw). To receive files over your home network: sudo ufw allow 47803/tcp"
elif systemctl is-active --quiet firewalld 2>/dev/null; then
  echo "This computer has a firewall. To receive files over your home network: sudo firewall-cmd --permanent --add-port=47803/tcp && sudo firewall-cmd --reload"
fi

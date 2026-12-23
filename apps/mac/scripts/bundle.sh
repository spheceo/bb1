#!/bin/zsh
# Build the signed app: scripts/bundle.sh  →  build/bb1.app
# One app for both roles; the mode is chosen in the app (or `bb1 host` / `bb1 client`).
#
# Signs with a local self-signed certificate (scripts/signing-identity.sh) so macOS keeps
# Screen Recording / Accessibility permissions across rebuilds. Override with
# BB1_SIGN_IDENTITY="<name or SHA-1>".
set -euo pipefail

root=${0:A:h:h}
cd "$root"

# The main window is the shared React UI (apps/ui), built into one self-contained page.
ui_page="../ui/dist/index.html"
if [[ ! -f "$ui_page" ]]; then
  echo "!! The shared UI isn't built: ${root:h}/ui/dist/index.html is missing." >&2
  echo "!! Build it first: cd apps/ui && bun install && bun run build" >&2
  exit 1
fi

echo "==> Building bb1 (release)"
swift build -c release --product bb1

app="build/bb1.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp ".build/release/bb1" "$app/Contents/MacOS/bb1"
cp "Resources/Info.plist" "$app/Contents/Info.plist"
version=$(cat VERSION)
build=$(git rev-list --count HEAD 2>/dev/null || echo 1)
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build" "$app/Contents/Info.plist"
# A proper release says so (the app shows "bb1 v0.0.1" instead of "bb1 nightly-N").
[[ -n "${BB1_RELEASE:-}" ]] && /usr/libexec/PlistBuddy -c "Add :BB1Release bool true" "$app/Contents/Info.plist"
cp "Resources/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"   # made by scripts/make-icon.swift
mkdir -p "$app/Contents/Resources/ui"
cp "$ui_page" "$app/Contents/Resources/ui/index.html"   # loaded by WebDashboard.swift

# "bb1 mic", the microphone apps see when a connected computer shares its own. Settings installs it.
echo "==> Building the bb1 mic driver"
driver="$app/Contents/Resources/bb1-mic.driver"
mkdir -p "$driver/Contents/MacOS" "$driver/Contents/Resources"
cp driver/Info.plist "$driver/Contents/Info.plist"
cp Resources/AppIcon.icns "$driver/Contents/Resources/bb1-mic.icns"
clang -bundle -std=gnu17 -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 -Wno-unused -Wno-format \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -o "$driver/Contents/MacOS/bb1-mic" driver/bb1-mic.c

# Developer ID (Apple-issued) when it's installed: hardened runtime and a secure timestamp, which
# notarization needs. Otherwise the local certificate. BB1_SIGN_IDENTITY overrides both.
if [[ -n "${BB1_SIGN_IDENTITY:-}" ]]; then
  identity=$BB1_SIGN_IDENTITY
elif [[ "${CI:-}" == true ]]; then
  echo "!! CI requires an explicitly imported Developer ID; refusing a fallback signature." >&2
  exit 1
else
  local_identity=$(scripts/signing-identity.sh)
  developer_id=$(scripts/signing-identity.sh --developer-id)
  identity=${developer_id:-$local_identity}
fi
if [[ -z "$identity" ]]; then
  echo "!! Couldn't set up a signing certificate; signing ad-hoc."
  echo "!! macOS will forget this app's permissions every time you rebuild."
  identity="-"
fi
echo "==> Signing with $identity"
keychain_args=()
[[ -n "${BB1_SIGN_KEYCHAIN:-}" ]] && keychain_args=(--keychain "$BB1_SIGN_KEYCHAIN")
if [[ "$identity" == "Developer ID Application:"* ]]; then
  sign_args=("${keychain_args[@]}" --options runtime --timestamp)
else
  sign_args=(--timestamp=none)
fi
codesign --force --sign "$identity" "${sign_args[@]}" "$driver"
codesign --force --sign "$identity" "${sign_args[@]}" --entitlements Resources/bb1.entitlements "$app"
codesign --verify --strict "$driver"
codesign --verify --verbose=1 "$app"
echo "==> $app"

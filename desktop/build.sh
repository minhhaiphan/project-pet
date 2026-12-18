#!/bin/zsh
# Builds the floating desktop pet into <dest>/ProjectPet.app (default: ~/Applications).
# Universal (Apple silicon + Intel) unless ARCHS says otherwise, e.g. ARCHS=arm64 ./build.sh
set -euo pipefail

here=${0:A:h}
dest=${1:-$HOME/Applications}
app="$dest/ProjectPet.app"
archs=(${=ARCHS:-arm64 x86_64})
version=0.2.0

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Cần Xcode Command Line Tools để build. Chạy: xcode-select --install" >&2
  exit 1
fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.projectpet.app</string>
  <key>CFBundleName</key><string>ProjectPet</string>
  <key>CFBundleDisplayName</key><string>Pet dự án</string>
  <key>CFBundleExecutable</key><string>ProjectPet</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

[[ -f "$here/AppIcon.icns" ]] && cp "$here/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
slices=()
for arch in $archs; do
  swiftc -O -swift-version 5 \
    -target "$arch-apple-macos14" \
    -framework AppKit -framework SwiftUI -framework UserNotifications -framework ServiceManagement \
    "$here/main.swift" -o "$work/ProjectPet-$arch"
  slices+=("$work/ProjectPet-$arch")
done
lipo -create $slices -output "$app/Contents/MacOS/ProjectPet"

# Ad-hoc signature: enough for an app built on this Mac. A copy downloaded from elsewhere needs a
# Developer ID signature and notarization, or macOS will refuse to open it.
codesign --force --sign - "$app" >/dev/null 2>&1
echo "$app"

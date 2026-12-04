#!/bin/zsh
set -e
TOOL_DIR="${0:A:h}"
APP="$HOME/Desktop/Windows Drive Accounts.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Windows Drive Accounts</string>
  <key>CFBundleDisplayName</key><string>Windows Drive Accounts</string>
  <key>CFBundleIdentifier</key><string>local.windows-drive-accounts</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>WindowsDriveAccounts</string>
  <key>CFBundleIconFile</key><string>DriveAccounts.icns</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/swiftc -swift-version 5 -parse-as-library -O -framework SwiftUI -framework AppKit \
  "$TOOL_DIR/DriveAccounts.swift" -o "$APP/Contents/MacOS/WindowsDriveAccounts"
chmod 755 "$TOOL_DIR/mac-askpass.command"
ICONSET="$TOOL_DIR/assets/DriveAccounts.iconset"
mkdir -p "$ICONSET"
/usr/bin/swift "$TOOL_DIR/make_icon.swift" "$ICONSET/icon_512x512@2x.png"
for px in 16 32 128 256 512; do
  /usr/bin/sips -z "$px" "$px" "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${px}x${px}.png" >/dev/null
  double=$((px * 2))
  if [ "$double" -le 1024 ]; then
    /usr/bin/sips -z "$double" "$double" "$ICONSET/icon_512x512@2x.png" --out "$ICONSET/icon_${px}x${px}@2x.png" >/dev/null
  fi
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/DriveAccounts.icns"
echo "Built $APP"

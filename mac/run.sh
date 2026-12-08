#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MAC_DIR="$ROOT_DIR/mac"
BIN="$MAC_DIR/DeckerMac"
APP_DIR="$MAC_DIR/DeckerMac.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
PLIST="$CONTENTS/Info.plist"
ICON_ICNS="$MAC_DIR/assets/AppIcon.icns"
ICON_PNG="$MAC_DIR/assets/icon-1024.png"
BUNDLE_ID="com.decker.mac"

export DECKER_ROOT="$ROOT_DIR"

SRC="$MAC_DIR/DeckerMac.swift"
STAMP="$MAC_DIR/.decker-source.sha"
SRC_HASH="$(shasum -a 256 "$SRC" | awk '{print $1}')"
PREV_HASH="$(cat "$STAMP" 2>/dev/null || true)"
NEED_BUILD=1
# Skip rebuild/re-sign when source hash matches. Re-signing every launch
# drops Accessibility TCC for ad-hoc apps and pops System Settings.
if [[ -f "$MACOS_DIR/DeckerMac" && -f "$PLIST" && "$SRC_HASH" == "$PREV_HASH" ]]; then
  NEED_BUILD=0
fi

if [[ "$NEED_BUILD" == "1" ]]; then
  echo "Building DeckerMac…"
  swiftc -O -parse-as-library \
    -framework AppKit \
    -framework Network \
    -o "$BIN" \
    "$SRC"

  # Update the .app in place — recreating the bundle path every time breaks
  # macOS Accessibility TCC binding for ad-hoc apps.
  mkdir -p "$MACOS_DIR" "$RESOURCES"
  cp "$BIN" "$MACOS_DIR/DeckerMac"
  chmod +x "$MACOS_DIR/DeckerMac"

  if [[ -f "$ICON_ICNS" ]]; then
    cp "$ICON_ICNS" "$RESOURCES/AppIcon.icns"
  fi
  if [[ -f "$ICON_PNG" ]]; then
    cp "$ICON_PNG" "$RESOURCES/AppIcon.png"
  fi

  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Decker</string>
  <key>CFBundleDisplayName</key>
  <string>Decker</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleVersion</key>
  <string>0.1.4</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.4</string>
  <key>CFBundleExecutable</key>
  <string>DeckerMac</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

  # Prefer a stable self-signed identity over ad-hoc (-). Ad-hoc CDHash changes
  # every build and breaks Accessibility even when Settings still shows Decker On.
  CERT_NAME="Decker Mac Development"
  ensure_decker_cert() {
    if security find-identity -v -p codesigning 2>/dev/null | grep -F "$CERT_NAME" >/dev/null; then
      return 0
    fi
    echo "Creating local code-signing certificate: $CERT_NAME"
    local tmp
    tmp="$(mktemp -d)"
    openssl req -x509 -newkey rsa:2048 \
      -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -days 3650 -nodes \
      -subj "/CN=$CERT_NAME/O=Decker/C=IE" \
      -addext "extendedKeyUsage=codeSigning" \
      -addext "keyUsage=digitalSignature" >/dev/null 2>&1
    # OpenSSL 3 p12 needs -legacy for macOS security(1) import.
    openssl pkcs12 -export -legacy -out "$tmp/cert.p12" \
      -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -passout pass:decker >/dev/null 2>&1 || \
    openssl pkcs12 -export -out "$tmp/cert.p12" \
      -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
      -passout pass:decker >/dev/null 2>&1 || true
    security import "$tmp/cert.p12" -k ~/Library/Keychains/login.keychain-db \
      -P decker -A -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || \
    security import "$tmp/cert.p12" -k login.keychain-db \
      -P decker -A -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || true
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
      -k "" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1 || true
    rm -rf "$tmp"
  }
  ensure_decker_cert
  SIGN_ID="-"
  if security find-identity -v -p codesigning 2>/dev/null | grep -F "$CERT_NAME" >/dev/null; then
    SIGN_ID="$CERT_NAME"
  fi
  echo "Signing ${BUNDLE_ID} with ${SIGN_ID}…"
  codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_DIR"
  printf '%s\n' "$SRC_HASH" > "$STAMP"
else
  echo "Build/sign skipped - DeckerMac.swift unchanged (keeps Accessibility trust)"
fi
xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true

# Free ports so the window app can own agent + Expo
pkill -x DeckerMac 2>/dev/null || true
pkill -f 'expo start' 2>/dev/null || true
pkill -f '/Users/stevie/Decker/agent/index.js' 2>/dev/null || true
lsof -tiTCP:4242 -sTCP:LISTEN 2>/dev/null | xargs kill -9 2>/dev/null || true
lsof -tiTCP:8081 -sTCP:LISTEN 2>/dev/null | xargs kill -9 2>/dev/null || true
sleep 0.4

echo "Opening Decker window..."
open "$APP_DIR"

cat <<'TIP'

Decker Mac window:
  - Start everything / Restart / Stop / Test terminal
  - Accessibility opens only via Grant Accessibility button (not on every launch)
  - Shows exp://IP:8081 for Expo Go
  - Logs: ~/Library/Logs/decker-mac-agent.log
          ~/Library/Logs/decker-mac-expo.log
          ~/Library/Logs/decker-mac-events.log

Phone Settings (trackpad sensitivity): hamburger menu -> Settings

TIP

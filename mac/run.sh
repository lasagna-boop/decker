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
# Skip rebuild when source hash matches.
if [[ -f "$MACOS_DIR/DeckerMac" && -f "$PLIST" && "$SRC_HASH" == "$PREV_HASH" ]]; then
  NEED_BUILD=0
fi

# Sign with one pinned self-signed certificate instead of ad-hoc (-). Ad-hoc
# requirements are a per-build CDHash, so every rebuild silently voids the
# Accessibility grant. A certificate requirement survives rebuilds.
# The cert is untrusted (CSSMERR_TP_NOT_TRUSTED), so it must be looked up
# without `find-identity -v` and passed to codesign with --keychain.
CERT_NAME="Decker Mac Development"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SIGN_ID_FILE="$MAC_DIR/.decker-sign-id"

decker_cert_hashes() {
  security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null \
    | awk -v name="\"$CERT_NAME\"" 'index($0, name) { print $2 }' | sort -u
}

create_decker_cert() {
  echo "Creating local code-signing certificate: $CERT_NAME" >&2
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
  security import "$tmp/cert.p12" -k "$KEYCHAIN" \
    -P decker -A -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || true
  rm -rf "$tmp"
}

resolve_sign_id() {
  local pinned hashes
  pinned="$(cat "$SIGN_ID_FILE" 2>/dev/null || true)"
  hashes="$(decker_cert_hashes)"
  if [[ -n "$pinned" ]] && grep -qx "$pinned" <<<"$hashes"; then
    echo "$pinned"
    return
  fi
  if [[ -z "$hashes" ]]; then
    create_decker_cert
    hashes="$(decker_cert_hashes)"
  fi
  pinned="$(head -n 1 <<<"$hashes")"
  if [[ -n "$pinned" ]]; then
    printf '%s\n' "$pinned" > "$SIGN_ID_FILE"
  fi
  echo "$pinned"
}

SIGN_ID="$(resolve_sign_id)"
if [[ -z "$SIGN_ID" ]]; then
  echo "WARNING: no '$CERT_NAME' certificate; signing ad-hoc (Accessibility resets on every rebuild)."
  SIGN_ID="-"
fi
SIGN_ID_LOWER="$(tr '[:upper:]' '[:lower:]' <<<"$SIGN_ID")"

NEED_SIGN="$NEED_BUILD"
IDENTITY_CHANGED=0
if [[ "$SIGN_ID" != "-" && -d "$APP_DIR" ]]; then
  CURRENT_REQ="$(codesign -d -r- "$APP_DIR" 2>&1 || true)"
  if [[ "$CURRENT_REQ" != *"H\"$SIGN_ID_LOWER\""* ]]; then
    NEED_SIGN=1
    IDENTITY_CHANGED=1
  fi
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
  printf '%s\n' "$SRC_HASH" > "$STAMP"
else
  echo "Build skipped - DeckerMac.swift unchanged"
fi

if [[ "$NEED_SIGN" == "1" ]]; then
  echo "Signing ${BUNDLE_ID} with ${SIGN_ID}…"
  if [[ "$SIGN_ID" == "-" ]]; then
    codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_DIR"
  else
    codesign --force --deep --sign "$SIGN_ID" --keychain "$KEYCHAIN" \
      --identifier "$BUNDLE_ID" "$APP_DIR"
  fi
  if [[ "$IDENTITY_CHANGED" == "1" ]]; then
    # The old grant is bound to the previous signature and would show "On"
    # in Settings while silently failing. Clear it so Grant asks again once.
    tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
    echo "Signing identity changed: click Grant Accessibility once in the Decker window."
  fi
else
  echo "Signature unchanged (keeps Accessibility trust)"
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

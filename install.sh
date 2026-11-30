#!/bin/zsh
# Build VolumeKnob.app into ~/Applications.
#
#   ./install.sh                  build + install + open the app
#   ./install.sh --login          also start it automatically at login
#   ./install.sh --sign-locally   sign with a self-signed certificate (created once in your
#                                 login keychain) so rebuilds keep the Accessibility permission
#   ./install.sh --uninstall      remove the app and login item
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/VolumeKnob.app"
AGENT="$HOME/Library/LaunchAgents/local.volumeknob.plist"
CERT="VolumeKnob Local Signing"

LOGIN=0; SIGN_LOCALLY=0
for arg in "$@"; do
  case "$arg" in
    --login) LOGIN=1 ;;
    --sign-locally) SIGN_LOCALLY=1 ;;
    --uninstall)
      launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
      pkill -x VolumeKnob 2>/dev/null || true
      rm -rf "$APP" "$AGENT"
      echo "Removed VolumeKnob. (The \"$CERT\" certificate, if any, stays in Keychain Access.)"
      exit 0 ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

[[ "$(uname -m)" == "arm64" ]] || { echo "VolumeKnob needs an Apple Silicon Mac."; exit 1; }

mkdir -p build
swiftc -O main.swift -o build/VolumeKnob

# App icon, rendered from icon.swift.
if [[ ! -f build/AppIcon.icns || icon.swift -nt build/AppIcon.icns ]]; then
  swift icon.swift assets/icon.png >/dev/null
  rm -rf build/AppIcon.iconset && mkdir build/AppIcon.iconset
  for s in 16 32 128 256 512; do
    sips -z $s $s assets/icon.png --out "build/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) assets/icon.png --out "build/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
  rm -rf build/AppIcon.iconset
fi

# Stop a running copy first so launchd doesn't relaunch a half-installed one.
launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
pkill -x VolumeKnob 2>/dev/null || true

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/VolumeKnob "$APP/Contents/MacOS/VolumeKnob"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.volumeknob</string>
  <key>CFBundleName</key><string>VolumeKnob</string>
  <key>CFBundleExecutable</key><string>VolumeKnob</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF

# Signing. Ad-hoc signatures change on every build, so macOS forgets the Accessibility
# permission after each rebuild. A local certificate keeps the app's identity stable.
if (( SIGN_LOCALLY )) && ! security find-identity -p codesigning | grep -q "$CERT"; then
  echo "Creating \"$CERT\" certificate in your login keychain…"
  T=$(mktemp -d)
  printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=%s\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' "$CERT" > "$T/c.cnf"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/k.pem" -out "$T/c.pem" -days 3650 -config "$T/c.cnf" 2>/dev/null
  PW=$(/usr/bin/openssl rand -hex 12)
  /usr/bin/openssl pkcs12 -export -inkey "$T/k.pem" -in "$T/c.pem" -out "$T/id.p12" -passout "pass:$PW" -name "$CERT"
  security import "$T/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PW" -T /usr/bin/codesign >/dev/null
  rm -rf "$T"
fi
HASH=$(security find-identity -p codesigning | grep "$CERT" | head -1 | awk '{print $2}')
if [[ -n "$HASH" ]]; then
  codesign --force --sign "$HASH" --identifier local.volumeknob "$APP" 2>/dev/null
  echo "Signed with \"$CERT\"."
else
  codesign --force --sign - --identifier local.volumeknob "$APP" 2>/dev/null
  echo "Signed ad-hoc (re-allow Accessibility after each rebuild, or use --sign-locally)."
fi
echo "Installed $APP"

if (( LOGIN )); then
  mkdir -p "$(dirname "$AGENT")"
  cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.volumeknob</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/VolumeKnob</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
  launchctl bootstrap "gui/$(id -u)" "$AGENT"
  echo "VolumeKnob will start at login."
elif [[ -f "$AGENT" ]]; then
  launchctl bootstrap "gui/$(id -u)" "$AGENT"
else
  open "$APP"
fi

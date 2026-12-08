#!/usr/bin/env bash
# Build the Padaku iOS dev app WITH Apple signing (preserving com.apple.developer.applesignin),
# install & launch it on an iOS Simulator, and start the Metro dev server.
# Detaches to the background after the .p8 upload (logs to /tmp/build.log).
#
# Usage (from runner workspace root or inside padaku/):
#   ./scripts/run_signed_ios_sim.sh
#   ./scripts/run_signed_ios_sim.sh --key /path/to/app_store_key.p8
#   ./scripts/run_signed_ios_sim.sh --port 8085 --sim <SIM_UDID>
#   ./scripts/run_signed_ios_sim.sh --release
#   ./scripts/run_signed_ios_sim.sh --foreground

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Locate cloned padaku repo whether called from runner root or from inside padaku/
if [ -f "$PWD/app.json" ] && [ -d "$PWD/fastlane" ]; then
  PADAKU_DIR="$PWD"
elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
  PADAKU_DIR="$RUNNER_ROOT/padaku"
else
  echo "❌ Could not locate cloned 'padaku' repo (expected $RUNNER_ROOT/padaku or current directory)."
  exit 1
fi

METRO_PORT="8085"
KEY_PATH=""
SIM_UDID=""
CONFIGURATION="Debug"
DETACH=true
BUILD_LOG="/tmp/build.log"
KEY_STAGING_DIR="/tmp/padaku_signed_sim_key_$$"
CLEANUP_KEY_DIR=false

while [ $# -gt 0 ]; do
  case "$1" in
    --key)
      KEY_PATH="${2:-}"
      shift 2
      ;;
    --key=*)
      KEY_PATH="${1#*=}"
      shift
      ;;
    --port)
      METRO_PORT="${2:-8085}"
      shift 2
      ;;
    --port=*)
      METRO_PORT="${1#*=}"
      shift
      ;;
    --sim)
      SIM_UDID="${2:-}"
      shift 2
      ;;
    --sim=*)
      SIM_UDID="${1#*=}"
      shift
      ;;
    --release)
      CONFIGURATION="Release"
      shift
      ;;
    --foreground)
      DETACH=false
      shift
      ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1"
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# 1. Read Apple / ASC IDs from private padaku/fastlane/Fastfile (with env overrides)
# ---------------------------------------------------------------------------
FASTFILE="$PADAKU_DIR/fastlane/Fastfile"
read_fastfile_const() {
  local name="$1"
  if [ -f "$FASTFILE" ]; then
    sed -nE "s/^[[:space:]]*${name}[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" "$FASTFILE" | head -n 1
  fi
}

ASC_KEY_ID="${ASC_KEY_ID:-$(read_fastfile_const ASC_KEY_ID)}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-$(read_fastfile_const ASC_ISSUER_ID)}"
APPLE_TEAM_ID="${APPLE_TEAM_ID:-$(read_fastfile_const APPLE_TEAM_ID)}"
APP_IDENTIFIER="${APP_IDENTIFIER:-$(read_fastfile_const APP_IDENTIFIER)}"

if [ -z "$ASC_KEY_ID" ]; then
  read -r -p "Enter App Store Connect Key ID (ASC_KEY_ID): " ASC_KEY_ID
fi
if [ -z "$ASC_ISSUER_ID" ]; then
  read -r -p "Enter App Store Connect Issuer ID (ASC_ISSUER_ID): " ASC_ISSUER_ID
fi
if [ -z "$APPLE_TEAM_ID" ]; then
  read -r -p "Enter Apple Team ID (APPLE_TEAM_ID): " APPLE_TEAM_ID
fi

if [ -z "$ASC_KEY_ID" ] || [ -z "$ASC_ISSUER_ID" ] || [ -z "$APPLE_TEAM_ID" ]; then
  echo "❌ Missing ASC_KEY_ID, ASC_ISSUER_ID, or APPLE_TEAM_ID."
  exit 1
fi

echo "📋 Signing config loaded:"
echo "   Repo:       $PADAKU_DIR"
echo "   Team ID:    $APPLE_TEAM_ID"
echo "   ASC Key ID: $ASC_KEY_ID"
echo "   Config:     $CONFIGURATION (Metro port: $METRO_PORT)"

# ---------------------------------------------------------------------------
# 2. Obtain App Store Connect API key (.p8) via --key or ZMODEM (rz)
# ---------------------------------------------------------------------------
if [ -n "$KEY_PATH" ]; then
  if [ ! -f "$KEY_PATH" ]; then
    echo "❌ Specified key file not found: $KEY_PATH"
    exit 1
  fi
  KEY_PATH="$(cd "$(dirname "$KEY_PATH")" && pwd)/$(basename "$KEY_PATH")"
else
  mkdir -p "$KEY_STAGING_DIR"
  chmod 700 "$KEY_STAGING_DIR"
  CLEANUP_KEY_DIR=true

  echo ""
  echo "📤 Starting ZMODEM transfer. Please upload 'app_store_key.p8' (or AuthKey_*.p8) now..."
  (
    cd "$KEY_STAGING_DIR"
    rz
  )

  KEY_PATH="$(find "$KEY_STAGING_DIR" -maxdepth 1 -type f -name "*.p8" -print -quit)"
  if [ -z "$KEY_PATH" ]; then
    rm -rf "$KEY_STAGING_DIR"
    echo "❌ No .p8 key file received in $KEY_STAGING_DIR."
    exit 1
  fi
  chmod 600 "$KEY_PATH"
fi

echo "🔑 Using API key: $KEY_PATH"

run_build_and_launch() {
  set -euo pipefail

  cleanup_staged_key() {
    if [ "$CLEANUP_KEY_DIR" = true ] && [ -d "$KEY_STAGING_DIR" ]; then
      rm -rf "$KEY_STAGING_DIR"
    fi
  }
  trap cleanup_staged_key EXIT

  # ---------------------------------------------------------------------------
  # 3. Prepare iOS project (preserving com.apple.developer.applesignin)
  # ---------------------------------------------------------------------------
  cd "$PADAKU_DIR"

  echo ""
  echo "📦 Installing JS dependencies..."
  yarn install

  echo "🛠️ Running Expo prebuild for iOS (keeping Apple Sign-In entitlement intact)..."
  npx expo prebuild --platform ios

  echo "🥥 Ensuring CocoaPods are installed..."
  npx pod-install ios

  XCWORKSPACE="$(find "$PADAKU_DIR/ios" -maxdepth 1 -name "*.xcworkspace" -print -quit)"
  XCODEPROJ="$(find "$PADAKU_DIR/ios" -maxdepth 1 -name "*.xcodeproj" -print -quit)"
  if [ -z "$XCWORKSPACE" ] || [ -z "$XCODEPROJ" ]; then
    echo "❌ Could not find .xcworkspace or .xcodeproj in $PADAKU_DIR/ios"
    exit 1
  fi
  SCHEME="$(basename "$XCODEPROJ" .xcodeproj)"
  echo "📐 Workspace: $(basename "$XCWORKSPACE") | Scheme: $SCHEME"

  ENTITLEMENTS_FILE="$(find "$PADAKU_DIR/ios" -maxdepth 2 -name "*.entitlements" -print -quit)"
  if [ -n "$ENTITLEMENTS_FILE" ] && /usr/libexec/PlistBuddy -c "Print :com.apple.developer.applesignin" "$ENTITLEMENTS_FILE" >/dev/null 2>&1; then
    echo "✅ Verified com.apple.developer.applesignin in $(basename "$ENTITLEMENTS_FILE")"
  else
    echo "⚠️ Warning: com.apple.developer.applesignin not found in entitlements file ($ENTITLEMENTS_FILE)"
  fi

  # ---------------------------------------------------------------------------
  # 4. Ensure an iOS Simulator is booted
  # ---------------------------------------------------------------------------
  if [ -z "$SIM_UDID" ]; then
    SIM_UDID="$(xcrun simctl list devices booted -j | python3 -c '
import json, sys
data = json.load(sys.stdin)
for runtime, devs in data.get("devices", {}).items():
    for d in devs:
        if d.get("state") == "Booted" and "iPhone" in d.get("name", ""):
            print(d["udid"])
            sys.exit(0)
' 2>/dev/null || true)"
  fi

  if [ -z "$SIM_UDID" ]; then
    SIM_UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
data = json.load(sys.stdin)
candidates = []
for runtime, devs in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    ver = (int(m.group(1)), int(m.group(2))) if m else (0, 0)
    for d in devs:
        name = d.get("name", "")
        if d.get("isAvailable") and "iPhone" in name and "SE" not in name:
            candidates.append((ver, name, d["udid"]))
if not candidates:
    for runtime, devs in data.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        for d in devs:
            if d.get("isAvailable") and "iPhone" in d.get("name", ""):
                candidates.append(((0, 0), d.get("name", ""), d["udid"]))
if candidates:
    candidates.sort(reverse=True)
    print(candidates[0][2])
' 2>/dev/null || true)"

    if [ -z "$SIM_UDID" ]; then
      echo "❌ No available iPhone simulator found."
      exit 1
    fi

    echo "📱 Booting iOS Simulator ($SIM_UDID)..."
    xcrun simctl boot "$SIM_UDID" || true
    xcrun simctl bootstatus "$SIM_UDID" -b
    open -a Simulator || true
  else
    echo "📱 Using already-booted Simulator ($SIM_UDID)"
  fi

  # ---------------------------------------------------------------------------
  # 5. Prepare unlocked temporary Keychain so headless codesign never hangs
  # ---------------------------------------------------------------------------
  KEYCHAIN_PATH="$HOME/Library/Keychains/sim-build.keychain-db"
  KEYCHAIN_PASS="sim-build-temp"

  if [ ! -f "$KEYCHAIN_PATH" ]; then
    security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
  fi
  security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
  security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
  security default-keychain -d user -s "$KEYCHAIN_PATH"
  security list-keychains -d user -s "$KEYCHAIN_PATH" "$HOME/Library/Keychains/login.keychain-db"

  # ---------------------------------------------------------------------------
  # 6. Build signed Simulator app via xcodebuild + App Store Connect API Key
  # ---------------------------------------------------------------------------
  DERIVED_DATA_PATH="$HOME/Library/Developer/Xcode/DerivedData/padaku-signed-sim"

  echo ""
  echo "🔨 Building signed $CONFIGURATION Simulator app..."
  echo "   (Using -allowProvisioningUpdates with your ASC API key)"

  RCT_METRO_PORT="$METRO_PORT" xcodebuild build \
    -workspace "$XCWORKSPACE" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -sdk iphonesimulator \
    -destination "id=$SIM_UDID" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID" \
    DEVELOPMENT_TEAM="$APPLE_TEAM_ID" \
    CODE_SIGN_STYLE=Automatic

  APP_PATH="$(find "$DERIVED_DATA_PATH/Build/Products/${CONFIGURATION}-iphonesimulator" -maxdepth 1 -name "*.app" -print -quit)"
  if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "❌ Build succeeded but could not locate .app bundle in $DERIVED_DATA_PATH/Build/Products/${CONFIGURATION}-iphonesimulator"
    exit 1
  fi

  echo ""
  echo "🔍 Verifying embedded entitlements on $(basename "$APP_PATH"):"
  SIM_XCENT="$(find "$DERIVED_DATA_PATH/Build/Intermediates.noindex" -name "*-Simulated.xcent" -print -quit 2>/dev/null || true)"
  if [ -n "$SIM_XCENT" ] && grep -q "com.apple.developer.applesignin" "$SIM_XCENT"; then
    echo "✅ Simulator binary includes com.apple.developer.applesignin ($(basename "$SIM_XCENT"))!"
  elif codesign -d --entitlements - --xml "$APP_PATH" 2>/dev/null | grep -q "com.apple.developer.applesignin"; then
    echo "✅ Signed binary includes com.apple.developer.applesignin!"
  else
    echo "⚠️ Warning: com.apple.developer.applesignin was NOT detected in entitlements."
  fi

  # Clean up temporary staged key immediately after signing finishes
  cleanup_staged_key
  CLEANUP_KEY_DIR=false

  # ---------------------------------------------------------------------------
  # 7. Install app, start Metro dev server (for Debug), and launch
  # ---------------------------------------------------------------------------
  BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP_PATH/Info.plist" 2>/dev/null || echo "${APP_IDENTIFIER:-app.puzzle.padaku}")"
  APP_SCHEME="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("scheme","padaku"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo "padaku")"

  echo ""
  echo "📲 Installing $BUNDLE_ID onto Simulator ($SIM_UDID)..."
  xcrun simctl install "$SIM_UDID" "$APP_PATH"

  if [ "$CONFIGURATION" = "Debug" ]; then
    echo "🚀 Starting Metro dev server on port $METRO_PORT (log: /tmp/metro.log)..."
    lsof -ti :"$METRO_PORT" | xargs kill -9 2>/dev/null || true
    nohup env RCT_METRO_PORT="$METRO_PORT" npx expo start --dev-client --port "$METRO_PORT" --localhost > /tmp/metro.log 2>&1 &
    disown

    echo "⏳ Waiting for Metro on http://127.0.0.1:$METRO_PORT/status ..."
    METRO_READY=false
    for _ in $(seq 1 30); do
      if curl -fsS "http://127.0.0.1:${METRO_PORT}/status" 2>/dev/null | grep -q "packager-status:running"; then
        METRO_READY=true
        break
      fi
      sleep 1
    done

    if [ "$METRO_READY" = true ]; then
      echo "✅ Metro is running on port $METRO_PORT"
    else
      echo "⚠️ Metro did not respond within 30s — check /tmp/metro.log"
    fi

    DEV_CLIENT_URL="${APP_SCHEME}://expo-development-client/?url=http%3A%2F%2F127.0.0.1%3A${METRO_PORT}"
    echo "▶️ Launching $BUNDLE_ID connected to Metro..."
    xcrun simctl launch "$SIM_UDID" "$BUNDLE_ID" || true
    sleep 1
    xcrun simctl openurl "$SIM_UDID" "$DEV_CLIENT_URL" || true
  else
    echo "▶️ Launching Release build ($BUNDLE_ID)..."
    xcrun simctl launch "$SIM_UDID" "$BUNDLE_ID"
  fi

  echo ""
  echo "=========================================================="
  echo "✅ SIGNED iOS SIMULATOR APP RUNNING!"
  echo "   Simulator:  $SIM_UDID"
  echo "   Bundle ID:  $BUNDLE_ID"
  if [ "$CONFIGURATION" = "Debug" ]; then
  echo "   Metro log:  tail -f /tmp/metro.log"
  fi
  echo "   Build log:  $BUILD_LOG"
  echo ""
  echo "👉 Next steps to test Sign in with Apple:"
  echo "   1. Start browser viewer:  $RUNNER_ROOT/scripts/start_remote_viewer.sh"
  echo "   2. Open Simulator's iOS Settings app and sign into your Apple ID"
  echo "      (required on Simulator or Apple Sign-In returns Error 1000)."
  echo "   3. Open Padaku -> Account -> Sign in with Apple -> Delete Account."
  echo "=========================================================="
}

if [ "$DETACH" = true ]; then
  echo ""
  echo "🚀 Key received! Detaching signed Simulator build to background..."
  echo "👉 You can safely close or reuse this terminal."
  echo "📜 Monitor build progress with: tail -f $BUILD_LOG"
  (
    trap '' HUP
    run_build_and_launch
  ) > "$BUILD_LOG" 2>&1 < /dev/null &
  disown
else
  run_build_and_launch 2>&1 | tee "$BUILD_LOG"
fi

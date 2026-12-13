#!/usr/bin/env bash
# Install and launch a prebuilt iOS Simulator .app (or .app.tar.gz / .zip) on the macOS runner
# in ~5 seconds — no yarn install, expo prebuild, pod install, or xcodebuild needed.
#
# Usage:
#   ./scripts/run_ios_sim_app.sh                             # Receive .app.tar.gz via Zmodem (rz)
#   ./scripts/run_ios_sim_app.sh /tmp/padaku-sim-*.app.tar.gz
#   ./scripts/run_ios_sim_app.sh --url https://tmpfiles.org/dl/...
#   ./scripts/run_ios_sim_app.sh --sim <SIM_UDID> /path/to/Padaku.app.tar.gz
#   ./scripts/run_ios_sim_app.sh --metro --port 8085 /path/to/padaku-sim-debug.app.tar.gz
#
# Options:
#   -u, --url <https://...>   Download the .app.tar.gz / .zip archive from this URL first
#       --sim <UDID>          Target Simulator UDID (default: booted iPhone, or auto-boot newest iPhone)
#       --metro               Start Metro dev server & open dev-client URL (for Debug .app builds)
#       --port <num>          Metro port when --metro is enabled (default: 8085)
#       --no-launch           Install onto Simulator without launching
#   -h, --help                Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

INPUT_PATH=""
INPUT_URL=""
SIM_UDID=""
START_METRO=false
METRO_PORT="8085"
DO_LAUNCH=true

while [ $# -gt 0 ]; do
  case "$1" in
    -u|--url)
      INPUT_URL="${2:-}"
      if [ -z "$INPUT_URL" ]; then
        echo "❌ --url requires an HTTPS URL."
        exit 1
      fi
      shift 2
      ;;
    --url=*)
      INPUT_URL="${1#*=}"
      shift
      ;;
    --sim)
      SIM_UDID="${2:-}"
      if [ -z "$SIM_UDID" ]; then
        echo "❌ --sim requires a Simulator UDID."
        exit 1
      fi
      shift 2
      ;;
    --sim=*)
      SIM_UDID="${1#*=}"
      shift
      ;;
    --metro)
      START_METRO=true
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
    --no-launch)
      DO_LAUNCH=false
      shift
      ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    -*)
      echo "❌ Unknown argument: $1"
      echo "Run '$0 --help' for usage."
      exit 1
      ;;
    *)
      INPUT_PATH="$1"
      shift
      ;;
  esac
done

WORK_DIR="/tmp/padaku_sim_app_install"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"

# -----------------------------------------------------------------------------
# 1. Obtain .app bundle (local path, URL, or Zmodem rz)
# -----------------------------------------------------------------------------
SOURCE_ITEM=""

if [ -n "$INPUT_URL" ]; then
  echo "⬇️ Downloading archive from $INPUT_URL ..."
  ARCHIVE_DL="$WORK_DIR/downloaded_app.archive"
  curl -fL --progress-bar "$INPUT_URL" -o "$ARCHIVE_DL"
  SOURCE_ITEM="$ARCHIVE_DL"
elif [ -n "$INPUT_PATH" ]; then
  if [ ! -e "$INPUT_PATH" ]; then
    echo "❌ File or directory not found: $INPUT_PATH"
    exit 1
  fi
  SOURCE_ITEM="$INPUT_PATH"
else
  echo "📤 Starting ZMODEM transfer. Please send your 'padaku-sim-*.app.tar.gz' (or .zip) now..."
  (
    cd "$WORK_DIR"
    rz
  )
  SOURCE_ITEM="$(find "$WORK_DIR" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tgz' -o -name '*.zip' \) | head -n 1 || true)"
  if [ -z "$SOURCE_ITEM" ]; then
    echo "❌ No .tar.gz / .tgz / .zip file received."
    exit 1
  fi
fi

APP_PATH=""
if [ -d "$SOURCE_ITEM" ] && [[ "$SOURCE_ITEM" == *.app ]]; then
  APP_PATH="$SOURCE_ITEM"
else
  EXTRACT_DIR="$WORK_DIR/extracted"
  mkdir -p "$EXTRACT_DIR"
  echo "📦 Extracting $(basename "$SOURCE_ITEM")..."
  if tar -tzf "$SOURCE_ITEM" >/dev/null 2>&1; then
    tar -xzf "$SOURCE_ITEM" -C "$EXTRACT_DIR"
  elif unzip -tq "$SOURCE_ITEM" >/dev/null 2>&1; then
    unzip -q "$SOURCE_ITEM" -d "$EXTRACT_DIR"
  else
    echo "❌ Unsupported archive format (expected .tar.gz or .zip): $SOURCE_ITEM"
    exit 1
  fi
  APP_PATH="$(find "$EXTRACT_DIR" -maxdepth 3 -type d -name '*.app' | head -n 1 || true)"
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
  echo "❌ Could not find a .app bundle inside $SOURCE_ITEM"
  exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP_PATH/Info.plist" 2>/dev/null || echo 'app.puzzle.padaku')"
APP_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Info.plist" 2>/dev/null || echo '?')"
APP_BUILD="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Info.plist" 2>/dev/null || echo '?')"
HAS_BUNDLE="no"
if [ -f "$APP_PATH/main.jsbundle" ]; then
  HAS_BUNDLE="yes (standalone Release)"
fi

# Verify ad-hoc signature so Apple Silicon simulator accepts it cleanly
codesign --verify --deep --strict "$APP_PATH" 2>/dev/null || codesign --force --deep --sign - "$APP_PATH"

echo "📱 App ready: $(basename "$APP_PATH") ($BUNDLE_ID v$APP_VER/$APP_BUILD, bundled JS: $HAS_BUNDLE)"

# -----------------------------------------------------------------------------
# 2. Detect or boot an iOS Simulator
# -----------------------------------------------------------------------------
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
fi

echo "🚀 Ensuring iOS Simulator is booted ($SIM_UDID)..."
xcrun simctl boot "$SIM_UDID" 2>/dev/null || true
xcrun simctl bootstatus "$SIM_UDID" -b
open -a Simulator || true

# -----------------------------------------------------------------------------
# 3. Install & Launch
# -----------------------------------------------------------------------------
echo "📲 Installing $BUNDLE_ID onto Simulator ($SIM_UDID)..."
xcrun simctl terminate "$SIM_UDID" "$BUNDLE_ID" 2>/dev/null || true
xcrun simctl install "$SIM_UDID" "$APP_PATH"

if [ "$DO_LAUNCH" = true ]; then
  if [ "$START_METRO" = true ]; then
    PADAKU_DIR=""
    if [ -f "$PWD/app.json" ] && [ -f "$PWD/package.json" ]; then
      PADAKU_DIR="$PWD"
    elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
      PADAKU_DIR="$RUNNER_ROOT/padaku"
    fi

    if [ -n "$PADAKU_DIR" ]; then
      echo "🚀 Starting Metro dev server on port $METRO_PORT (log: /tmp/metro.log)..."
      lsof -ti :"$METRO_PORT" | xargs kill -9 2>/dev/null || true
      (
        cd "$PADAKU_DIR"
        nohup env RCT_METRO_PORT="$METRO_PORT" npx expo start --dev-client --port "$METRO_PORT" --localhost > /tmp/metro.log 2>&1 &
        disown
      )
      for _ in $(seq 1 30); do
        if curl -fsS "http://127.0.0.1:${METRO_PORT}/status" 2>/dev/null | grep -q "packager-status:running"; then
          echo "✅ Metro is running on port $METRO_PORT"
          break
        fi
        sleep 1
      done
    else
      echo "⚠️ --metro requested but 'padaku' repo not found; launching app only."
    fi

    xcrun simctl launch "$SIM_UDID" "$BUNDLE_ID" || true
    sleep 1
    xcrun simctl openurl "$SIM_UDID" "padaku://expo-development-client/?url=http%3A%2F%2F127.0.0.1%3A${METRO_PORT}" || true
  else
    echo "▶️ Launching $BUNDLE_ID..."
    xcrun simctl launch "$SIM_UDID" "$BUNDLE_ID"
  fi
fi

echo ""
echo "=========================================================="
echo "✅ PADAKU RUNNING ON iOS SIMULATOR!"
echo "   Simulator:  $SIM_UDID"
echo "   App:        $BUNDLE_ID (v$APP_VER / $APP_BUILD)"
echo "   Bundled JS: $HAS_BUNDLE"
echo "   Screenshot: cap"
echo "   Viewer:     ./scripts/start_remote_viewer.sh"
echo "=========================================================="

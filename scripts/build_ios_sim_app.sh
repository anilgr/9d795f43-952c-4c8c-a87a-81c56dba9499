#!/usr/bin/env bash
# Build a reusable iOS Simulator .app bundle (.app.tar.gz) for Padaku on the macOS runner,
# optionally checking out/pulling a branch, running yarn install, expo prebuild & pod install,
# archiving the .app, and uploading it via sz.sh for an instant HTTPS download link.
#
# Reuse the resulting .app.tar.gz in any future macOS runner session in ~5 seconds via:
#   ./scripts/run_ios_sim_app.sh --url <download-url>
#   ./scripts/run_ios_sim_app.sh   (uploads local .app.tar.gz via Zmodem rz)
#
# Usage (from runner workspace root or inside padaku/):
#   ./scripts/build_ios_sim_app.sh
#   ./scripts/build_ios_sim_app.sh --branch feat/extend-dictionary-kittel
#   ./scripts/build_ios_sim_app.sh --branch development --debug
#   ./scripts/build_ios_sim_app.sh --branch development --test-mode --auto-kill
#
# Options:
#   -b, --branch <name>   Fetch, checkout, and pull this branch before building
#       --pull            Pull latest commits on the currently checked-out branch
#       --release         Build standalone Release Simulator .app (bundled JS, no Metro) [default]
#       --debug           Build Debug Simulator .app (Metro dev client)
#       --no-clean        Skip --clean on expo prebuild (faster when native deps didn't change)
#       --test-mode       Build with EXPO_PUBLIC_TEST_MODE=true
#   -f, --foreground      Run in foreground instead of detaching to /tmp/ios_sim_build.log
#   -a, --auto-download   Also trigger Zmodem browser download (only effective with --foreground)
#       --auto-kill       Touch /tmp/stop_debug after build & upload complete
#   -h, --help            Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BRANCH=""
PULL_CURRENT=false
VARIANT="release"
CLEAN_PREBUILD=true
TEST_MODE=false
DETACH=true
AUTO_DOWNLOAD=false
AUTO_KILL=false
BUILD_LOG="/tmp/ios_sim_build.log"
URL_FILE="/tmp/ios_sim_app_url.txt"

while [ $# -gt 0 ]; do
  case "$1" in
    -b|--branch)
      BRANCH="${2:-}"
      if [ -z "$BRANCH" ]; then
        echo "❌ --branch requires a branch name."
        exit 1
      fi
      shift 2
      ;;
    --branch=*)
      BRANCH="${1#*=}"
      shift
      ;;
    --pull)
      PULL_CURRENT=true
      shift
      ;;
    --release)
      VARIANT="release"
      shift
      ;;
    --debug)
      VARIANT="debug"
      shift
      ;;
    --no-clean)
      CLEAN_PREBUILD=false
      shift
      ;;
    --test-mode)
      TEST_MODE=true
      shift
      ;;
    -f|--foreground)
      DETACH=false
      shift
      ;;
    -a|--auto-download)
      AUTO_DOWNLOAD=true
      shift
      ;;
    --auto-kill)
      AUTO_KILL=true
      shift
      ;;
    -h|--help)
      sed -n '2,26p' "$0"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1"
      echo "Run '$0 --help' for usage."
      exit 1
      ;;
  esac
done

# Locate cloned padaku repo whether called from runner root or from inside padaku/
if [ -f "$PWD/app.json" ] && [ -f "$PWD/package.json" ]; then
  PADAKU_DIR="$PWD"
elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
  PADAKU_DIR="$RUNNER_ROOT/padaku"
else
  echo "❌ Could not locate cloned 'padaku' repo (expected $RUNNER_ROOT/padaku or current directory)."
  exit 1
fi

SZ_CMD=""
if [ -x "$SCRIPT_DIR/sz.sh" ]; then
  SZ_CMD="$SCRIPT_DIR/sz.sh"
elif command -v sz.sh >/dev/null 2>&1; then
  SZ_CMD="$(command -v sz.sh)"
fi

if [ "$VARIANT" = "debug" ]; then
  CONFIGURATION="Debug"
else
  CONFIGURATION="Release"
fi

echo "📋 iOS Simulator .app Build Plan:"
echo "   Repo:         $PADAKU_DIR"
echo "   Branch:       ${BRANCH:-$(git -C "$PADAKU_DIR" branch --show-current 2>/dev/null || echo '(current)')}"
echo "   Variant:      $VARIANT ($CONFIGURATION, arch: $(uname -m))"
echo "   Prebuild:     $([ "$CLEAN_PREBUILD" = true ] && echo 'clean' || echo 'incremental')"
echo "   Test mode:    $TEST_MODE"
echo "   Auto-kill:    $AUTO_KILL"
echo "   Mode:         $([ "$DETACH" = true ] && echo "detached (log: $BUILD_LOG)" || echo 'foreground')"

run_ios_sim_build_flow() {
  set -euo pipefail
  cd "$PADAKU_DIR"

  # ---------------------------------------------------------------------------
  # 1. Select latest installed Xcode
  # ---------------------------------------------------------------------------
  if [ "$(uname -s)" = "Darwin" ]; then
    LATEST_XCODE="$(ls /Applications 2>/dev/null | grep '^Xcode' | sort -Vr | head -n 1 || true)"
    if [ -n "$LATEST_XCODE" ] && [ -d "/Applications/$LATEST_XCODE/Contents/Developer" ]; then
      echo "🔧 Selecting Xcode: $LATEST_XCODE"
      sudo xcode-select -s "/Applications/$LATEST_XCODE/Contents/Developer" || true
    fi
  fi

  SIM_ARCH="$(uname -m)"

  echo ""
  echo "🔧 Toolchain:"
  echo "   Xcode:        $(xcodebuild -version 2>/dev/null | tr '\n' ' ' || echo 'missing')"
  echo "   Arch:         $SIM_ARCH"
  echo "   Node:         $(node -v 2>/dev/null || echo 'missing')"
  echo "   Yarn:         $(yarn -v 2>/dev/null || echo 'missing')"
  echo "   CocoaPods:    $(pod --version 2>/dev/null || echo 'missing')"

  # ---------------------------------------------------------------------------
  # 2. Checkout / Pull target branch
  # ---------------------------------------------------------------------------
  if [ -n "$BRANCH" ]; then
    echo ""
    echo "🌿 Fetching & checking out branch '$BRANCH'..."
    git fetch origin "$BRANCH"
    if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
      git checkout "$BRANCH"
      git pull --ff-only origin "$BRANCH"
    else
      git checkout -b "$BRANCH" "origin/$BRANCH"
    fi
  elif [ "$PULL_CURRENT" = true ]; then
    CURRENT_BRANCH="$(git branch --show-current)"
    echo ""
    echo "⬇️ Pulling latest commits on '$CURRENT_BRANCH'..."
    git pull --ff-only origin "$CURRENT_BRANCH"
  fi

  ACTIVE_BRANCH="$(git branch --show-current 2>/dev/null || git rev-parse --short HEAD)"
  SHORT_SHA="$(git rev-parse --short HEAD)"
  VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("version","unknown"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo 'unknown')"
  BUILD_NUM="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("ios",{}).get("buildNumber","unknown"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo 'unknown')"
  echo "📍 Building ref: $ACTIVE_BRANCH @ $SHORT_SHA (v$VERSION / build $BUILD_NUM)"

  # ---------------------------------------------------------------------------
  # 3. Install JS dependencies, run Expo iOS prebuild & install CocoaPods
  # ---------------------------------------------------------------------------
  echo ""
  echo "📦 Installing JS dependencies..."
  yarn install --frozen-lockfile || yarn install

  echo ""
  if [ "$CLEAN_PREBUILD" = true ]; then
    echo "🛠️ Running clean Expo iOS prebuild..."
    npx expo prebuild --platform ios --clean
  else
    echo "🛠️ Running incremental Expo iOS prebuild..."
    npx expo prebuild --platform ios
  fi

  # Strip Apple Sign-In entitlement for unsigned Simulator builds (prevents keychain/provisioning errors)
  find "$PADAKU_DIR/ios" -maxdepth 2 -name "*.entitlements" -print \
    -exec /usr/libexec/PlistBuddy -c "Delete :com.apple.developer.applesignin" {} \; 2>/dev/null || true

  echo ""
  echo "🥥 Installing CocoaPods..."
  (
    cd "$PADAKU_DIR/ios"
    pod install --repo-update
  )

  # ---------------------------------------------------------------------------
  # 4. Build iphonesimulator .app via xcodebuild (ad-hoc signed for Apple Silicon)
  # ---------------------------------------------------------------------------
  XCWORKSPACE="$(find "$PADAKU_DIR/ios" -maxdepth 1 -name "*.xcworkspace" -print -quit)"
  XCODEPROJ="$(find "$PADAKU_DIR/ios" -maxdepth 1 -name "*.xcodeproj" -print -quit)"
  if [ -z "$XCWORKSPACE" ] || [ -z "$XCODEPROJ" ]; then
    echo "❌ Could not find .xcworkspace or .xcodeproj in $PADAKU_DIR/ios"
    exit 1
  fi
  SCHEME="$(basename "$XCODEPROJ" .xcodeproj)"
  DERIVED_DATA_PATH="$HOME/Library/Developer/Xcode/DerivedData/padaku-sim-${VARIANT}"

  if [ "$TEST_MODE" = true ]; then
    export EXPO_PUBLIC_TEST_MODE="true"
  else
    export EXPO_PUBLIC_TEST_MODE="false"
  fi

  echo ""
  echo "🔨 Building iOS Simulator $CONFIGURATION .app (scheme=$SCHEME, arch=$SIM_ARCH)..."
  xcodebuild build \
    -workspace "$XCWORKSPACE" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -sdk iphonesimulator \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    ARCHS="$SIM_ARCH" \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=YES \
    DEVELOPMENT_TEAM="" \
    PROVISIONING_PROFILE_SPECIFIER=""

  PRODUCTS_DIR="$DERIVED_DATA_PATH/Build/Products/${CONFIGURATION}-iphonesimulator"
  SRC_APP="$(find "$PRODUCTS_DIR" -maxdepth 1 -name "*.app" -print -quit)"
  if [ -z "$SRC_APP" ] || [ ! -d "$SRC_APP" ]; then
    echo "❌ Build finished but .app bundle not found in: $PRODUCTS_DIR"
    exit 1
  fi

  if [ "$CONFIGURATION" = "Release" ] && [ ! -f "$SRC_APP/main.jsbundle" ]; then
    echo "⚠️ Warning: main.jsbundle not found inside Release .app bundle ($SRC_APP)"
  fi

  # Ensure ad-hoc signature is valid (required on Apple Silicon iOS Simulators)
  codesign --verify --deep --strict "$SRC_APP" 2>/dev/null || codesign --force --deep --sign - "$SRC_APP"

  # ---------------------------------------------------------------------------
  # 5. Archive .app bundle (.app.tar.gz) & upload via sz.sh
  # ---------------------------------------------------------------------------
  SAFE_BRANCH="$(printf '%s' "$ACTIVE_BRANCH" | sed 's/[^A-Za-z0-9._-]/-/g; s/^-*//; s/-*$//')"
  TEST_SUFFIX="$( [ "$TEST_MODE" = true ] && echo "-test" || echo "" )"
  APP_BASENAME="$(basename "$SRC_APP")"
  OUT_ARCHIVE="/tmp/padaku-sim-${SAFE_BRANCH}-v${VERSION}-${BUILD_NUM}-${VARIANT}${TEST_SUFFIX}-${SIM_ARCH}-${SHORT_SHA}.app.tar.gz"

  echo ""
  echo "🗜️ Archiving $APP_BASENAME -> $OUT_ARCHIVE ..."
  COPYFILE_DISABLE=1 tar -czf "$OUT_ARCHIVE" -C "$PRODUCTS_DIR" "$APP_BASENAME"
  ARCHIVE_SIZE="$(du -h "$OUT_ARCHIVE" | cut -f1)"

  echo "✅ iOS Simulator .app archived successfully!"
  echo "   App:     $SRC_APP"
  echo "   Archive: $OUT_ARCHIVE ($ARCHIVE_SIZE)"

  if [ -n "$SZ_CMD" ]; then
    echo ""
    if [ "$AUTO_DOWNLOAD" = true ] && [ "$DETACH" = false ]; then
      "$SZ_CMD" --auto "$OUT_ARCHIVE"
    else
      SZ_OUTPUT="$("$SZ_CMD" "$OUT_ARCHIVE")"
      printf '%s\n' "$SZ_OUTPUT"
      DOWNLOAD_URL="$(printf '%s\n' "$SZ_OUTPUT" | grep -Eo 'https://[^[:space:]]+' | head -n 1 || true)"
      if [ -n "$DOWNLOAD_URL" ]; then
        printf '%s\n' "$DOWNLOAD_URL" > "$URL_FILE"
        echo "💾 Download link saved to: $URL_FILE"
      fi
    fi
  else
    echo "⚠️ sz.sh not found; download manually with: dl $OUT_ARCHIVE"
  fi

  echo ""
  echo "=========================================================="
  echo "✅ iOS SIMULATOR .APP READY!"
  echo "   Branch:    $ACTIVE_BRANCH ($SHORT_SHA)"
  echo "   Variant:   $VARIANT ($CONFIGURATION, $SIM_ARCH)"
  echo "   Archive:   $OUT_ARCHIVE ($ARCHIVE_SIZE)"
  if [ -f "$URL_FILE" ]; then
  echo "   Download:  $(cat "$URL_FILE")"
  fi
  echo "   Reuse in future runner:"
  echo "     ./scripts/run_ios_sim_app.sh --url <download-url>"
  echo "     ./scripts/run_ios_sim_app.sh   (send archive via Zmodem rz)"
  echo "   Log:       $BUILD_LOG"
  echo "=========================================================="

  if [ "$AUTO_KILL" = true ]; then
    echo "🛑 Auto-kill enabled — triggering /tmp/stop_debug..."
    touch /tmp/stop_debug
  fi
}

if [ "$DETACH" = true ]; then
  echo ""
  echo "🚀 Detaching iOS Simulator .app build to background..."
  echo "👉 Monitor progress with: tail -f $BUILD_LOG"
  echo "👉 Final download URL will also be saved to: $URL_FILE"
  (
    trap '' HUP
    run_ios_sim_build_flow
  ) > "$BUILD_LOG" 2>&1 < /dev/null &
  disown
else
  run_ios_sim_build_flow 2>&1 | tee "$BUILD_LOG"
fi

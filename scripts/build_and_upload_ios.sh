#!/usr/bin/env bash
# Build a signed release iOS IPA for Padaku on the macOS runner and optionally
# upload it to App Store Connect (TestFlight / App Store).
#
# Usage (from runner workspace root or inside padaku/):
#   ./scripts/build_and_upload_ios.sh
#   ./scripts/build_and_upload_ios.sh --branch development --auto-kill
#   ./scripts/build_and_upload_ios.sh --branch feat/extend-dictionary-kittel --no-upload
#
# Options:
#   -b, --branch <name>   Fetch, checkout, and pull this branch before building
#       --pull            Pull latest commits on the currently checked-out branch
#       --no-upload       Build signed IPA only; skip App Store Connect upload
#       --no-clean        Skip --clean on expo prebuild
#   -f, --foreground      Run in foreground instead of detaching to /tmp/ios_build.log
#       --auto-kill       Touch /tmp/stop_debug after build & upload succeed
#   -h, --help            Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BRANCH=""
PULL_CURRENT=false
DO_UPLOAD=true
CLEAN_PREBUILD=true
DETACH=true
AUTO_KILL=false
BUILD_LOG="/tmp/ios_build.log"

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
    --no-upload)
      DO_UPLOAD=false
      shift
      ;;
    --no-clean)
      CLEAN_PREBUILD=false
      shift
      ;;
    -f|--foreground)
      DETACH=false
      shift
      ;;
    --auto-kill)
      AUTO_KILL=true
      shift
      ;;
    -h|--help)
      sed -n '2,17p' "$0"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1"
      echo "Run '$0 --help' for usage."
      exit 1
      ;;
  esac
done

if [ -f "$PWD/app.json" ] && [ -f "$PWD/package.json" ]; then
  PADAKU_DIR="$PWD"
elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
  PADAKU_DIR="$RUNNER_ROOT/padaku"
else
  echo "❌ Could not locate cloned 'padaku' repo (expected $RUNNER_ROOT/padaku or current directory)."
  exit 1
fi

# -----------------------------------------------------------------------------
# Receive secrets via ZMODEM into an isolated, private temp directory
# -----------------------------------------------------------------------------
SECRETS_DIR="$(mktemp -d /tmp/padaku_ios_secrets.XXXXXX)"
chmod 700 "$SECRETS_DIR"
HANDED_OFF=false
cleanup_on_early_exit() {
  if [ "$HANDED_OFF" = false ]; then
    rm -rf "$SECRETS_DIR"
  fi
}
trap cleanup_on_early_exit EXIT

echo "📤 Starting ZMODEM transfer into private staging directory..."
echo "👉 Please send '.env' (or 'env') and 'app_store_key.p8' now..."

(
  cd "$SECRETS_DIR"
  rz
)

if [ -f "$SECRETS_DIR/env" ]; then
  mv "$SECRETS_DIR/env" "$SECRETS_DIR/.env"
elif [ ! -f "$SECRETS_DIR/.env" ]; then
  echo "❌ Error: Could not find 'env' or '.env' in uploaded files!"
  exit 1
fi

# Strip Windows CRLF endings safely without inserting extra blank lines
tr -d '\r' < "$SECRETS_DIR/.env" > "$SECRETS_DIR/.env.tmp"
mv "$SECRETS_DIR/.env.tmp" "$SECRETS_DIR/.env"
chmod 600 "$SECRETS_DIR/.env"

P8_FILE="$(find "$SECRETS_DIR" -maxdepth 1 -type f -name '*.p8' | head -n 1 || true)"
if [ -z "$P8_FILE" ]; then
  echo "❌ Error: Could not find a .p8 App Store Connect key file in uploaded files!"
  exit 1
fi
if [ "$P8_FILE" != "$SECRETS_DIR/app_store_key.p8" ]; then
  mv "$P8_FILE" "$SECRETS_DIR/app_store_key.p8"
fi
chmod 600 "$SECRETS_DIR/app_store_key.p8"

echo ""
echo "📋 iOS Release Build Plan:"
echo "   Repo:         $PADAKU_DIR"
echo "   Branch:       ${BRANCH:-$(git -C "$PADAKU_DIR" branch --show-current 2>/dev/null || echo '(current)')}"
echo "   Prebuild:     $([ "$CLEAN_PREBUILD" = true ] && echo 'clean' || echo 'incremental')"
echo "   Upload:       $([ "$DO_UPLOAD" = true ] && echo 'yes (App Store Connect)' || echo 'no (--no-upload)')"
echo "   Auto-kill:    $AUTO_KILL"
echo "   Mode:         $([ "$DETACH" = true ] && echo "detached (log: $BUILD_LOG)" || echo 'foreground')"

run_ios_release_flow() {
  set -euo pipefail
  trap 'rm -rf "$SECRETS_DIR"' EXIT

  cd "$PADAKU_DIR"

  # 1. Select latest installed Xcode (matches private CI xcode-latest action)
  if [ "$(uname -s)" = "Darwin" ]; then
    LATEST_XCODE="$(ls /Applications 2>/dev/null | grep '^Xcode' | sort -Vr | head -n 1 || true)"
    if [ -n "$LATEST_XCODE" ] && [ -d "/Applications/$LATEST_XCODE/Contents/Developer" ]; then
      echo "🔧 Selecting Xcode: $LATEST_XCODE"
      sudo xcode-select -s "/Applications/$LATEST_XCODE/Contents/Developer" || true
    fi
  fi

  echo ""
  echo "🔧 Toolchain:"
  echo "   Xcode:        $(xcodebuild -version 2>/dev/null | tr '\n' ' ' || echo 'missing')"
  echo "   Node:         $(node -v 2>/dev/null || echo 'missing')"
  echo "   Yarn:         $(yarn -v 2>/dev/null || echo 'missing')"
  echo "   Ruby:         $(ruby -v 2>/dev/null || echo 'missing')"
  echo "   CocoaPods:    $(pod --version 2>/dev/null || echo 'missing')"

  # 2. Checkout / Pull target branch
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

  # 3. Install JS deps, run Expo iOS prebuild, and install CocoaPods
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

  echo "📁 Copying fastlane configuration & metadata into ios/fastlane..."
  mkdir -p "$PADAKU_DIR/ios/fastlane"
  cp -R "$PADAKU_DIR/fastlane/." "$PADAKU_DIR/ios/fastlane/"

  cd "$PADAKU_DIR/ios"
  echo ""
  echo "🥥 Installing CocoaPods..."
  pod install --repo-update

  # 4. Source signing env & configure Fastlane
  set -a
  # shellcheck disable=SC1091
  source "$SECRETS_DIR/.env"
  set +a

  # Prevent actions/checkout global git auth header from breaking fastlane match clone
  git config --global --unset-all http.https://github.com/.extraheader || true

  # Prevent xcodebuild -showBuildSettings timeouts on macOS runners
  export FASTLANE_XCODEBUILD_SETTINGS_TIMEOUT=60
  export FASTLANE_XCODEBUILD_SETTINGS_RETRIES=5

  echo ""
  echo "💎 Installing Ruby gems (Fastlane)..."
  bundle install

  # 5. Build signed release IPA
  OUT_DIR="$PADAKU_DIR/ios/build"
  IPA_NAME="padaku.ipa"
  IPA_PATH="$OUT_DIR/$IPA_NAME"
  mkdir -p "$OUT_DIR"

  echo ""
  echo "🔨 Building signed iOS IPA..."
  bundle exec fastlane ios build_ipa \
    auth_key:"$SECRETS_DIR/app_store_key.p8" \
    output_directory:"$OUT_DIR" \
    output_name:"$IPA_NAME"

  if [ ! -f "$IPA_PATH" ]; then
    echo "❌ Build finished but IPA not found at: $IPA_PATH"
    exit 1
  fi
  IPA_SIZE="$(du -h "$IPA_PATH" | cut -f1)"
  echo "✅ Signed IPA built: $IPA_PATH ($IPA_SIZE)"

  # 6. Upload to App Store Connect
  if [ "$DO_UPLOAD" = true ]; then
    echo ""
    echo "🚀 Uploading IPA to App Store Connect..."
    bundle exec fastlane ios upload_ipa \
      auth_key:"$SECRETS_DIR/app_store_key.p8" \
      ipa:"$IPA_PATH" \
      --verbose
  else
    echo ""
    echo "⏭️ Skipping App Store Connect upload (--no-upload)."
  fi

  echo ""
  echo "=========================================================="
  echo "✅ iOS RELEASE FLOW COMPLETE!"
  echo "   Branch:    $ACTIVE_BRANCH ($SHORT_SHA)"
  echo "   Version:   v$VERSION (build $BUILD_NUM)"
  echo "   IPA:       $IPA_PATH ($IPA_SIZE)"
  echo "   Uploaded:  $([ "$DO_UPLOAD" = true ] && echo 'yes (App Store Connect)' || echo 'no')"
  echo "   Log:       $BUILD_LOG"
  echo "=========================================================="

  if [ "$AUTO_KILL" = true ]; then
    echo "🛑 Auto-kill enabled — triggering /tmp/stop_debug..."
    touch /tmp/stop_debug
  fi
}

if [ "$DETACH" = true ]; then
  HANDED_OFF=true
  echo ""
  echo "🚀 Uploads verified. Detaching iOS release build to background..."
  echo "👉 Monitor progress with: tail -f $BUILD_LOG"
  (
    trap '' HUP
    run_ios_release_flow
  ) > "$BUILD_LOG" 2>&1 < /dev/null &
  disown
else
  HANDED_OFF=true
  run_ios_release_flow 2>&1 | tee "$BUILD_LOG"
fi

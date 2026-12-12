#!/usr/bin/env bash
# Build a signed release Android App Bundle (.aab) for Padaku on the macOS runner
# and optionally upload it to Google Play Console (internal track by default).
#
# Usage (from runner workspace root or inside padaku/):
#   ./scripts/build_and_upload_android.sh
#   ./scripts/build_and_upload_android.sh --branch development --auto-kill
#   ./scripts/build_and_upload_android.sh --branch master --no-upload
#
# Options:
#   -b, --branch <name>   Fetch, checkout, and pull this branch before building
#       --pull            Pull latest commits on the currently checked-out branch
#       --track <name>    Play Store track for upload (default: internal)
#       --no-upload       Build signed AAB only; skip Play Store upload
#       --no-clean        Skip --clean on expo prebuild
#   -f, --foreground      Run in foreground instead of detaching to /tmp/android_build.log
#       --auto-kill       Touch /tmp/stop_debug after build & upload succeed
#   -h, --help            Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BRANCH=""
PULL_CURRENT=false
TRACK="internal"
DO_UPLOAD=true
CLEAN_PREBUILD=true
DETACH=true
AUTO_KILL=false
BUILD_LOG="/tmp/android_build.log"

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
    --track)
      TRACK="${2:-}"
      if [ -z "$TRACK" ]; then
        echo "❌ --track requires a track name (e.g. internal, alpha, beta, production)."
        exit 1
      fi
      shift 2
      ;;
    --track=*)
      TRACK="${1#*=}"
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
      sed -n '2,18p' "$0"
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
# (prevents colliding with repo JSON files like google-services.json/app.json)
# -----------------------------------------------------------------------------
SECRETS_DIR="$(mktemp -d /tmp/padaku_android_secrets.XXXXXX)"
chmod 700 "$SECRETS_DIR"
HANDED_OFF=false
cleanup_on_early_exit() {
  if [ "$HANDED_OFF" = false ]; then
    rm -rf "$SECRETS_DIR"
  fi
}
trap cleanup_on_early_exit EXIT

echo "📤 Starting ZMODEM transfer into private staging directory..."
if [ "$DO_UPLOAD" = true ]; then
  echo "👉 Please send '.env' (or 'env'), 'padaku.jks', and your Play Store JSON key (e.g. 'play_store_key.json') now..."
else
  echo "👉 Please send '.env' (or 'env') and 'padaku.jks' now..."
fi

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

KEYSTORE_FILE="$(find "$SECRETS_DIR" -maxdepth 1 -type f \( -name '*.jks' -o -name '*.keystore' \) | head -n 1 || true)"
if [ -z "$KEYSTORE_FILE" ]; then
  echo "❌ Error: Could not find a .jks or .keystore file in uploaded files!"
  exit 1
fi
if [ "$KEYSTORE_FILE" != "$SECRETS_DIR/padaku.jks" ]; then
  mv "$KEYSTORE_FILE" "$SECRETS_DIR/padaku.jks"
fi
chmod 600 "$SECRETS_DIR/padaku.jks"

PLAY_JSON_PATH=""
if [ "$DO_UPLOAD" = true ]; then
  JSON_FILE="$(find "$SECRETS_DIR" -maxdepth 1 -type f -name '*.json' | head -n 1 || true)"
  if [ -z "$JSON_FILE" ]; then
    echo "❌ Error: No Play Store JSON key file found (pass --no-upload to skip Play Store upload)."
    exit 1
  fi
  if [ "$JSON_FILE" != "$SECRETS_DIR/play_store_key.json" ]; then
    mv "$JSON_FILE" "$SECRETS_DIR/play_store_key.json"
  fi
  chmod 600 "$SECRETS_DIR/play_store_key.json"
  PLAY_JSON_PATH="$SECRETS_DIR/play_store_key.json"
fi

echo ""
echo "📋 Android Release Build Plan:"
echo "   Repo:         $PADAKU_DIR"
echo "   Branch:       ${BRANCH:-$(git -C "$PADAKU_DIR" branch --show-current 2>/dev/null || echo '(current)')}"
echo "   Prebuild:     $([ "$CLEAN_PREBUILD" = true ] && echo 'clean' || echo 'incremental')"
echo "   Upload:       $([ "$DO_UPLOAD" = true ] && echo "yes (track: $TRACK)" || echo 'no (--no-upload)')"
echo "   Auto-kill:    $AUTO_KILL"
echo "   Mode:         $([ "$DETACH" = true ] && echo "detached (log: $BUILD_LOG)" || echo 'foreground')"

run_android_release_flow() {
  set -euo pipefail
  trap 'rm -rf "$SECRETS_DIR"' EXIT

  cd "$PADAKU_DIR"

  # 1. Configure Java 17 & Android SDK paths (macOS / Linux)
  if [ "$(uname -s)" = "Darwin" ] && [ -x /usr/libexec/java_home ]; then
    JAVA17_HOME="$(/usr/libexec/java_home -v 17 2>/dev/null || true)"
    if [ -n "$JAVA17_HOME" ]; then
      export JAVA_HOME="$JAVA17_HOME"
      export PATH="$JAVA_HOME/bin:$PATH"
    fi
  fi

  if [ -z "${ANDROID_HOME:-}" ]; then
    for candidate in "$HOME/Library/Android/sdk" "$HOME/Android/Sdk" "/usr/local/lib/android/sdk"; do
      if [ -d "$candidate" ]; then
        export ANDROID_HOME="$candidate"
        export ANDROID_SDK_ROOT="$candidate"
        break
      fi
    done
  fi

  echo ""
  echo "🔧 Toolchain:"
  echo "   Node:         $(node -v 2>/dev/null || echo 'missing')"
  echo "   Yarn:         $(yarn -v 2>/dev/null || echo 'missing')"
  echo "   Ruby:         $(ruby -v 2>/dev/null || echo 'missing')"
  echo "   Java:         $(java -version 2>&1 | head -n 1 || echo 'missing')"
  echo "   ANDROID_HOME: ${ANDROID_HOME:-<not set>}"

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
  VERSION_CODE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("android",{}).get("versionCode","unknown"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo 'unknown')"
  echo "📍 Building ref: $ACTIVE_BRANCH @ $SHORT_SHA (v$VERSION / versionCode $VERSION_CODE)"

  # 3. Install JS deps & run Expo Android prebuild
  echo ""
  echo "📦 Installing JS dependencies..."
  yarn install --frozen-lockfile || yarn install

  echo ""
  if [ "$CLEAN_PREBUILD" = true ]; then
    echo "🛠️ Running clean Expo Android prebuild..."
    npx expo prebuild --platform android --clean
  else
    echo "🛠️ Running incremental Expo Android prebuild..."
    npx expo prebuild --platform android
  fi

  echo "📁 Copying fastlane configuration & metadata into android/fastlane..."
  mkdir -p "$PADAKU_DIR/android/fastlane"
  cp -R "$PADAKU_DIR/fastlane/." "$PADAKU_DIR/android/fastlane/"

  # 4. Source signing env & install Ruby/Fastlane gems
  cd "$PADAKU_DIR/android"
  set -a
  # shellcheck disable=SC1091
  source "$SECRETS_DIR/.env"
  set +a

  export ANDROID_KEYSTORE_PATH="$SECRETS_DIR/padaku.jks"
  export GRADLE_OPTS="-Xmx4g -XX:MaxMetaspaceSize=1g -XX:+UseParallelGC"

  if grep -q "^org\.gradle\.jvmargs=" gradle.properties 2>/dev/null; then
    if [ "$(uname -s)" = "Darwin" ]; then
      sed -i '' 's/^org\.gradle\.jvmargs=.*/org.gradle.jvmargs=-Xmx4g -XX:MaxMetaspaceSize=1g -XX:+UseParallelGC/' gradle.properties
    else
      sed -i 's/^org\.gradle\.jvmargs=.*/org.gradle.jvmargs=-Xmx4g -XX:MaxMetaspaceSize=1g -XX:+UseParallelGC/' gradle.properties
    fi
  else
    echo "org.gradle.jvmargs=-Xmx4g -XX:MaxMetaspaceSize=1g -XX:+UseParallelGC" >> gradle.properties
  fi

  echo ""
  echo "💎 Installing Ruby gems (Fastlane)..."
  bundle install

  # 5. Build signed release AAB
  echo ""
  echo "🔨 Building signed Android AAB..."
  bundle exec fastlane android build_aab keystore_path:"$SECRETS_DIR/padaku.jks"

  AAB_PATH="$PADAKU_DIR/android/app/build/outputs/bundle/release/app-release.aab"
  if [ ! -f "$AAB_PATH" ]; then
    echo "❌ Build finished but AAB not found at: $AAB_PATH"
    exit 1
  fi
  AAB_SIZE="$(du -h "$AAB_PATH" | cut -f1)"
  echo "✅ Signed AAB built: $AAB_PATH ($AAB_SIZE)"

  # 6. Upload to Google Play Console
  if [ "$DO_UPLOAD" = true ]; then
    echo ""
    echo "🚀 Uploading AAB to Google Play Console (track: $TRACK)..."
    bundle exec fastlane android upload_aab json_key:"$PLAY_JSON_PATH" track:"$TRACK"
  else
    echo ""
    echo "⏭️ Skipping Play Store upload (--no-upload)."
  fi

  echo ""
  echo "=========================================================="
  echo "✅ ANDROID RELEASE FLOW COMPLETE!"
  echo "   Branch:    $ACTIVE_BRANCH ($SHORT_SHA)"
  echo "   Version:   v$VERSION (versionCode $VERSION_CODE)"
  echo "   AAB:       $AAB_PATH ($AAB_SIZE)"
  echo "   Uploaded:  $([ "$DO_UPLOAD" = true ] && echo "yes ($TRACK)" || echo 'no')"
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
  echo "🚀 Uploads verified. Detaching Android release build to background..."
  echo "👉 Monitor progress with: tail -f $BUILD_LOG"
  (
    trap '' HUP
    run_android_release_flow
  ) > "$BUILD_LOG" 2>&1 < /dev/null &
  disown
else
  HANDED_OFF=true
  run_android_release_flow 2>&1 | tee "$BUILD_LOG"
fi

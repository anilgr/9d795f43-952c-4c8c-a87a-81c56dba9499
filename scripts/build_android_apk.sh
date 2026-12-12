#!/usr/bin/env bash
# Build a standalone Android test APK (Release or Debug) for Padaku on the runner,
# optionally checking out/pulling a branch, running yarn install & expo prebuild,
# and uploading the APK via sz.sh for an instant HTTPS download link.
#
# Usage (from runner workspace root or inside padaku/):
#   ./scripts/build_android_apk.sh
#   ./scripts/build_android_apk.sh --branch feat/low-latency-audio-api
#   ./scripts/build_android_apk.sh --branch feat/low-latency-audio-api --archs arm64-v8a
#   ./scripts/build_android_apk.sh --debug --foreground
#   ./scripts/build_android_apk.sh --branch development --test-mode --auto-kill
#
# Options:
#   -b, --branch <name>   Fetch, checkout, and pull this branch before building
#       --pull            Pull latest commits on the currently checked-out branch
#       --release         Build standalone Release APK (debug-signed, bundled JS) [default]
#       --debug           Build Debug APK (Metro dev client)
#       --archs <abis>    Target ABIs (default: arm64-v8a,armeabi-v7a; use arm64-v8a for fastest phone build)
#       --no-clean        Skip --clean on expo prebuild (faster when native deps didn't change)
#       --test-mode       Build with EXPO_PUBLIC_TEST_MODE=true
#   -f, --foreground      Run in foreground instead of detaching to /tmp/android_apk_build.log
#   -a, --auto-download   Also trigger Zmodem browser download (only effective with --foreground)
#       --auto-kill       Touch /tmp/stop_debug after build & upload complete
#   -h, --help            Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Locate cloned padaku repo whether called from runner root or from inside padaku/
if [ -f "$PWD/app.json" ] && [ -f "$PWD/package.json" ]; then
  PADAKU_DIR="$PWD"
elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
  PADAKU_DIR="$RUNNER_ROOT/padaku"
else
  echo "❌ Could not locate cloned 'padaku' repo (expected $RUNNER_ROOT/padaku or current directory)."
  exit 1
fi

BRANCH=""
PULL_CURRENT=false
VARIANT="release"
ARCHS="arm64-v8a,armeabi-v7a"
CLEAN_PREBUILD=true
TEST_MODE=false
DETACH=true
AUTO_DOWNLOAD=false
AUTO_KILL=false
BUILD_LOG="/tmp/android_apk_build.log"
URL_FILE="/tmp/android_apk_url.txt"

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
    --archs)
      ARCHS="${2:-}"
      if [ -z "$ARCHS" ]; then
        echo "❌ --archs requires a comma-separated ABI list."
        exit 1
      fi
      shift 2
      ;;
    --archs=*)
      ARCHS="${1#*=}"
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
      sed -n '2,24p' "$0"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1"
      echo "Run '$0 --help' for usage."
      exit 1
      ;;
  esac
done

SZ_CMD=""
if [ -x "$SCRIPT_DIR/sz.sh" ]; then
  SZ_CMD="$SCRIPT_DIR/sz.sh"
elif command -v sz.sh >/dev/null 2>&1; then
  SZ_CMD="$(command -v sz.sh)"
fi

echo "📋 Android Test APK Build Plan:"
echo "   Repo:         $PADAKU_DIR"
echo "   Branch:       ${BRANCH:-$(git -C "$PADAKU_DIR" branch --show-current 2>/dev/null || echo "(current)")}"
echo "   Variant:      $VARIANT"
echo "   ABIs:         $ARCHS"
echo "   Prebuild:     $([ "$CLEAN_PREBUILD" = true ] && echo "clean" || echo "incremental")"
echo "   Test mode:    $TEST_MODE"
echo "   Auto-kill:    $AUTO_KILL"
echo "   Mode:         $([ "$DETACH" = true ] && echo "detached (log: $BUILD_LOG)" || echo "foreground")"

run_android_apk_flow() {
  set -euo pipefail
  cd "$PADAKU_DIR"

  # ---------------------------------------------------------------------------
  # 1. Configure Java 17 & Android SDK paths if needed (macOS / Linux runners)
  # ---------------------------------------------------------------------------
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
  echo "   Java:         $(java -version 2>&1 | head -n 1 || echo 'missing')"
  echo "   ANDROID_HOME: ${ANDROID_HOME:-<not set>}"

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
  echo "📍 Building ref: $ACTIVE_BRANCH @ $SHORT_SHA"

  # ---------------------------------------------------------------------------
  # 3. Install JS dependencies & run Expo Android prebuild
  # ---------------------------------------------------------------------------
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

  # ---------------------------------------------------------------------------
  # 4. Configure Gradle memory & build APK
  # ---------------------------------------------------------------------------
  cd "$PADAKU_DIR/android"
  chmod +x ./gradlew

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

  if [ "$VARIANT" = "debug" ]; then
    GRADLE_TASK="assembleDebug"
  else
    GRADLE_TASK="assembleRelease"
  fi

  if [ "$TEST_MODE" = true ]; then
    export EXPO_PUBLIC_TEST_MODE="true"
  else
    export EXPO_PUBLIC_TEST_MODE="false"
  fi

  echo ""
  echo "🔨 Building Android $VARIANT APK ($GRADLE_TASK, archs=$ARCHS)..."
  ./gradlew "$GRADLE_TASK" \
    -PreactNativeArchitectures="$ARCHS" \
    -Dorg.gradle.jvmargs="-Xmx4096m -XX:MaxMetaspaceSize=1024m -XX:+UseParallelGC"

  SRC_APK="$PADAKU_DIR/android/app/build/outputs/apk/${VARIANT}/app-${VARIANT}.apk"
  if [ ! -f "$SRC_APK" ]; then
    echo "❌ Build finished but APK not found at: $SRC_APK"
    exit 1
  fi

  # ---------------------------------------------------------------------------
  # 5. Copy to descriptive artifact filename & generate download link via sz.sh
  # ---------------------------------------------------------------------------
  VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("version","unknown"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo "unknown")"
  VERSION_CODE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("expo",{}).get("android",{}).get("versionCode","unknown"))' "$PADAKU_DIR/app.json" 2>/dev/null || echo "unknown")"
  SAFE_BRANCH="$(printf '%s' "$ACTIVE_BRANCH" | sed 's/[^A-Za-z0-9._-]/-/g; s/^-*//; s/-*$//')"
  TEST_SUFFIX="$( [ "$TEST_MODE" = true ] && echo "-test" || echo "" )"

  OUT_APK="/tmp/padaku-${SAFE_BRANCH}-v${VERSION}-${VERSION_CODE}-${VARIANT}${TEST_SUFFIX}-${SHORT_SHA}.apk"
  cp "$SRC_APK" "$OUT_APK"
  APK_SIZE="$(du -h "$OUT_APK" | cut -f1)"

  echo ""
  echo "✅ Android APK built successfully!"
  echo "   File: $OUT_APK ($APK_SIZE)"

  if [ -n "$SZ_CMD" ]; then
    echo ""
    if [ "$AUTO_DOWNLOAD" = true ] && [ "$DETACH" = false ]; then
      "$SZ_CMD" --auto "$OUT_APK"
    else
      SZ_OUTPUT="$("$SZ_CMD" "$OUT_APK")"
      printf '%s\n' "$SZ_OUTPUT"
      DOWNLOAD_URL="$(printf '%s\n' "$SZ_OUTPUT" | grep -Eo 'https://[^[:space:]]+' | head -n 1 || true)"
      if [ -n "$DOWNLOAD_URL" ]; then
        printf '%s\n' "$DOWNLOAD_URL" > "$URL_FILE"
        echo "💾 Download link saved to: $URL_FILE"
      fi
    fi
  else
    echo "⚠️ sz.sh not found; download manually with: dl $OUT_APK"
  fi

  echo ""
  echo "=========================================================="
  echo "✅ ANDROID TEST APK READY!"
  echo "   Branch:    $ACTIVE_BRANCH ($SHORT_SHA)"
  echo "   Variant:   $VARIANT ($ARCHS)"
  echo "   APK:       $OUT_APK ($APK_SIZE)"
  if [ -f "$URL_FILE" ]; then
  echo "   Download:  $(cat "$URL_FILE")"
  fi
  echo "   Log:       $BUILD_LOG"
  echo "=========================================================="

  if [ "$AUTO_KILL" = true ]; then
    echo "🛑 Auto-kill enabled — triggering /tmp/stop_debug..."
    touch /tmp/stop_debug
  fi
}

if [ "$DETACH" = true ]; then
  echo ""
  echo "🚀 Detaching Android APK build to background..."
  echo "👉 Monitor progress with: tail -f $BUILD_LOG"
  echo "👉 Final download URL will also be saved to: $URL_FILE"
  (
    trap '' HUP
    run_android_apk_flow
  ) > "$BUILD_LOG" 2>&1 < /dev/null &
  disown
else
  run_android_apk_flow 2>&1 | tee "$BUILD_LOG"
fi

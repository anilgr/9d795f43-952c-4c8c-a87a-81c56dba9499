#!/usr/bin/env bash
# Reclaim disk space on the macOS runner between iOS and Android builds.
# Displays free disk space before and after cleanup.
#
# Usage:
#   ./scripts/cleanup_space.sh             # Clean iOS + Android build outputs & temp artifacts (keeps node_modules)
#   ./scripts/cleanup_space.sh --ios       # Clean iOS build outputs & simulators (run after iOS build, before Android)
#   ./scripts/cleanup_space.sh --android   # Clean Android build outputs & Gradle build cache (run after Android, before iOS)
#   ./scripts/cleanup_space.sh --caches    # Also purge Homebrew, CocoaPods, Yarn, and Gradle caches
#   ./scripts/cleanup_space.sh --all       # Deep clean everything above + padaku/node_modules
#
# Options:
#       --ios         Clean only iOS artifacts (DerivedData, Archives, ios/build, ios/Pods, simulators)
#       --android     Clean only Android artifacts (android/build, app/build, .cxx, .gradle, build-cache)
#       --caches      Also clear package manager caches (Homebrew, CocoaPods, Yarn, Gradle caches)
#       --all         Clean iOS + Android + package caches + padaku/node_modules
#       --keep-sims   Do not erase iOS Simulator data (still shuts running simulators down)
#   -h, --help        Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CLEAN_IOS=false
CLEAN_ANDROID=false
CLEAN_CACHES=false
CLEAN_NODE_MODULES=false
KEEP_SIMS=false
EXPLICIT_TARGET=false

while [ $# -gt 0 ]; do
  case "$1" in
    --ios)
      CLEAN_IOS=true
      EXPLICIT_TARGET=true
      shift
      ;;
    --android)
      CLEAN_ANDROID=true
      EXPLICIT_TARGET=true
      shift
      ;;
    --caches)
      CLEAN_CACHES=true
      shift
      ;;
    --all)
      CLEAN_IOS=true
      CLEAN_ANDROID=true
      CLEAN_CACHES=true
      CLEAN_NODE_MODULES=true
      EXPLICIT_TARGET=true
      shift
      ;;
    --keep-sims)
      KEEP_SIMS=true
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

# Default (no --ios/--android/--all): clean both iOS & Android build outputs
if [ "$EXPLICIT_TARGET" = false ]; then
  CLEAN_IOS=true
  CLEAN_ANDROID=true
fi

PADAKU_DIR=""
if [ -f "$PWD/app.json" ] && [ -f "$PWD/package.json" ]; then
  PADAKU_DIR="$PWD"
elif [ -d "$RUNNER_ROOT/padaku" ] && [ -f "$RUNNER_ROOT/padaku/app.json" ]; then
  PADAKU_DIR="$RUNNER_ROOT/padaku"
fi

free_kb() {
  df -k / | awk 'NR==2 {print $4}'
}

BEFORE_KB="$(free_kb)"
echo "💾 Disk space BEFORE cleanup:"
df -h /
echo ""

# Always clean temporary exported build archives/install dirs in /tmp
echo "🧹 Removing temporary Padaku artifacts in /tmp..."
rm -rf /tmp/padaku-*.apk /tmp/padaku-sim-*.app.tar.gz /tmp/padaku_sim_app_install 2>/dev/null || true

if [ "$CLEAN_IOS" = true ]; then
  echo "🍎 Cleaning iOS build artifacts (DerivedData, Archives, ios/build, ios/Pods)..."
  rm -rf "$HOME/Library/Developer/Xcode/DerivedData"/* \
         "$HOME/Library/Developer/Xcode/Archives"/* \
         "$HOME/Library/Developer/CoreSimulator/Caches"/* 2>/dev/null || true

  if [ -n "$PADAKU_DIR" ]; then
    rm -rf "$PADAKU_DIR/ios/build" \
           "$PADAKU_DIR/ios/Pods" 2>/dev/null || true
  fi

  if command -v xcrun >/dev/null 2>&1; then
    echo "📱 Shutting down iOS Simulators..."
    xcrun simctl shutdown all 2>/dev/null || true
    killall Simulator 2>/dev/null || true
    xcrun simctl delete unavailable 2>/dev/null || true
    if [ "$KEEP_SIMS" = false ]; then
      echo "🧽 Erasing iOS Simulator device data..."
      xcrun simctl erase all 2>/dev/null || true
    fi
  fi
fi

if [ "$CLEAN_ANDROID" = true ]; then
  echo "🤖 Cleaning Android build artifacts (Gradle build/.cxx outputs)..."
  if [ -n "$PADAKU_DIR" ]; then
    if [ -x "$PADAKU_DIR/android/gradlew" ]; then
      (cd "$PADAKU_DIR/android" && ./gradlew --stop 2>/dev/null) || true
    fi
    rm -rf "$PADAKU_DIR/android/build" \
           "$PADAKU_DIR/android/app/build" \
           "$PADAKU_DIR/android/app/.cxx" \
           "$PADAKU_DIR/android/.gradle" 2>/dev/null || true
  fi
  rm -rf "$HOME/.gradle/caches/build-cache-"* \
         "$HOME/.gradle/daemon"/* 2>/dev/null || true
fi

if [ "$CLEAN_CACHES" = true ]; then
  echo "📦 Purging package manager caches (CocoaPods, Yarn, Homebrew, Gradle)..."
  rm -rf "$HOME/Library/Caches/CocoaPods"/* \
         "$HOME/.cache/yarn"/* \
         "$HOME/Library/Caches/Yarn"/* \
         "$HOME/Library/Caches/Homebrew"/* \
         "$HOME/.gradle/caches"/* 2>/dev/null || true
fi

if [ "$CLEAN_NODE_MODULES" = true ] && [ -n "$PADAKU_DIR" ]; then
  echo "🗑️ Removing $PADAKU_DIR/node_modules..."
  rm -rf "$PADAKU_DIR/node_modules" 2>/dev/null || true
fi

if [ "$(uname -s)" = "Darwin" ]; then
  sudo purge 2>/dev/null || true
fi

AFTER_KB="$(free_kb)"
RECLAIMED_MB=$(( (AFTER_KB - BEFORE_KB) / 1024 ))

echo ""
echo "💾 Disk space AFTER cleanup:"
df -h /
echo "✅ Reclaimed approx: ${RECLAIMED_MB} MB"

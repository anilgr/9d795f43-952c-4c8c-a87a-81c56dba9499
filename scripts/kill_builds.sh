#!/usr/bin/env bash
# Kill any running Padaku build/upload/launcher scripts and their child build toolchains
# (Expo, Yarn, Xcode, CocoaPods, Fastlane, Gradle, Kotlin Daemon, Metro) without killing
# ttyd, ngrok, the remote viewer, or the macOS runner session itself.
#
# Usage:
#   ./scripts/kill_builds.sh               # Kill all running build scripts & toolchains
#   ./scripts/kill_builds.sh --list        # Show matching running processes without killing
#   ./scripts/kill_builds.sh --keep-metro  # Kill builds but keep Metro dev server alive
#   ./scripts/kill_builds.sh --runner      # Also stop the macOS runner (/tmp/stop_debug)
#
# Options:
#   -l, --list         Dry-run: list matching processes without killing them
#       --keep-metro   Do not kill Metro (expo start) processes
#       --runner       Also touch /tmp/stop_debug to terminate the macOS runner job
#   -h, --help         Show this help message

set -euo pipefail

DRY_RUN=false
KEEP_METRO=false
STOP_RUNNER=false

while [ $# -gt 0 ]; do
  case "$1" in
    -l|--list)
      DRY_RUN=true
      shift
      ;;
    --keep-metro)
      KEEP_METRO=true
      shift
      ;;
    --runner)
      STOP_RUNNER=true
      shift
      ;;
    -h|--help)
      sed -n '2,16p' "$0"
      exit 0
      ;;
    *)
      echo "❌ Unknown argument: $1"
      echo "Run '$0 --help' for usage."
      exit 1
      ;;
  esac
done

SELF_PID="$$"
PARENT_PID="$PPID"

# Build regex of target build scripts and toolchains
TARGET_PATTERN='build_android_apk\.sh|build_and_upload_android\.sh|build_and_upload_ios\.sh|build_ios_sim_app\.sh|run_signed_ios_sim\.sh|run_ios_sim_app\.sh|expo prebuild|yarn (install|ios|android)|xcodebuild|pod install|fastlane|bundle (install|exec fastlane)|gradlew|GradleDaemon|KotlinCompileDaemon'
if [ "$KEEP_METRO" = false ]; then
  TARGET_PATTERN="${TARGET_PATTERN}|expo start|@react-native/community-cli-plugin|metro"
fi

# Never touch runner infrastructure, terminal tunnel, viewer proxy, or this script
SAFE_EXCLUDE='kill_builds\.sh|ttyd|ngrok|Runner\.|viewer_proxy|start_remote_viewer|grep -E|awk |ps -eo'

find_target_pids() {
  ps -eo pid=,ppid=,args= 2>/dev/null | awk -v self="$SELF_PID" -v parent="$PARENT_PID" '
    $1 == self || $1 == parent || $2 == self { next }
    { print }
  ' | grep -E "$TARGET_PATTERN" | grep -vE "$SAFE_EXCLUDE" || true
}

MATCHES="$(find_target_pids)"

if [ -z "$MATCHES" ]; then
  echo "✅ No running build scripts or toolchains found."
else
  echo "🔍 Matching running processes:"
  printf '%s\n' "$MATCHES" | sed 's/^/   /'

  if [ "$DRY_RUN" = true ]; then
    echo ""
    echo "ℹ️ Dry-run (--list): no processes were killed."
    exit 0
  fi

  PIDS="$(printf '%s\n' "$MATCHES" | awk '{print $1}' | tr '\n' ' ')"

  echo ""
  echo "🛑 Sending SIGTERM to PIDs: $PIDS"
  # shellcheck disable=SC2086
  kill -TERM $PIDS 2>/dev/null || true

  # Wait up to 3 seconds for graceful exit
  for _ in 1 2 3; do
    REMAINING="$(find_target_pids)"
    if [ -z "$REMAINING" ]; then
      break
    fi
    sleep 1
  done

  REMAINING="$(find_target_pids)"
  if [ -n "$REMAINING" ]; then
    KILL_PIDS="$(printf '%s\n' "$REMAINING" | awk '{print $1}' | tr '\n' ' ')"
    echo "💥 Force-killing stubborn PIDs (SIGKILL): $KILL_PIDS"
    # shellcheck disable=SC2086
    kill -KILL $KILL_PIDS 2>/dev/null || true
    sleep 1
  fi

  FINAL_CHECK="$(find_target_pids)"
  if [ -z "$FINAL_CHECK" ]; then
    echo "✅ All build scripts and toolchains stopped cleanly."
  else
    echo "⚠️ Some processes are still present:"
    printf '%s\n' "$FINAL_CHECK" | sed 's/^/   /'
  fi
fi

# Clean up any orphaned temporary secret staging dirs from interrupted release uploads
if [ "$DRY_RUN" = false ]; then
  rm -rf /tmp/padaku_android_secrets.* /tmp/padaku_ios_secrets.* /tmp/padaku_signed_sim_key_* 2>/dev/null || true
fi

if [ "$STOP_RUNNER" = true ] && [ "$DRY_RUN" = false ]; then
  echo "🛑 Stopping macOS runner (/tmp/stop_debug)..."
  touch /tmp/stop_debug
fi

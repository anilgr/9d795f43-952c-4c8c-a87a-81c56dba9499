#!/usr/bin/env bash
set -eo pipefail

AUTO_DOWNLOAD=false
FILE=""

for arg in "$@"; do
  case "$arg" in
    --auto|-a|--zmodem|-z)
      AUTO_DOWNLOAD=true
      ;;
    -h|--help)
      echo "Usage: sz.sh [options] <file_path>"
      echo ""
      echo "Uploads any file from the runner and generates an instant HTTPS download link."
      echo ""
      echo "Options:"
      echo "  -a, --auto, -z, --zmodem   Attempt automatic Zmodem download into browser"
      echo "  -h, --help                 Show this help message"
      echo ""
      echo "Examples:"
      echo "  sz.sh /tmp/android_build.log            # Instant web download link"
      echo "  sz.sh --auto /tmp/android_build.log     # Web link + browser auto-download"
      exit 0
      ;;
    *)
      if [ -z "$FILE" ]; then
        FILE="$arg"
      fi
      ;;
  esac
done

if [ -z "$FILE" ]; then
  echo "Usage: sz.sh [--auto] <file_path>"
  echo "Example: sz.sh /tmp/android_build.log"
  echo "Run 'sz.sh --help' for options."
  exit 1
fi

if [ ! -f "$FILE" ]; then
  echo "❌ Error: File '$FILE' does not exist!"
  exit 1
fi

extract_json_url() {
  local json="$1"
  local path="$2"
  local key="${path##*.}"
  local val=""

  if command -v jq >/dev/null 2>&1; then
    val=$(printf '%s' "$json" | jq -r "$path // empty" 2>/dev/null || true)
  fi
  if [ -z "$val" ] && command -v python3 >/dev/null 2>&1; then
    val=$(printf '%s' "$json" | python3 -c "
import json, sys
try:
    obj = json.load(sys.stdin)
    for k in sys.argv[1].lstrip('.').split('.'):
        obj = obj[k]
    if isinstance(obj, str):
        print(obj)
except Exception:
    pass
" "$path" 2>/dev/null || true)
  fi
  if [ -z "$val" ]; then
    val=$(printf '%s' "$json" | sed -nE "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]+)\".*/\1/p" | sed 's|\\/|/|g' | head -n 1 || true)
  fi
  printf '%s' "$val"
}

upload_file() {
  local target="$1"
  local resp=""
  local url=""

  # 1. Primary: tmpfiles.org (fast, up to 100 MB, 60-min auto-expiry)
  resp=$(curl -fsS --max-time 180 -F "file=@$target" https://tmpfiles.org/api/v1/upload 2>/dev/null || true)
  url=$(extract_json_url "$resp" ".data.url")
  if [[ "$url" == https://* ]]; then
    printf '%s' "$url"
    return 0
  fi

  # 2. Fallback: gofile.io (handles large APKs >100 MB cleanly)
  resp=$(curl -fsS --max-time 300 -F "file=@$target" https://upload.gofile.io/uploadfile 2>/dev/null || true)
  url=$(extract_json_url "$resp" ".data.downloadPage")
  if [[ "$url" == https://* ]]; then
    printf '%s' "$url"
    return 0
  fi

  # 3. Last resort: temp.sh (strictly verify https:// response)
  url=$(curl -fsS --max-time 180 -F "file=@$target" https://temp.sh/upload 2>/dev/null | tr -d '\r\n' || true)
  if [[ "$url" == https://* ]]; then
    printf '%s' "$url"
    return 0
  fi

  return 1
}

filesize=$(du -h "$FILE" | cut -f1)
filename=$(basename "$FILE")

echo "📦 Preparing: $filename ($filesize)..."
echo "🚀 Generating secure web download link..."

download_url=$(upload_file "$FILE" || true)

echo "=========================================================="
if [ -n "$download_url" ]; then
  echo "📥 DOWNLOAD LINK:"
  echo "$download_url"
else
  echo "⚠️ Cloud upload failed across all providers. File remains locally at: $FILE"
fi
echo "=========================================================="

# If --auto / -a / -z flag is provided, trigger Zmodem transfer
if [ "$AUTO_DOWNLOAD" = true ]; then
  if command -v sz > /dev/null 2>&1; then
    echo "🚀 Triggering browser auto-download via Zmodem (timeout: 10s)..."
    sz -e -b -t 100 "$FILE" 2>/dev/null || {
      echo "⚠️ Zmodem auto-download timed out or was blocked by browser."
      echo "💡 You can still download using the link above."
    }
  else
    echo "⚠️ 'sz' (lrzsz) not installed. Use the download link above."
  fi
fi

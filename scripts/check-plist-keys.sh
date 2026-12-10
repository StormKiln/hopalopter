#!/usr/bin/env bash
# Fails unless every given key is a non-empty value in the Info.plist.
# Usage: scripts/check-plist-keys.sh <Info.plist> <key>...
set -euo pipefail
plist="$1"
shift
for key in "$@"; do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>&1) || {
    echo "$key missing from $plist: $value" >&2
    exit 1
  }
  [ -n "$value" ] || { echo "$key is empty in $plist" >&2; exit 1; }
done

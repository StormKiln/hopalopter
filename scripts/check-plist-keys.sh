#!/usr/bin/env bash
# Fails unless every given key is a non-empty value in the Info.plist. A key written KEY=TEXT
# must also have TEXT in its value (for an array: one of its entries).
# Usage: scripts/check-plist-keys.sh <Info.plist> <key>[=<text>]...
set -euo pipefail
plist="$1"
shift
for arg in "$@"; do
  key="${arg%%=*}"
  want=""
  [ "$key" = "$arg" ] || want="${arg#*=}"
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>&1) || {
    echo "$key missing from $plist: $value" >&2
    exit 1
  }
  [ -n "$value" ] || { echo "$key is empty in $plist" >&2; exit 1; }
  if [ -n "$want" ] && ! grep -qF -- "$want" <<<"$value"; then
    echo "$key in $plist lacks $want: $value" >&2
    exit 1
  fi
done

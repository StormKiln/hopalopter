#!/usr/bin/env bash
# Fails unless the signed app carries every given entitlement (a true boolean).
# Usage: scripts/check-entitlements.sh <App.app> <entitlement>...
set -euo pipefail
app="$1"
shift
file=$(mktemp)
trap 'rm -f "$file"' EXIT
codesign -d --entitlements "$file" --xml "$app" >/dev/null 2>&1 || codesign -d --entitlements ":$file" "$app" >/dev/null 2>&1 || {
  echo "cannot read the entitlements of $app (unsigned?)" >&2
  exit 1
}
for key in "$@"; do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$file" 2>&1) || value=missing
  [ "$value" = true ] || { echo "$key is '$value' in the signed $app, expected true" >&2; exit 1; }
done

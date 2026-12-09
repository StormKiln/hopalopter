#!/usr/bin/env bash
# Fails when a built Info.plist has no MWPAllowedAPIHosts: such an app refuses every pairing
# link. Used by `make app-build-release RELEASE_REQUIRE_HOSTS=1` (the TestFlight path).
set -euo pipefail

plist=${1:?usage: check-release-hosts.sh <Info.plist>}
hosts=$(/usr/libexec/PlistBuddy -c 'Print :MWPAllowedAPIHosts' "$plist" 2>/dev/null || true)
if [ -z "${hosts//[[:space:]]/}" ]; then
	echo "Release MWPAllowedAPIHosts is empty: run 'make config-pull' to write the API host" \
		"into App/Config/Local.xcconfig (see docs/release.md, infra/README.md)" >&2
	exit 1
fi
echo "Release MWPAllowedAPIHosts: $hosts"

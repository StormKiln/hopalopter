#!/bin/sh
# TestFlight helpers for the Makefile (docs/release.md). Run from the repo root.
#
#   testflight.sh check [archive|upload]   validate config, list everything missing, exit 1 if any
#   testflight.sh team                     print the team ID (env DEVELOPMENT_TEAM overrides)
#   testflight.sh key-path                 print ASC_KEY_PATH as an absolute path
#   testflight.sh bundle-id                print the bundle ID from App/Config/Brand.xcconfig
#   testflight.sh marketing-version        print MARKETING_VERSION from project.yml
#   testflight.sh export-options <out>     write ExportOptions.plist for an App Store Connect upload
#
# Config comes from the xcconfigs (Brand.xcconfig for the bundle id; the team and the Release API
# host come from the gitignored Local.xcconfig that `make config-pull` generates, which overrides
# Signing.xcconfig and Release.xcconfig last, as in the build) and, for upload, env ASC_KEY_ID,
# ASC_ISSUER_ID and ASC_KEY_PATH (the .p8 stays outside the repo).
set -eu

CONFIG=App/Config
API_HOST_RE='^[a-z0-9]+\.execute-api\.[a-z0-9-]+\.amazonaws\.com$'

# Value of KEY across the given xcconfigs (later files and later lines win), or empty. A
# `KEY[config=Release]` line counts (config-pull writes the hosts that way).
xcconfig_value() {
    key=$1
    shift
    for f in "$@"; do
        [ -f "$f" ] || continue
        sed -nE "s/^[[:space:]]*$key(\[config=Release\])?[[:space:]]*=[[:space:]]*([^/]*[^/[:space:]])?[[:space:]]*(\/\/.*)?$/\\2/p" "$f"
    done | tail -n 1
}

team() {
    if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
        echo "$DEVELOPMENT_TEAM"
    else
        xcconfig_value DEVELOPMENT_TEAM "$CONFIG/Signing.xcconfig" "$CONFIG/Local.xcconfig"
    fi
}

bundle_id() {
    prefix=$(xcconfig_value BUNDLE_ID_PREFIX "$CONFIG/Brand.xcconfig")
    xcconfig_value PRODUCT_BUNDLE_IDENTIFIER "$CONFIG/Brand.xcconfig" | sed "s/\$(BUNDLE_ID_PREFIX)/$prefix/"
}

# ASC_KEY_PATH as an absolute, symlink-free directory plus file name (a leading ~/ is expanded).
# Resolved here, in quoted shell, because make's $(abspath) splits paths on spaces.
key_path() {
    p=${ASC_KEY_PATH:?ASC_KEY_PATH is not set}
    case "$p" in "~/"*) p="$HOME/${p#"~/"}" ;; esac
    d=$(cd "$(dirname "$p")" && pwd -P)
    echo "$d/$(basename "$p")"
}

# MARKETING_VERSION from project.yml (the version testers see).
marketing_version() {
    v=$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9.]+)"?.*/\1/p' project.yml | head -n 1)
    [ -n "$v" ] || { echo "No MARKETING_VERSION in project.yml" >&2; exit 1; }
    echo "$v"
}

check() {
    mode=${1:-upload}
    missing=""
    add() { missing="$missing
  - $1"; }

    t=$(team)
    if [ -z "$t" ]; then
        add "DEVELOPMENT_TEAM is empty: run make config-pull (writes App/Config/Local.xcconfig from the MWP_DEVELOPMENT_TEAM Actions variable)"
    elif ! echo "$t" | grep -Eq '^[A-Z0-9]{10}$'; then
        add "DEVELOPMENT_TEAM: '$t' is not a 10-character team ID (A-Z, 0-9)"
    fi

    b=$(bundle_id)
    case "$b" in
        com.stormkiln.magicwoodsplayer) ;;
        *) add "Bundle id is '$b' in App/Config/Brand.xcconfig, expected com.stormkiln.magicwoodsplayer" ;;
    esac
    style=$(xcconfig_value CODE_SIGN_STYLE "$CONFIG/Signing.xcconfig" "$CONFIG/Local.xcconfig")
    [ "$style" = Automatic ] || add "CODE_SIGN_STYLE is '$style', expected Automatic (App/Config/Signing.xcconfig)"

    hosts=$(xcconfig_value MWP_ALLOWED_API_HOSTS "$CONFIG/Release.xcconfig" "$CONFIG/Local.xcconfig")
    if [ -z "$hosts" ]; then
        add "MWP_ALLOWED_API_HOSTS is empty in Release: the app would refuse every pairing link; run make config-pull (App/Config/Local.xcconfig, infra/README.md)"
    else
        # Every word must be a real API Gateway host: no \$(inherited) (it would pull in the Debug
        # list), no localhost or loopback, no wildcard or typo.
        set -f
        for h in $hosts; do
            echo "$h" | grep -Eq "$API_HOST_RE" ||
                add "MWP_ALLOWED_API_HOSTS word '$h' is not an API Gateway host (<id>.execute-api.<region>.amazonaws.com)"
        done
        set +f
    fi

    [ -f "App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png" ] || add "App icon (make app-icon)"
    [ -f "App/Resources/PrivacyInfo.xcprivacy" ] || add "App/Resources/PrivacyInfo.xcprivacy"

    if [ "$mode" = upload ]; then
        [ -n "${ASC_KEY_ID:-}" ] || add "ASC_KEY_ID: App Store Connect API key ID (env)"
        [ -n "${ASC_ISSUER_ID:-}" ] || add "ASC_ISSUER_ID: App Store Connect API issuer ID (env)"
        if [ -z "${ASC_KEY_PATH:-}" ]; then
            add "ASC_KEY_PATH: path to the AuthKey_<KEY_ID>.p8 file (env)"
        elif [ ! -f "$ASC_KEY_PATH" ]; then
            add "ASC_KEY_PATH: no file at $ASC_KEY_PATH"
        else
            # The key must live outside the repo, or one `git add .` could publish it.
            keydir=$(dirname "$(key_path)")
            root=$(pwd -P)
            case "$keydir/" in
                "$root"/*) add "ASC_KEY_PATH is inside the repo ($keydir): move the .p8 out of it" ;;
            esac
        fi
    fi

    for tool in xcodegen xcodebuild uv; do
        command -v "$tool" >/dev/null 2>&1 || add "$tool (not on PATH)"
    done

    echo "Bundle ID:    $b"
    echo "Version:      $(marketing_version)"
    echo "Team:         ${t:-<missing>}"
    echo "API host:     ${hosts:-<missing>}"
    echo "Build number: ${BUILD_NUMBER:-<from git>}"

    if [ -n "$missing" ]; then
        echo "Not ready for TestFlight. Missing:$missing" >&2
        echo "See docs/release.md." >&2
        exit 1
    fi
    echo "TestFlight config OK ($mode)."
}

export_options() {
    out=$1
    t=$(team)
    [ -n "$t" ] || { echo "No DEVELOPMENT_TEAM" >&2; exit 1; }
    mkdir -p "$(dirname "$out")"
    cat > "$out" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>teamID</key>
	<string>$t</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>testFlightInternalTestingOnly</key>
	<false/>
</dict>
</plist>
PLIST
    plutil -lint "$out" >/dev/null
}

case "${1:-}" in
    check) check "${2:-upload}" ;;
    team) team ;;
    key-path) key_path ;;
    bundle-id) bundle_id ;;
    marketing-version) marketing_version ;;
    export-options) export_options "${2:?output path}" ;;
    *) echo "usage: $0 check [archive|upload] | team | key-path | bundle-id | marketing-version | export-options <out>" >&2; exit 2 ;;
esac

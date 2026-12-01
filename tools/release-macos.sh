#!/bin/bash
# Builds a Developer ID signed Molanzi release, notarizes and staples the app, packages it into a
# DMG, notarizes and staples the DMG, verifies both with Gatekeeper and writes a SHA-256 file.
#
# MOLANZI_SIGNING_IDENTITY  Developer ID Application certificate name or SHA-1 (default: the only one in the keychain)
# MOLANZI_APP_PATH          where to build the app (default: build/Molanzi.app)
# MOLANZI_DMG_DIR           where to write the DMG and checksum (default: build)
# Notarization credentials: see tools/notarize.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -ne 0 ]]; then echo "Usage: $0" >&2; exit 2; fi

identity="${MOLANZI_SIGNING_IDENTITY:-auto}"
if [[ "$identity" == auto ]]; then
    candidates=()
    while IFS= read -r candidate; do
        candidates+=("$candidate")
    done < <(security find-identity -v -p codesigning \
             | awk '/^[[:space:]]*[0-9]+\)/ && /"Developer ID Application: / { print $2 }')
    if [[ ${#candidates[@]} -ne 1 ]]; then
        echo "Found ${#candidates[@]} Developer ID Application identities; set MOLANZI_SIGNING_IDENTITY to one of:" >&2
        security find-identity -v -p codesigning | grep 'Developer ID Application' >&2 || true
        exit 2
    fi
    identity="${candidates[0]}"
fi
if [[ "$identity" == - ]]; then
    echo "A notarized release needs a Developer ID Application identity, not ad-hoc signing." >&2
    exit 2
fi

app="${MOLANZI_APP_PATH:-$root/build/Molanzi.app}"
dmg_dir="${MOLANZI_DMG_DIR:-$root/build}"
export MOLANZI_SIGNING_IDENTITY="$identity" MOLANZI_HARDENED_RUNTIME=1 MOLANZI_APP_PATH="$app" MOLANZI_DMG_DIR="$dmg_dir"

"$root/tools/build-macos.sh" --release
"$root/tools/notarize.sh" "$app"
# The DMG is built from the stapled app, so a copy dragged out of it launches offline too.
"$root/tools/package-dmg.sh"

version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
architecture="$(lipo -archs "$app/Contents/MacOS/Molanzi" | tr ' ' '-')"
dmg="$dmg_dir/Molanzi-$version-$architecture.dmg"
if [[ ! -f "$dmg" ]]; then echo "Expected DMG not found: $dmg" >&2; exit 1; fi
"$root/tools/notarize.sh" "$dmg"

echo "Verifying what users will download..."
codesign --verify --deep --strict --verbose=2 "$app"
spctl --assess --type execute --verbose=2 "$app"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
xcrun stapler validate "$app"
xcrun stapler validate "$dmg"

(cd "$dmg_dir" && shasum -a 256 "$(basename "$dmg")" >"$(basename "$dmg").sha256")
cat "$dmg.sha256"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        echo "version=$version"
        echo "dmg=$dmg"
        echo "sha256=$dmg.sha256"
    } >>"$GITHUB_OUTPUT"
fi
echo "Release ready: $dmg"

#!/bin/bash
# Notarizes a signed Molanzi.app or DMG with Apple, then staples the ticket to it.
#
# Credentials, first match wins:
#   1. App Store Connect API key: APP_STORE_CONNECT_API_KEY_PATH (the .p8 file),
#      APP_STORE_CONNECT_API_KEY_ID, APP_STORE_CONNECT_API_ISSUER_ID
#   2. Apple ID: APPLE_ID, APPLE_TEAM_ID, APPLE_APP_SPECIFIC_PASSWORD
#   3. A notarytool keychain profile named by MOLANZI_NOTARY_PROFILE (default: molanzi-notary),
#      created once with: xcrun notarytool store-credentials molanzi-notary
set -euo pipefail
if [[ $# -ne 1 ]]; then echo "Usage: $0 PATH_TO_APP_OR_DMG" >&2; exit 2; fi
target="${1%/}"
if [[ ! -e "$target" ]]; then echo "Not found: $target" >&2; exit 1; fi
case "$target" in
    *.app) kind=app ;;
    *.dmg) kind=dmg ;;
    *) echo "Only .app bundles and .dmg images can be notarized here: $target" >&2; exit 2 ;;
esac

require() {
    local name
    for name in "$@"; do
        if [[ -z "${!name:-}" ]]; then
            echo "Missing $name for notarization." >&2
            exit 1
        fi
    done
}
if [[ -n "${APP_STORE_CONNECT_API_KEY_PATH:-}" ]]; then
    require APP_STORE_CONNECT_API_KEY_ID APP_STORE_CONNECT_API_ISSUER_ID
    if [[ ! -f "$APP_STORE_CONNECT_API_KEY_PATH" ]]; then
        echo "API key file not found: $APP_STORE_CONNECT_API_KEY_PATH" >&2
        exit 1
    fi
    auth=(--key "$APP_STORE_CONNECT_API_KEY_PATH" --key-id "$APP_STORE_CONNECT_API_KEY_ID"
          --issuer "$APP_STORE_CONNECT_API_ISSUER_ID")
    auth_label="App Store Connect API key $APP_STORE_CONNECT_API_KEY_ID"
elif [[ -n "${APPLE_ID:-}" ]]; then
    require APPLE_TEAM_ID APPLE_APP_SPECIFIC_PASSWORD
    auth=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD")
    auth_label="Apple ID"
else
    profile="${MOLANZI_NOTARY_PROFILE:-molanzi-notary}"
    auth=(--keychain-profile "$profile")
    auth_label="keychain profile $profile"
fi

# Apple rejects anything without a Developer ID signature, the hardened runtime and a secure
# timestamp. Checking here fails in seconds instead of after an upload and a queue.
codesign --verify --strict "$target"
details="$(codesign --display --verbose=4 "$target" 2>&1)"
if ! grep -q '^Authority=Developer ID Application:' <<<"$details"; then
    echo "$target is not signed with a Developer ID Application certificate; Apple will not notarize it." >&2
    exit 1
fi
if ! grep -q '^Timestamp=' <<<"$details"; then
    echo "$target has no secure timestamp; sign it with --timestamp." >&2
    exit 1
fi
if [[ "$kind" == app ]]; then
    codesign --verify --deep --strict "$target"
    while IFS= read -r -d '' code; do
        # Read the whole output first: grep -q stops early, and with pipefail codesign's broken pipe fails the check.
        details="$(codesign --display --verbose=2 "$code" 2>&1)"
        if ! grep -q '^CodeDirectory.*[(,]runtime[,)]' <<<"$details"; then
            echo "Hardened runtime is off for $code; build the release with a Developer ID identity." >&2
            exit 1
        fi
    done < <(find "$target/Contents/MacOS" "$target/Contents/Frameworks" -maxdepth 1 \
                  \( -name '*.framework' -o -type f \) -print0)
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
upload="$target"
if [[ "$kind" == app ]]; then
    # notarytool takes a zip, DMG or package; ditto keeps the bundle's symlinks and metadata.
    upload="$work/$(basename "$target" .app).zip"
    ditto -c -k --sequesterRsrc --keepParent "$target" "$upload"
fi

echo "Submitting $(basename "$target") for notarization with $auth_label..."
set +e
xcrun notarytool submit "$upload" "${auth[@]}" --wait --timeout 2h --output-format json >"$work/result.json"
submit_status=$?
set -e
submission_id="$(plutil -extract id raw -o - "$work/result.json" 2>/dev/null || true)"
status="$(plutil -extract status raw -o - "$work/result.json" 2>/dev/null || true)"
if [[ "$status" != Accepted ]]; then
    echo "Notarization did not succeed (status: ${status:-unknown}, notarytool exit $submit_status)." >&2
    cat "$work/result.json" >&2
    if [[ -n "$submission_id" ]]; then
        echo "Apple's log for submission $submission_id:" >&2
        xcrun notarytool log "$submission_id" "${auth[@]}" >&2 || true
    fi
    exit 1
fi
echo "Accepted: submission $submission_id"

xcrun stapler staple "$target"
xcrun stapler validate "$target"
echo "Notarized and stapled: $target"

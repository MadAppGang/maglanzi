#!/bin/bash
# Imports the Developer ID Application certificate into a temporary keychain on a CI runner,
# or deletes that keychain again.
#
#   tools/import-signing-certificate.sh import   needs MACOS_CERTIFICATE_P12_BASE64, MACOS_CERTIFICATE_PASSWORD
#   tools/import-signing-certificate.sh delete
#
# On GitHub Actions the chosen identity is written to GITHUB_ENV as MOLANZI_SIGNING_IDENTITY.
# This edits the user keychain search list, so it is meant for disposable runners.
set -euo pipefail
mode="${1:-}"
keychain="${MOLANZI_SIGNING_KEYCHAIN:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/molanzi-signing.keychain-db}"

case "$mode" in
    delete)
        if [[ -f "$keychain" ]]; then
            security delete-keychain "$keychain"
            echo "Deleted $keychain"
        fi
        exit 0
        ;;
    import) ;;
    *) echo "Usage: $0 import|delete" >&2; exit 2 ;;
esac

for name in MACOS_CERTIFICATE_P12_BASE64 MACOS_CERTIFICATE_PASSWORD; do
    if [[ -z "${!name:-}" ]]; then
        echo "Missing $name; cannot import the signing certificate." >&2
        exit 1
    fi
done
if [[ -e "$keychain" ]]; then
    echo "$keychain already exists; run '$0 delete' first." >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if ! printf '%s' "$MACOS_CERTIFICATE_P12_BASE64" | base64 --decode >"$work/certificate.p12" 2>/dev/null \
        || [[ ! -s "$work/certificate.p12" ]]; then
    echo "MACOS_CERTIFICATE_P12_BASE64 is not valid base64." >&2
    exit 1
fi

# Nobody types this password; it only has to unlock the keychain for this run.
keychain_password="$(openssl rand -base64 32)"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
if ! security import "$work/certificate.p12" -k "$keychain" -f pkcs12 -P "$MACOS_CERTIFICATE_PASSWORD" \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null; then
    echo "Could not import the .p12; check MACOS_CERTIFICATE_PASSWORD and that the file holds the private key." >&2
    exit 1
fi
# An exported .p12 holds only the leaf certificate. codesign needs the Developer ID intermediates
# to build the chain, and the runner image is not guaranteed to have them.
for ca in DeveloperIDG2CA DeveloperIDCA; do
    curl -fsSL --retry 3 "https://www.apple.com/certificateauthority/$ca.cer" -o "$work/$ca.cer"
    security import "$work/$ca.cer" -k "$keychain" >/dev/null 2>&1 || true
done
# Lets codesign use the private key without a UI prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null

search_list=("$keychain")
while IFS= read -r entry; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry#\"}"
    entry="${entry%\"}"
    [[ -n "$entry" && "$entry" != "$keychain" ]] && search_list+=("$entry")
done < <(security list-keychains -d user)
security list-keychains -d user -s "${search_list[@]}"

identities=()
while IFS= read -r identity; do
    identities+=("$identity")
done < <(security find-identity -v -p codesigning "$keychain" \
         | awk '/^[[:space:]]*[0-9]+\)/ && /"Developer ID Application: / { print $2 }')
if [[ ${#identities[@]} -ne 1 ]]; then
    echo "Expected one valid Developer ID Application identity in the .p12, found ${#identities[@]}:" >&2
    security find-identity -v -p codesigning "$keychain" >&2
    exit 1
fi
identity="${identities[0]}"
echo "Imported signing identity:"
security find-identity -v -p codesigning "$keychain" | grep "$identity"
if [[ -n "${GITHUB_ENV:-}" ]]; then
    {
        echo "MOLANZI_SIGNING_IDENTITY=$identity"
        echo "MOLANZI_SIGNING_KEYCHAIN=$keychain"
    } >>"$GITHUB_ENV"
fi

#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
configuration=debug
if [[ "${1:-}" == "--release" ]]; then configuration=release
elif [[ -n "${1:-}" ]]; then echo "Usage: $0 [--release]" >&2; exit 2; fi
# Prefer a stable keychain identity so ad-hoc re-signing does not change the permission identity on every rebuild.
signing_identity="${MOLANZI_SIGNING_IDENTITY:-auto}"
if [[ "$signing_identity" == auto ]]; then
    identities=()
    while IFS= read -r identity; do
        identities+=("$identity")
    done < <(security find-identity -v -p codesigning | awk '/^[[:space:]]*[0-9]+\)/ { print $2 }')
    case ${#identities[@]} in
        0)
            signing_identity=-
            echo "Warning: no code-signing identity found; using ad-hoc signing. Rebuilds may require renewed permissions." >&2
            ;;
        1) signing_identity="${identities[0]}" ;;
        *)
            echo "Multiple code-signing identities found. Set MOLANZI_SIGNING_IDENTITY to a certificate name or SHA-1 hash:" >&2
            security find-identity -v -p codesigning >&2
            exit 2
            ;;
    esac
fi
voice_model="$("$root/tools/fetch-voice-model.sh")"
swift build --package-path "$root/native" -c "$configuration"
bin_dir="$(swift build --package-path "$root/native" -c "$configuration" --show-bin-path)"
# Moving or overwriting a running app can cut off its microphone, so the output path can be changed.
app="${MOLANZI_APP_PATH:-$root/build/Molanzi.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin_dir/Molanzi" "$app/Contents/MacOS/Molanzi"
# Release builds strip debug symbols; the speech SDK more than doubles the size of an unstripped binary.
if [[ "$configuration" == release ]]; then strip -x "$app/Contents/MacOS/Molanzi"; fi
rm -rf "$app/Contents/Frameworks"
mkdir -p "$app/Contents/Frameworks"
for name in CTranscribe llama; do
    if [[ ! -d "$bin_dir/$name.framework" ]]; then
        echo "Missing model engine: $bin_dir/$name.framework" >&2
        exit 1
    fi
    ditto "$bin_dir/$name.framework" "$app/Contents/Frameworks/$name.framework"
done
install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Molanzi"
rm -rf "$app/Contents/Resources/Licenses"
mkdir -p "$app/Contents/Resources/Licenses"
cp "$root"/native/Sources/TranscribeCpp/LICENSE* "$root"/native/Sources/LocalText/LICENSE* "$root"/native/Resources/Licenses/LICENSE* \
    "$app/Contents/Resources/Licenses/"
# Recognizes people by voice.
rm -rf "$app/Contents/Resources/VoiceModel.mlmodelc"
xcrun coremlcompiler compile "$voice_model" "$app/Contents/Resources" >/dev/null
rm -rf "$app/Contents/Resources/Molanzi_MolanziCore.bundle"
cp "$root/native/Resources/Info.plist" "$app/Contents/Info.plist"
iconset="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "$iconset")"' EXIT
swift "$root/tools/make-app-icon.swift" "$iconset"
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
# Notarization needs the hardened runtime and a secure timestamp on every piece of code.
# A release signed with a real identity gets both; MOLANZI_HARDENED_RUNTIME=0 or 1 overrides that.
# Ad-hoc signing has no team, so the runtime's library validation would refuse the bundled frameworks.
hardened_runtime="${MOLANZI_HARDENED_RUNTIME:-auto}"
if [[ "$hardened_runtime" == auto ]]; then
    hardened_runtime=0
    if [[ "$configuration" == release && "$signing_identity" != - ]]; then hardened_runtime=1; fi
fi
if [[ "$hardened_runtime" != 0 && "$hardened_runtime" != 1 ]]; then
    echo "MOLANZI_HARDENED_RUNTIME must be auto, 0 or 1." >&2
    exit 2
fi
sign_flags=(--force --sign "$signing_identity")
app_flags=()
if [[ "$hardened_runtime" == 1 ]]; then
    sign_flags+=(--options runtime)
    app_flags+=(--entitlements "$root/tools/Molanzi.entitlements")
    # Ad-hoc signatures cannot carry a timestamp.
    if [[ "$signing_identity" != - ]]; then sign_flags+=(--timestamp); fi
fi
# Sign inside-out: nested code first, the app last, so the app's seal covers the final nested signatures.
for name in CTranscribe llama; do
    codesign "${sign_flags[@]}" "$app/Contents/Frameworks/$name.framework"
done
codesign "${sign_flags[@]}" ${app_flags[@]+"${app_flags[@]}"} --identifier com.madappgang.molanzi "$app"
codesign --verify --deep --strict "$app"
codesign --display --requirements - "$app"
echo "Built: $app"
echo "Open: open \"$app\""

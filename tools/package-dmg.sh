#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# MOLANZI_APP_PATH and MOLANZI_DMG_DIR let a release be packaged away from the app that is running.
app="${MOLANZI_APP_PATH:-$root/build/Molanzi.app}"
output_dir="${MOLANZI_DMG_DIR:-$root/build}"
if [[ $# -ne 0 ]]; then echo "Usage: $0" >&2; exit 2; fi
codesign --verify --strict "$app"
version="$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")"
architecture="$(lipo -archs "$app/Contents/MacOS/Molanzi" | tr ' ' '-')"
if [[ ! "$version" =~ ^[A-Za-z0-9._-]+$ || ! "$architecture" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "Invalid app version or architecture for DMG filename." >&2
    exit 1
fi
mkdir -p "$output_dir"
output="$output_dir/Molanzi-$version-$architecture.dmg"
work="$(mktemp -d "$output_dir/.dmg-XXXXXX")"
mount_point="$work/mounted"
mounted=0
detach_image() {
    local attempt
    for attempt in 1 2 3; do
        if hdiutil detach "$mount_point" -quiet; then
            mounted=0
            return 0
        fi
        sleep 1
    done
    return 1
}
cleanup() {
    local status=$?
    trap - EXIT
    # Keep the directory if detaching failed; never recursively delete a volume that is still mounted.
    if [[ "$mounted" == 1 ]] && ! detach_image; then
        echo "Could not unmount $mount_point; temporary files retained at $work." >&2
        exit 1
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$work/staging" "$mount_point"
ditto "$app" "$work/staging/Molanzi.app"
ln -s /Applications "$work/staging/Applications"
cp "$app/Contents/Resources/AppIcon.icns" "$work/VolumeIcon.icns"

# Take the identity from the signed app's public certificate so the DMG and app share one certificate without exporting the private key.
codesign --display --extract-certificates="$work/cert-" "$app"
signing_identity=-
dmg_sign_flags=()
if [[ -f "$work/cert-0" ]]; then
    signing_identity="$(shasum -a 1 "$work/cert-0" | awk '{print $1}')"
    # Notarization rejects a signed DMG without a secure timestamp.
    dmg_sign_flags+=(--timestamp)
fi
hdiutil create -volname Molanzi -srcfolder "$work/staging" -format UDRW -fs HFS+ "$work/writable.dmg"
# The volume icon must be written inside the image so it survives downloading or copying the DMG.
mounted=1
hdiutil attach "$work/writable.dmg" -nobrowse -mountpoint "$mount_point" -quiet
cp "$work/VolumeIcon.icns" "$mount_point/.VolumeIcon.icns"
xcrun SetFile -a C "$mount_point"
detach_image
hdiutil convert "$work/writable.dmg" -format UDZO -o "$work/Molanzi.dmg"
swift "$root/tools/set-file-icon.swift" "$work/VolumeIcon.icns" "$work/Molanzi.dmg"
codesign --force --sign "$signing_identity" ${dmg_sign_flags[@]+"${dmg_sign_flags[@]}"} --identifier com.madappgang.molanzi.dmg "$work/Molanzi.dmg"
codesign --verify --strict "$work/Molanzi.dmg"
hdiutil verify "$work/Molanzi.dmg"

# Verify the signature, contents and install entry on the actually mounted files; replace the previous artifact only on success.
mounted=1
hdiutil attach "$work/Molanzi.dmg" -readonly -nobrowse -mountpoint "$mount_point" -quiet
codesign --verify --strict "$mount_point/Molanzi.app"
diff -qr "$app" "$mount_point/Molanzi.app"
[[ -L "$mount_point/Applications" && "$(readlink "$mount_point/Applications")" == /Applications ]]
cmp "$work/VolumeIcon.icns" "$mount_point/.VolumeIcon.icns"
[[ "$(xcrun GetFileInfo -a "$mount_point")" == *C* ]]
[[ "$(xcrun GetFileInfo -a "$work/Molanzi.dmg")" == *C* ]]
detach_image
mv -f "$work/Molanzi.dmg" "$output"
echo "DMG: $output"
echo "Install: open the DMG and drag Molanzi into Applications."

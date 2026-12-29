#!/bin/bash
# Prints the path of the voice model that recognizes people, downloading it when this checkout does not have it yet.
# The folder is named after the checksum, so a new model never mixes with an old one.
# MOLANZI_VOICE_MODEL names a local .mlpackage to use instead, such as one from tools/convert-voice-model.py.
set -euo pipefail
url="https://github.com/MadAppGang/maglanzi/releases/download/voice-model-1/VoiceModel.mlpackage.zip"
sha256="3bf7c8a78c9a8050fc6c462585980e141ee87c808a6432dfeac8ac08ad8c2c80"
if [[ -n "${MOLANZI_VOICE_MODEL:-}" ]]; then
    if [[ ! -d "$MOLANZI_VOICE_MODEL" ]]; then echo "No voice model at $MOLANZI_VOICE_MODEL" >&2; exit 1; fi
    echo "$MOLANZI_VOICE_MODEL"
    exit
fi
folder="$(cd "$(dirname "$0")/.." && pwd)/build/voice-model/$sha256"
if [[ ! -d "$folder" ]]; then
    mkdir -p "$(dirname "$folder")"
    work="$(mktemp -d "$(dirname "$folder")/download.XXXXXX")"
    trap 'rm -rf "$work"' EXIT
    echo "Downloading the voice model (23 MB)..." >&2
    if ! curl -fsSL --retry 3 "$url" -o "$work/model.zip"; then
        echo "Could not download the voice model from $url" >&2
        exit 1
    fi
    if [[ "$(shasum -a 256 "$work/model.zip" | cut -d' ' -f1)" != "$sha256" ]]; then
        echo "The voice model from $url is not the expected file." >&2
        exit 1
    fi
    mkdir "$work/model"
    unzip -q "$work/model.zip" -d "$work/model"
    # Moved into place only when complete, so an interrupted download is never used.
    mv "$work/model" "$folder"
fi
echo "$folder/VoiceModel.mlpackage"

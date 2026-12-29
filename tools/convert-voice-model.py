"""Converts ReDimNet2+ (speaker voiceprints) to build/VoiceModel.mlpackage.

Input: 5 s of 16 kHz mono audio from -1 to 1. Output: a voiceprint of 192 numbers, of length 1 together.
Weights are stored as 16-bit floats. The model has to run on the CPU: the Neural Engine returns wrong results.

    uv venv --python 3.12 /tmp/voice-model
    uv pip install --python /tmp/voice-model/bin/python torch==2.7.0 torchaudio==2.7.0 coremltools==9.0 \\
        numpy==2.0.2 'scipy<1.15' omegaconf hydra-core scikit-learn
    /tmp/voice-model/bin/python tools/convert-voice-model.py

Builds download the published model, see tools/fetch-voice-model.sh. To build with the converted one instead:

    make build MOLANZI_VOICE_MODEL="$PWD/build/VoiceModel.mlpackage"
"""
import hashlib, pathlib, shutil, subprocess, sys, tempfile, urllib.request

import coremltools as ct
import numpy as np
import torch

CODE = "https://github.com/lab260ai/redimnet2-plus", "2a8d6dbd6d85e337a20b1d74ed3323c44bff86c5"
WEIGHTS = "https://huggingface.co/lab260/redimnet2-plus/resolve/8c27e7129ed1f532062e82f507c172ef70a4cfe5/pytorch_model_fsdp.bin"
SHA256 = "57056ea3ff1afcf6d825f0f44abc0a4c68fcdd6738ec36e23017df060712f02b"
SAMPLES = 80_000
TARGET = pathlib.Path(__file__).resolve().parent.parent / "build/VoiceModel.mlpackage"


def main():
    with tempfile.TemporaryDirectory() as folder:
        folder = pathlib.Path(folder)
        subprocess.run(["git", "init", "-q", folder / "code"], check=True)
        subprocess.run(["git", "-C", folder / "code", "fetch", "-q", "--depth", "1", *CODE], check=True)
        subprocess.run(["git", "-C", folder / "code", "checkout", "-q", "FETCH_HEAD"], check=True)
        urllib.request.urlretrieve(WEIGHTS, folder / "weights.bin")
        if hashlib.sha256((folder / "weights.bin").read_bytes()).hexdigest() != SHA256:
            sys.exit("The weights are not the expected file.")
        sys.path.insert(0, str(folder / "code"))
        from asv.models.redimnet2 import ReDimNet2Encoder

        encoder = ReDimNet2Encoder(model_name="b6", pretrained=False, model_overrides={"out_channels": 224, "return_2d_output": True})
        weights = torch.load(folder / "weights.bin", map_location="cpu", weights_only=True)
        names = {k: k.replace("_orig_mod.", "").replace("module.", "") for k in weights}
        encoder.load_state_dict({n.removeprefix("encoder."): weights[k] for k, n in names.items() if n.startswith("encoder.")}, strict=True)

        class Voiceprint(torch.nn.Module):
            def __init__(self):
                super().__init__()
                self.encoder = encoder

            def forward(self, waveform):
                return torch.nn.functional.normalize(self.encoder(self.encoder.spec_frontend(waveform)), dim=1)

        model = Voiceprint().eval()
        example = torch.from_numpy(np.random.default_rng(0).normal(0, 0.05, (1, SAMPLES)).astype(np.float32))
        with torch.no_grad():
            expected = model(example).numpy()[0]
            traced = torch.jit.trace(model, example, check_trace=False)
        converted = ct.convert(traced, inputs=[ct.TensorType(name="waveform", shape=example.shape, dtype=np.float32)],
                               outputs=[ct.TensorType(name="voiceprint", dtype=np.float32)], minimum_deployment_target=ct.target.macOS14,
                               compute_precision=ct.precision.FLOAT16, compute_units=ct.ComputeUnit.CPU_ONLY)
        converted.short_description = "ReDimNet2+ speaker voiceprints, converted from lab260/redimnet2-plus"
        converted.author = "LAB260"
        converted.license = "Apache-2.0"
        same = float(converted.predict({"waveform": example.numpy()})["voiceprint"][0] @ expected)
        if same < 0.999:
            sys.exit("The converted model differs from the original: similarity %.4f" % same)
        shutil.rmtree(TARGET, ignore_errors=True)
        TARGET.parent.mkdir(exist_ok=True)
        converted.save(str(TARGET))
        print("Wrote %s, similarity to the original %.5f" % (TARGET, same))


if __name__ == "__main__":
    main()

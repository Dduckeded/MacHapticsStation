#!/usr/bin/env python3
"""Build-time conversion script: trained stem-separation model → CoreML.

NOT RUN AT APP BUILD TIME and NOT a runtime dependency. Run manually when a
trained causal streaming separator (see Core/AudioSeparation/
CoreMLStemInference.swift for the expected model contract) is ready:

    pip install coremltools torch   # coremltools was NOT installed on the
                                    # dev machine at implementation time
                                    # (checked 2027-01-02; python3 3.13)
    python3 Tools/convert-stem-model.py --checkpoint waveformer-game.pth \
        --out MacHapticsStation/Resources/AudioSeparation/stem-separator.mlpackage

Then compile and bundle:
    xcrun coremlcompiler compile \
        MacHapticsStation/Resources/AudioSeparation/stem-separator.mlpackage \
        MacHapticsStation/Resources/AudioSeparation/
    # → stem-separator.mlmodelc (add to build.sh's payload copy step)

Model requirements (enforced by the app's loader):
  * Input  "pcm"           : float32 [2048] — 48 kHz mono PCM chunk, causal
    (output depends only on current + past chunks; a Waveformer-style
    block-streaming model fits after export).
  * Output "stem_levels"   : float32 [4] — per-stem energy 0...1 in the
    order [vocals, drums, bass, other].
  * Optional "stem_transients": float32 [4] — per-stem onset strength 0...1.
  * Quantized (weight palettization / int8) to stay within the ≤ 10 MB
    budget — the app bundle is already ~120 MB.

License gate before bundling any weights: must be compatible with a
non-commercial CC BY-NC app that already bundles LGPL ffmpeg (MIT / BSD /
Apache-2.0 preferred — e.g. Waveformer MIT, causal Conv-TasNet MIT, GTCRN
MIT, per the reference survey).
"""

import argparse
import sys


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkpoint", required=True, help="trained PyTorch checkpoint (.pth)")
    parser.add_argument("--out", required=True, help="output .mlpackage path")
    parser.add_argument("--min-os", default="14.2", help="minimum deployment target (default 14.2)")
    args = parser.parse_args()

    try:
        import coremltools as ct  # type: ignore
        import torch  # type: ignore
    except ImportError as exc:
        print(f"missing toolchain: {exc}", file=sys.stderr)
        print("pip install coremltools torch", file=sys.stderr)
        return 1

    print("This script is a scaffold: load your causal streaming model,")
    print("wrap it so one forward call maps [2048] PCM → [4] stem levels,")
    print("then trace and convert, e.g.:")
    print(f"""
    model = load_causal_model({args.checkpoint!r})   # your loader
    model.eval()
    example = torch.zeros(1, 2048)

    class Wrapper(torch.nn.Module):
        def forward(self, pcm):
            stems = model(pcm)          # [1, 4] in 0..1
            return {{"stem_levels": stems}}

    traced = torch.jit.trace(Wrapper().eval(), example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="pcm", shape=(2048,), dtype=np.float32)],
        outputs=[ct.TensorType(name="stem_levels")],
        minimum_deployment_target=ct.target.macOS{args.min_os},
        compute_precision=ct.precision.FLOAT32,
    )
    mlmodel.save({args.out!r})
    """)
    print("Then quantize with ct.optimize.coreml.* and verify against the")
    print("harness (Tools/test-stem-separation.swift).")
    return 0


if __name__ == "__main__":
    sys.exit(main())

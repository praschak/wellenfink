"""Developer-only. Export verified MPASCNet weights and an optional stereo parity fixture."""
import argparse
import json
from pathlib import Path
import sys
from types import SimpleNamespace

import torch
from model_archive import export, sha256

ROOT = Path(__file__).resolve().parents[1]
DIGEST = "641ba891ca4cfb4589e932b174b73569d2d78ead3d5e750f3f9d5eb6d416bc19"
REVISION = "2703c2709dcb90bc24c35bfa272b6e6f6a7f3177"


@torch.inference_mode()
def reference(state, checkout, frames, destination, double_fft):
    sys.path.insert(0, str(checkout.resolve()))
    from models.wapper import MPASCNet
    model = MPASCNet(SimpleNamespace(**json.loads((checkout / "config.json").read_text())))
    model.load_state_dict(state, strict=True)
    model.eval()
    torch.manual_seed(42)
    t = torch.arange(frames) / 44100
    audio = torch.stack([0.25 * torch.sin(t * (800 + 8000*t)), 0.08 * torch.cos(3333*t)])
    audio += 0.025 * torch.randn_like(audio)
    audio[0, frames // 2] = -0.74
    peak = audio.abs().max()
    window = torch.hann_window(882)
    dtype = torch.float64 if double_fft else torch.float32
    spec = torch.stft((audio / peak).to(dtype), 882, 441, window=torch.hann_window(882, dtype=dtype),
                      return_complex=True).cfloat()
    mag = (torch.view_as_real(spec).square().sum(-1) + 1e-9).sqrt().pow(0.3)
    phase = torch.atan2(spec.imag + 1e-10, spec.real + 1e-5)
    mag, phase, _ = model(mag, phase)
    out = torch.istft(torch.polar(mag.pow(1/0.3), phase), 882, 441, window=window, length=frames)
    destination.write_bytes(torch.stack([audio, peak * out]).numpy().astype("<f4").tobytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("--reference", type=Path, help="Pinned upstream source checkout")
    parser.add_argument("--double-fft", action="store_true", help="Match native Float64 spectral analysis")
    parser.add_argument("--frames", type=int, default=22050)
    parser.add_argument("--fixture", type=Path, default=ROOT / "Tests/mpascnet-reference.bin")
    args = parser.parse_args()
    if sha256(args.checkpoint) != DIGEST:
        raise ValueError("Unexpected MPASCNet checkpoint SHA-256")
    checkpoint = torch.load(args.checkpoint, map_location="cpu", weights_only=True)
    state = checkpoint.get("generator", checkpoint)
    if len(state) != 181 or not all(torch.isfinite(v).all() for v in state.values()):
        raise ValueError("Invalid MPASCNet weights")
    export(state, ROOT / "Restoration/mpascnet.safetensors", "Xinghour/MPASCNet", DIGEST, REVISION)
    if args.reference:
        reference(state, args.reference, args.frames, args.fixture, args.double_fft)

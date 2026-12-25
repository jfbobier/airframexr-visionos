"""Offline HEVC still-frame check. No source images or bitstreams are exported."""
from pathlib import Path
import subprocess as sp
import sys
import tempfile

import numpy as np

if len(sys.argv) != 3:
    raise SystemExit("Usage: python -B probe.py PATH_TO_AIRFRAMEXR PATH_TO_COMPILED_SWIFT_CHECKER")
here = Path(__file__).resolve().parent
host = Path(sys.argv[1]).resolve()
checker = Path(sys.argv[2]).resolve()
sys.path.insert(0, str(host / "harness"))
from lib_artifacts import qp_map_expected

w, h = 2560, 1120
cfg = dict(eye_resolution_width=w, eye_resolution_height=h,
           foveation_center_size_x=0.603, foveation_center_size_y=0.522,
           foveation_center_shift_x=0.533, foveation_center_shift_y=-0.123)
cols, rows, values = qp_map_expected(cfg, w*2, h, False, -3, 6, 0.25)
blocks = np.array(values, dtype=np.float32).reshape(rows, cols)[:, :w//32]
assert blocks.min() == -3 and blocks.max() == 6
ff = ["ffmpeg", "-loglevel", "error", "-nostdin"]

def decoded(encode, offsets, frame, crf):
    data = sp.check_output([encode, offsets, str(crf)], input=frame)
    yuv = sp.check_output(ff + ["-f", "hevc", "-i", "-", "-pix_fmt", "yuv420p10le",
                                "-frames:v", "1", "-f", "rawvideo", "-"], input=data)
    return np.frombuffer(yuv, dtype="<u2", count=w*h).reshape(h, w)

with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    encode = d / "encode"
    sp.run(["clang++", "-O2", "-std=c++17", here / "encode.cpp", "-lx265", "-o", encode], check=True)
    offsets, flat = d / "offsets", d / "flat"
    blocks.repeat(2, 0).repeat(2, 1).tofile(offsets)
    np.zeros((h//16, w//16), dtype=np.float32).tofile(flat)
    for scene in ("1_panel", "4_game_a", "5_game_b"):
        src = host / "marketing/video/quest_review/screenshots" / (scene + ".png")
        raw = sp.check_output(ff + ["-i", src, "-vf", "crop=2560:1280:0:80",
                                    "-pix_fmt", "yuv420p10le", "-frames:v", "1", "-f", "rawvideo", "-"])
        assert len(raw) == w * 1280 * 3
        ref = d / "ref"
        ref.write_bytes(raw[:w*1280*2])
        for scaling in ("area", "lanczos"):
            frame = sp.check_output(ff + ["-f", "rawvideo", "-pixel_format", "yuv420p10le", "-video_size",
                "2560x1280", "-i", "-", "-vf", f"scale={w}:{h}:flags={scaling}", "-pix_fmt", "yuv420p10le",
                "-f", "rawvideo", "-"], input=raw)
            for crf in (18, 26, 34):
                y = decoded(encode, offsets, frame, crf)
                if crf == 26 and scaling == "area":
                    src_y = np.frombuffer(frame, dtype="<u2", count=w*h).reshape(h, w).astype(np.float64)
                    base = decoded(encode, flat, frame, crf)
                    assert (y != base).any()
                    region = blocks.repeat(32, 0).repeat(32, 1)
                    def delta(q):
                        a = np.mean((src_y[region == q] - base[region == q])**2)
                        b = np.mean((src_y[region == q] - y[region == q])**2)
                        return 10 * np.log10(a/b)
                    print(f"  Map control vs flat at CRF 26, center {delta(-3):+.3f} edge {delta(6):+.3f} dB", flush=True)
                y.tofile(d / "decoded")
                print(f"{scene} {scaling} CRF {crf}", end="  ", flush=True)
                sp.run([checker, "--luma", ref, d / "decoded"], check=True)

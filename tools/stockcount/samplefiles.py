"""Readers for the files the phone saves with a test stack (Documents/Stock/Samples/<sample>/).

    sample.json            the person's counts, the check, the final count (StockSample)
    photo/ and sweep/      one folder per reading:
        face.bin           the straightened face at full precision (format below)
        result.json        the counter's own result on it, before any check
        result-auto.json   the same face counted with Auto thickness (when a thickness was chosen)
        photo.heic, depth.bin            photo readings (replay.py redoes the whole photo)
        snapshot.heic, sweep.json, frames.jsonl, frames/   sweep readings

face.bin (ios/Sources/StockCount/Core/StockSample.swift, StockFaceFile):
    b"SCF1", int32 LE width, height, channels; float32 LE sY mm, sX mm   (24 bytes)
    channels planes of width*height uint16 LE, row major: luma*65534, Cb and Cr as (v+0.5)*65534;
    65535 means no data
    height bytes: 1 on the stack face (LiDAR), 0 off it, 255 unknown

    python samplefiles.py --check DIR    # CI: read what the Swift test wrote, compare, count again
"""
from __future__ import annotations

import argparse
import json
import math
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent


@dataclass
class Face:
    luma: np.ndarray                 # float64, NaN where there is no data
    cb: np.ndarray | None
    cr: np.ndarray | None
    on_face: np.ndarray | None       # bool per row, None when the LiDAR said nothing
    s_y: float                       # mm per row
    s_x: float                       # mm per column


def read_face_bin(path: Path) -> Face:
    raw = Path(path).read_bytes()
    if raw[:4] != b"SCF1" or len(raw) < 24:
        raise ValueError(f"{path}: not a face.bin file")
    w, h, channels = struct.unpack("<iii", raw[4:16])
    s_y, s_x = struct.unpack("<ff", raw[16:24])
    n = w * h
    if channels not in (1, 3) or len(raw) != 24 + channels * n * 2 + h:
        raise ValueError(f"{path}: size {len(raw)} does not match {w}x{h}x{channels}")

    def plane(k: int, offset: float) -> np.ndarray:
        q = np.frombuffer(raw[24 + k * n * 2:24 + (k + 1) * n * 2], dtype="<u2").reshape(h, w)
        out = q.astype(np.float64) / 65534.0 - offset
        out[q == 65535] = np.nan
        return out

    flags = np.frombuffer(raw[24 + channels * n * 2:], dtype=np.uint8)
    on_face = None if np.all(flags == 255) else flags == 1
    return Face(luma=plane(0, 0.0), cb=plane(1, 0.5) if channels == 3 else None,
                cr=plane(2, 0.5) if channels == 3 else None, on_face=on_face, s_y=float(s_y), s_x=float(s_x))


def read_depth_bin(path: Path) -> tuple[np.ndarray, np.ndarray | None]:
    """depth.bin and frames/NNNN.depth: int32 LE width, height; float32 depths (m); uint8 confidences."""
    raw = Path(path).read_bytes()
    w, h = struct.unpack("<ii", raw[:8])
    n = w * h
    depth = np.frombuffer(raw[8:8 + 4 * n], dtype="<f4").reshape(h, w).astype(np.float64)
    conf = None
    if len(raw) >= 8 + 5 * n:
        conf = np.frombuffer(raw[8 + 4 * n:8 + 5 * n], dtype=np.uint8).reshape(h, w)
    return depth, conf


def num(v) -> float:
    """A number from the phone's JSON, where non-finite values are written as strings."""
    if isinstance(v, str):
        return {"nan": math.nan, "inf": math.inf, "-inf": -math.inf}.get(v, math.nan)
    return math.nan if v is None else float(v)


def read_json(path: Path) -> dict:
    return json.loads(Path(path).read_text(encoding="utf-8"))


def read_frames(reading_dir: Path) -> list[dict]:
    """frames.jsonl of a sweep reading, one dict per kept frame (pose is column-major 4x4)."""
    p = Path(reading_dir) / "frames.jsonl"
    if not p.exists():
        return []
    return [json.loads(line) for line in p.read_text(encoding="utf-8").splitlines() if line.strip()]


def sample_folders(root: Path) -> list[Path]:
    root = Path(root)
    if (root / "sample.json").exists():
        return [root]
    return sorted(p.parent for p in root.rglob("sample.json") if not p.parent.name.startswith("."))


# ---------------------------------------------------------------------------------------------
# CI check: the Swift test wrote these files; read them back and count again in Python.

def check(dir_: Path) -> int:
    sys.path.insert(0, str(HERE))
    import stackcount as sc

    dir_ = Path(dir_)
    expect = read_json(dir_ / "expect.json")
    problems: list[str] = []
    face = read_face_bin(dir_ / "photo" / "face.bin")
    if face.luma.shape != (expect["height"], expect["width"]):
        problems.append(f"face size {face.luma.shape}, expected {(expect['height'], expect['width'])}")
    if abs(face.s_y - expect["s_y"]) > 1e-6 or abs(face.s_x - expect["s_x"]) > 1e-6:
        problems.append(f"scale {face.s_y} {face.s_x}")
    tol = 0.6 / 65534
    for p in expect["probes"]:
        x, y = p["x"], p["y"]
        got = face.luma[y, x]
        if p["luma"] == "nan":
            if not math.isnan(got):
                problems.append(f"luma ({x},{y}) should be empty, got {got}")
        elif abs(got - p["luma"]) > tol:
            problems.append(f"luma ({x},{y}) {got} vs {p['luma']}")
        if face.cb is None or abs(face.cb[y, x] - p["cb"]) > tol or abs(face.cr[y, x] - p["cr"]) > tol:
            problems.append(f"chroma ({x},{y})")
    if face.on_face is None or int(face.on_face.sum()) != expect["on_face_rows"]:
        problems.append("on-face rows")

    result = read_json(dir_ / "photo" / "result.json")
    if result["count"]["count"] != expect["count"] or len(result["count"]["slots"]) != expect["slots"]:
        problems.append("result.json count or slots")
    if not math.isnan(num(result["geometry"]["tilt_deg"])):
        problems.append("a non-finite number did not come through as nan")

    sample = read_json(dir_ / "sample.json")
    chk = sample.get("check") or {}
    if len(chk.get("slotSheets", [])) != expect["slots"] or chk.get("checkedCount") != expect["checked"]:
        problems.append("sample.json check record")
    if sample.get("finalCount") != expect["checked"] or sample.get("status") != "confirmed":
        problems.append(f"sample.json final {sample.get('finalCount')} {sample.get('status')}")

    f = sc.analyze_face(face.luma, face.s_y, face.s_x, "glass", None, None, valid=face.on_face,
                        chroma=(face.cb, face.cr))
    if f.count != expect["count"]:
        problems.append(f"Python counts {f.count} on the decoded face, Swift counted {expect['count']}")

    if problems:
        print("sample files: FAILED")
        for p in problems:
            print("  " + p)
        return 1
    print(f"sample files: read back fine (count {f.count} in both, checked {expect['checked']})")
    return 0


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", metavar="DIR", help="read back the files the Swift test wrote")
    a = ap.parse_args()
    if a.check:
        sys.exit(check(Path(a.check)))
    ap.print_help()


if __name__ == "__main__":
    main()

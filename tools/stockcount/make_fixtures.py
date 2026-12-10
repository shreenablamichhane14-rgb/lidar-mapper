"""Write synthetic test stacks plus the Python counter's answers, for the Swift parity test.

  python tools/stockcount/make_fixtures.py OUT_DIR [--faces 24] [--cameras 6]

Each case is NAME.json (sizes, scales, truth, Python result) and NAME.bin (little-endian uint16
planes: luma, cb, cr, then for camera cases the depth as float32). Values are stored as
round(x * 50000 + 5000), so -0.1..1.21 survives at 2e-5 resolution. CI runs this, then
`tools/stockcount/swift/main.swift` reads the same files and must agree with the counts.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stackcount as sc  # noqa: E402
import synth  # noqa: E402

THICK = {"plywood": [4, 6, 9, 12, 18, 25], "glass": [3, 4, 5, 6, 8, 10, 12], "mirror": [3, 4, 5, 6]}
MATERIALS = ["plywood", "glass", "mirror"]


def q16(x: np.ndarray) -> bytes:
    v = np.clip(np.round(np.nan_to_num(x, nan=0.0) * 50000 + 5000), 0, 65535).astype("<u2")
    return v.tobytes()


def dq16(b: np.ndarray) -> np.ndarray:
    return (b.astype(np.float64) - 5000) / 50000


def face_case(i: int, out: Path) -> dict:
    rng = np.random.default_rng(7000 + i)
    material = MATERIALS[i % 3]
    t = float(rng.choice(THICK[material]))
    n = int(rng.integers(5, max(6, int(min(60, 500 / t)))))
    face = synth.make_stack(material, n, t, rng, width=float(rng.uniform(150, 260)))
    # Half of the cases come with the rows the LiDAR would put on the stack, and most of those
    # lie at a small angle in their lower part: this is what the fill and the line count are
    # for. Drawn from a stream of their own, so the other cases stay what they were.
    with_rows = i % 4 >= 2
    r2 = np.random.default_rng(17000 + i)
    if with_rows and i % 8 != 6 and face.count >= 8:
        j = int(face.count * r2.uniform(0.3, 0.7))
        face.slant = (float(face.starts[j]), float(r2.choice([-1, 1]) * r2.uniform(0.015, 0.045)))
    s = float(rng.uniform(0.2, 0.45))
    img, cb, cr = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s, color=True)
    known = t if i % 2 == 0 else None
    # The Swift side reads quantised planes: count those too, so both see the same pixels.
    raw = q16(img) + q16(cb) + q16(cr)
    h, w = img.shape
    planes = np.frombuffer(raw, dtype="<u2").reshape(3, h, w)
    img_q, cb_q, cr_q = (dq16(p) for p in planes)
    rows = valid = span = None
    if with_rows:
        a, b = int(face.top / s), min(h, int(math.ceil(face.bottom / s)))
        d = int(round(15.0 / s))
        rows = np.zeros(h, dtype=bool)
        rows[a:b] = True
        valid = np.zeros(h, dtype=bool)
        valid[max(0, a - d):min(h, b + d)] = True
        span = [a, b]
    res = sc.analyze_face(img_q, s, 2 * s, material, known_t=known, chroma=(cb_q, cr_q), valid=valid, stack_rows=rows)
    name = f"face_{i:03d}"
    (out / f"{name}.bin").write_bytes(raw)
    meta = dict(kind="face", name=name, material=material, known_t=known, s_y=s, s_x=2 * s, width=w, height=h,
                truth=n, py_count=res.count, py_pitch_px=res.pitch_px, py_thickness_mm=res.thickness_mm,
                py_confidence=res.confidence, py_bundles=res.bundle_counts, stack_span=span,
                slant=face.slant is not None, py_filled=res.filled, py_by_lines=res.by_lines, py_lines=res.line_counts)
    (out / f"{name}.json").write_text(json.dumps(meta, indent=1))
    return meta


def camera_case(i: int, out: Path) -> dict:
    rng = np.random.default_rng(8000 + i)
    material = MATERIALS[i % 3]
    t = float(rng.choice(THICK[material]))
    n = int(rng.integers(5, max(6, int(min(50, 400 / t)))))
    face = synth.make_stack(material, n, t, rng, width=float(rng.uniform(250, 400)))
    standing = material != "plywood" and rng.random() < 0.5
    dist = max(float(rng.uniform(0.6, 1.1)), (face.bottom - face.top + 120) / 1000 / 1.2)
    # Half of the cases are a stack as it stands in a shop: a real floor under it, the guide box
    # placed loosely (one end of the stack outside it) and, for plywood, the lower part at a
    # small angle. The LiDAR sees both ends of such a stack, which the flush scenes never give.
    real = i % 4 in (1, 2)
    r2 = np.random.default_rng(18000 + i)
    ground, margins = "flush", (25.0, 25.0)
    if real:
        stack_mm = face.bottom - face.top
        cut, room = -r2.uniform(0.0, 0.3) * stack_mm, r2.uniform(0.1, 0.8) * stack_mm
        ground, margins = "floor", ((cut, room) if r2.random() < 0.5 else (room, cut))
        if material == "plywood" and face.count >= 8:
            j = int(face.count * r2.uniform(0.3, 0.7))
            face.slant = (float(face.starts[j]), float(r2.choice([-1, 1]) * r2.uniform(0.015, 0.045)))
    shot = synth.render_camera(face, rng, distance_m=dist, yaw_deg=float(rng.uniform(-20, 20)),
                               pitch_deg=float(rng.uniform(-15, 15)), roll_deg=float(rng.uniform(-6, 6)),
                               standing=standing, bad_depth=0.1 if material != "plywood" else 0.03,
                               ground=ground, box_margins=margins)
    known = t if i % 2 == 0 else None
    raw = q16(shot.gray) + q16(shot.cb) + q16(shot.cr)
    h, w = shot.gray.shape
    planes = np.frombuffer(raw, dtype="<u2").reshape(3, h, w)
    g_q, cb_q, cr_q = (dq16(p) for p in planes)
    depth = shot.depth.astype("<f4")
    res = sc.analyze_shot(g_q, shot.K, depth.astype(np.float64), shot.K_depth, shot.roi, material,
                          known_t=known, conf=shot.confidence, chroma=(cb_q, cr_q))
    name = f"camera_{i:03d}"
    (out / f"{name}.bin").write_bytes(raw + depth.tobytes() + shot.confidence.astype(np.uint8).tobytes())
    K, Kd = shot.K, shot.K_depth
    meta = dict(kind="camera", name=name, material=material, known_t=known, width=w, height=h,
                depth_width=int(depth.shape[1]), depth_height=int(depth.shape[0]),
                K=[K[0, 0], K[1, 1], K[0, 2], K[1, 2]], K_depth=[Kd[0, 0], Kd[1, 1], Kd[0, 2], Kd[1, 2]],
                roi=[float(v) for v in shot.roi], truth=n, standing=bool(standing), distance=dist,
                py_count=res.face.count, py_pitch_px=res.face.pitch_px, py_thickness_mm=res.face.thickness_mm,
                py_confidence=res.face.confidence, py_s_y=res.rect.s_y, py_rows=int(res.rect.face.shape[0]),
                py_cols=int(res.rect.face.shape[1]), py_plane_inliers=res.plane.inliers, py_edge_score=res.edge_coherence,
                ground=ground, box_margins=[float(v) for v in margins], slant=face.slant is not None,
                py_filled=res.face.filled, py_by_lines=res.face.by_lines, py_lines=res.face.line_counts,
                py_closed=None if res.span is None else [bool(res.span.closed_start), bool(res.span.closed_end)])
    (out / f"{name}.json").write_text(json.dumps(meta, indent=1))
    return meta


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--faces", type=int, default=24)
    ap.add_argument("--cameras", type=int, default=6)
    a = ap.parse_args()
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    for i in range(a.faces):
        m = face_case(i, out)
        print(f"{m['name']} {m['material']:8s} truth {m['truth']:3d} python {m['py_count']:3d} {m['py_confidence']:6s}"
              f"{' rows' if m['stack_span'] else ''}{' slant' if m['slant'] else ''}"
              f"{' filled ' + str(m['py_filled']) if m['py_filled'] else ''}{' by lines' if m['py_by_lines'] else ''}")
    for i in range(a.cameras):
        m = camera_case(i, out)
        print(f"{m['name']} {m['material']:8s} truth {m['truth']:3d} python {m['py_count']:3d} {m['py_confidence']:6s} rows {m['py_rows']}"
              f" {m['ground']}{' slant' if m['slant'] else ''} ends seen {m['py_closed']}"
              f"{' filled ' + str(m['py_filled']) if m['py_filled'] else ''}{' by lines' if m['py_by_lines'] else ''}")
    # The close-up sweep's row rules: cases with Python's answers (not a .json file: the Swift
    # test reads every .json here as a face or camera case).
    import sweeprows
    print(f"sweep rows: {sweeprows.write_fixtures(str(out / 'sweeprows.txt'))} cases")

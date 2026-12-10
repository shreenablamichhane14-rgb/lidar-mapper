"""Prototype of the on-device self-test faces (StockSelfTest.swift draws the same stacks)."""
import math, sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc

def face(kind, sheets, pitch, width=160, top=60, bottom=60, seed=1):
    rng = np.random.default_rng(seed)
    rows = int(top + sheets * pitch + bottom)
    img = np.zeros((rows, width), dtype=float)
    y = np.arange(rows)[:, None] + 0.5
    x = np.arange(width)[None, :] + 0.5
    base = {"plywood": 0.62, "glass": 0.55, "mirror": 0.45}[kind]
    img[:] = base
    rel = (y - top) / pitch
    k = np.floor(rel)
    frac = rel - k
    inside = (y >= top) & (y < top + sheets * pitch)
    if kind == "plywood":
        ply = 0.05 * np.cos(2 * math.pi * frac * 5)
        img = np.where(inside, base + ply, img)
    seam = np.exp(-0.5 * ((np.minimum(frac, 1 - frac) * pitch) / 0.8) ** 2)
    depth = {"plywood": 0.25, "glass": 0.18, "mirror": 0.22}[kind]
    img = np.where(inside, img - depth * seam, img)
    # boundaries at the top and bottom of the stack too
    img = np.where(y < top, 0.80, img)
    img = np.where(y >= top + sheets * pitch, 0.30 + 0.04 * np.cos(2 * math.pi * y / 37.0), img)
    img = img + rng.normal(0, 0.012, img.shape)
    return img

if __name__ == "__main__":
    ok = True
    for kind, n, pitch, known in [("plywood", 24, 14.0, True), ("glass", 30, 9.0, True), ("mirror", 18, 10.0, False), ("plywood", 40, 12.0, False)]:
        f = face(kind, n, pitch)
        s_y = 0.4
        r = sc.analyze_face(f, s_y, 1.0, kind, known_t=pitch * s_y if known else None)
        print(kind, n, pitch, known, '->', r.count, r.confidence, round(r.thickness_mm, 2), r.snapped_mm)
        ok &= r.count == n
    # A short stack in a tall picture with the LiDAR face marked (StockSelfTest 2b).
    f = face("glass", 14, 9.0, width=120, top=40, bottom=30, seed=7)
    valid = np.array([40 <= r < 40 + 126 for r in range(f.shape[0])])
    r = sc.analyze_face(f, 5 / 9, 0.5, "glass", valid=valid, pitch_rows=valid)
    print("glass 14 short stack, tall picture ->", r.count, r.confidence, round(r.thickness_mm, 2))
    ok &= r.count == 14 and abs(r.thickness_mm - 5) <= 0.3
    print('ALL OK' if ok else 'FAIL')

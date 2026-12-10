"""Fit the slot model (logistic weights) on labelled synthetic slots. The features come from the
same two-pass procedure the counter runs (fuse_slots), so the fit matches inference.

  python tools/stockcount/fit_llr.py --n 150 --jobs 8
"""
import argparse
import sys
from concurrent.futures import ProcessPoolExecutor

import numpy as np

sys.path.insert(0, '.')
import stackcount as sc  # noqa: E402
import synth  # noqa: E402

THICK = {"plywood": [4, 6, 9, 12, 18, 25], "glass": [3, 4, 5, 6, 8, 10, 12], "mirror": [3, 4, 5, 6]}


def case(seed):
    rng = np.random.default_rng(90000 + seed)
    material = ["plywood", "glass", "mirror"][seed % 3]
    t = float(rng.choice(THICK[material]))
    n = int(rng.integers(5, max(6, int(min(80, 700 / t)))))
    face = synth.make_stack(material, n, t, rng)
    s = float(rng.uniform(0.17, 0.45))
    img, cb, cr = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s, color=True)
    h, w = img.shape
    k = int(np.clip(round(w * 2 * s / sc.STRIP_MM), sc.MIN_STRIPS, sc.MAX_STRIPS))
    cols = [(int(i * w / k), int((i + 1) * w / k)) for i in range(k)]
    profiles = [sc.robust_profile(img[:, a:b]) for a, b in cols]
    chroma = [(sc.robust_profile(cb[:, a:b]), sc.robust_profile(cr[:, a:b])) for a, b in cols]
    pitch = float(np.mean(face.thicknesses)) / s
    fz = sc.fuse_slots(profiles, pitch, None, chroma)
    if fz is None:
        return []
    out = []
    for (a, b), f, off in zip(cols, fz.feats, fz.offsets):
        X = sc.feature_matrix(f, fz.size_ratio)
        xc = (a + b) / 2 * 2 * s
        warp = face.warp_amp * np.sin(2 * np.pi * xc / face.warp_len + face.warp_phase) + face.tilt * (xc - face.width / 2)
        for i in range(len(fz.beats) - 1):
            yc = ((fz.beats[i] + fz.beats[i + 1]) / 2 - off) * s - warp
            j = np.searchsorted(face.starts, yc, side="right") - 1
            in_sheet = 0 <= j < face.count and yc < face.starts[j] + face.thicknesses[j]
            in_sp = any(y0 <= yc < y1 for y0, y1, _ in face.spacers)
            out.append((list(X[i]), int(in_sheet and not in_sp), material))
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=150)
    ap.add_argument("--jobs", type=int, default=8)
    a = ap.parse_args()
    with ProcessPoolExecutor(a.jobs) as ex:
        rows = [r for part in ex.map(case, range(a.n)) for r in part]
    X = np.array([r[0] for r in rows])
    y = np.array([r[1] for r in rows])
    from sklearn.linear_model import LogisticRegression
    m = LogisticRegression(C=10.0, max_iter=4000).fit(X, y)
    prior = np.log(y.mean() / (1 - y.mean()))
    print("slots", len(y), "sheet share", round(y.mean(), 3), "prior logit", round(prior, 3))
    w = [round(float(m.intercept_[0] - prior), 3)] + [round(float(c), 3) for c in m.coef_[0]]
    print("LLR_W = (" + ", ".join(str(v) for v in w) + ")")
    p = m.predict_proba(X)[:, 1]
    print("accuracy at 0.5:", round(float(((p > 0.5) == y).mean()), 4))
    for mat in ["plywood", "glass", "mirror"]:
        idx = np.array([r[2] == mat for r in rows])
        print(" ", mat, "accuracy", round(float(((p[idx] > 0.5) == y[idx]).mean()), 4))

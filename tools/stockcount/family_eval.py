"""Edge-direction experiment on evaluate.py camera cases: score orientation families over a
+-FAMILY_DEG window, then count along the top family and along its strongest rival (at least
20 degrees away) and record what the counter says about each.

    python family_eval.py <first_seed> <n_seeds> <jobs> > out.jsonl
"""
import json
import math
import sys
from concurrent.futures import ProcessPoolExecutor

import numpy as np

sys.path.insert(0, '.')
import stackcount as sc  # noqa: E402
from diag_edges import build, true_across_deg  # noqa: E402

FAMILY_DEG = 4


def histogram(sub):
    g = sc.blur2d(sub, 1.0)
    gx = (g[:-2, 2:] + 2 * g[1:-1, 2:] + g[2:, 2:]) - (g[:-2, :-2] + 2 * g[1:-1, :-2] + g[2:, :-2])
    gy = (g[2:, :-2] + 2 * g[2:, 1:-1] + g[2:, 2:]) - (g[:-2, :-2] + 2 * g[:-2, 1:-1] + g[:-2, 2:])
    mag2 = (gx * gx + gy * gy).ravel()
    cap = float(np.percentile(mag2, 90)) + 1e-12
    wgt = np.minimum(mag2, cap)
    phi = np.mod(np.arctan2(gy, gx).ravel(), math.pi)
    bins = np.floor(np.degrees(phi)).astype(int) % 180
    return np.bincount(bins, weights=wgt, minlength=180)


def families(sub, w=FAMILY_DEG):
    hist = histogram(sub)
    win = sum(np.roll(hist, j) for j in range(-w, w + 1))
    peaks = [i for i in range(180) if win[i] >= win[i - 1] and win[i] > win[(i + 1) % 180]]
    peaks.sort(key=lambda i: -win[i])
    tot = float(hist.sum()) + 1e-12
    return [(i + 0.5, float(win[i]) / tot * 180 / (2 * w + 1)) for i in peaks]


def refine(sub, deg, lo, half_deg=sc.EDGE_REFINE_DEG):
    fine = min(math.radians(sc.EDGE_FINE_STEP_DEG), 0.3 * lo / max(sub.shape))
    c = math.radians(deg)
    half = math.radians(half_deg)
    best, best_e = c, -1.0
    for t in c + np.arange(-half, half + 1e-12, fine):
        en = sc.line_energy(sub, float(t))
        if en > best_e:
            best, best_e = float(t), en
    return best


def err(a, b):
    d = abs(a - b) % 180
    return min(d, 180 - d)


def one(args):
    seed, material, known = args
    shot, face, t, n, standing = build(seed, material)
    truth = true_across_deg(shot, face)
    spec = sc.MATERIALS.get(material, sc.MATERIALS["other"])
    # the same scale guess as analyze_shot
    if shot.depth is not None:
        sx = shot.K_depth[0, 0] / shot.K[0, 0]
        sy = shot.K_depth[1, 1] / shot.K[1, 1]
        roi = shot.roi
        plane = sc.plane_from_depth(shot.depth, shot.K_depth, (roi[0] * sx, roi[1] * sy, roi[2] * sx, roi[3] * sy), shot.confidence)
    else:
        plane = sc.PlaneFit(np.array([0, 0, -1.0]), 1.0, 0.0, 0.0, False)
    c = np.array([(shot.roi[0] + shot.roi[2]) / 2, (shot.roi[1] + shot.roi[3]) / 2])
    dist = float(np.linalg.norm(sc._ray_plane(shot.K, c, plane)))
    native = dist / shot.K[0, 0] * 1000
    t_lo, t_hi = (0.8 * t, 1.1 * t) if known else (spec["t_min"], spec["t_max"])
    lag = (0.8 * t_lo / native, 1.25 * t_hi / native)
    sub, lo, hi = sc.edge_search_image(shot.gray, shot.roi, lag)
    fams = families(sub)
    top = fams[0]
    rival = next((f for f in fams[1:] if err(f[0], top[0]) >= 20), None)
    out = dict(seed=seed, material=material, known=known, n=n, t=t, standing=standing, truth=truth,
               fams=[(round(a, 1), round(s_, 3)) for a, s_ in fams[:5]])
    base = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material,
                           known_t=t if known else None, conf=shot.confidence, chroma=(shot.cb, shot.cr))
    out["base"] = dict(count=base.face.count, conf=base.face.confidence)
    res = []
    for f in [top, rival]:
        if f is None:
            res.append(None)
            continue
        th = refine(sub, f[0], lo)
        d = np.array([-math.sin(th), math.cos(th)])
        r = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material,
                            known_t=t if known else None, conf=shot.confidence, chroma=(shot.cb, shot.cr), edge_dir=d)
        fr = r.face
        q = fr.candidates[0][1] if fr.candidates else 0.0
        res.append(dict(deg=round(math.degrees(th) % 180, 2), angle_err=round(err(math.degrees(th), truth), 2),
                        strength=round(f[1], 3), count=fr.count, conf=fr.confidence, q=round(float(q), 4),
                        per=round(float(fr.periodicity), 4), agree=round(float(fr.agreement), 3),
                        pitch_mm=round(float(fr.thickness_mm), 3), height=round(float(fr.height_mm), 1)))
    out["top"], out["rival"] = res
    return out


if __name__ == "__main__":
    first, n_seeds, jobs = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    cases = [(first + i * 3 + j, m, k) for i in range(n_seeds) for j, m in enumerate(["plywood", "glass", "mirror"])
             for k in (True, False)]
    with ProcessPoolExecutor(jobs) as ex:
        for row in ex.map(one, cases, chunksize=1):
            print(json.dumps(row), flush=True)

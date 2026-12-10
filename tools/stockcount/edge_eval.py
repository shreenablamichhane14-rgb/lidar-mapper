"""Per-case features for choosing the edge-direction rule (camera cases of evaluate.py).
Writes one JSON line per case: the true across-edge angle in the image and, for each
orientation-histogram peak, its strength and the best angle and score of three measures
inside its refine window.   python edge_eval.py <first_seed> <n> <jobs> > out.jsonl"""
import json
import math
import sys
from multiprocessing import Pool
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth
from evaluate import THICK
from diag_edges import build, peaks_with_strength, cle


def periodicity(sub, theta, lo, hi):
    prof = sc.projection_profile(sub, theta)
    if len(prof) < 16:
        return 0.0, 0.0
    e = sc.evidence(prof)
    top = min(hi, len(e) / 3)
    if top <= lo:
        return 0.0, 0.0
    acf = sc.autocorr(e, int(math.ceil(top)) + 2)
    c = sc.pitch_candidates(acf, lo, top, len(e))
    return (max(0.0, c[0][1]), float(c[0][0])) if c else (0.0, 0.0)


def case(args):
    seed, material = args
    shot, face, t, n, standing = build(seed, material)
    K, Kd = shot.K, shot.K_depth
    roi = shot.roi
    sx, sy = Kd[0, 0] / K[0, 0], Kd[1, 1] / K[1, 1]
    plane = sc.plane_from_depth(shot.depth, Kd, (roi[0] * sx, roi[1] * sy, roi[2] * sx, roi[3] * sy), shot.confidence)
    c = np.array([(roi[0] + roi[2]) / 2, (roi[1] + roi[3]) / 2])
    dist = float(np.linalg.norm(sc._ray_plane(K, c, plane)))
    native = dist / K[0, 0] * 1000
    spec = sc.MATERIALS.get(material, sc.MATERIALS["other"])
    # truth: image direction of the edges at the stack centre, plus 90 degrees
    cc = np.array([face.width / 2, (face.top + face.bottom) / 2, 0]) / 1000.0
    p0 = shot.R @ cc + shot.origin
    p1 = shot.R @ (cc + np.array([0.002, 0, 0])) + shot.origin
    q0 = K @ (p0 / p0[2]); q1 = K @ (p1 / p1[2])
    edge_deg = math.degrees(math.atan2(q1[1] - q0[1], q1[0] - q0[0]))
    truth = (edge_deg + 90) % 180
    lags = {}
    for known in (True, False):
        t_lo, t_hi = (0.8 * t, 1.1 * t) if known else (spec["t_min"], spec["t_max"])
        lags[known] = (0.8 * t_lo / native, 1.25 * t_hi / native)
    subs = {k: sc.edge_search_image(shot.gray, roi, lags[k]) for k in (True, False)}
    sub = subs[False][0]
    out = dict(seed=seed, material=material, n=n, t=t, standing=bool(standing), truth=truth, shape=list(sub.shape),
               native=native, peaks=[])
    out["lag_known"] = list(subs[True][1:])
    out["lag_unknown"] = list(subs[False][1:])
    for deg, strength in peaks_with_strength(sub):
        pk = dict(deg=deg, strength=strength)
        for known in (True, False):
            sub_k, lo, hi = subs[known]
            fine = min(math.radians(sc.EDGE_FINE_STEP_DEG), 0.3 * lo / max(sub.shape))
            half = math.radians(sc.EDGE_REFINE_DEG)
            best = (-1.0, 0.0, 0.0)
            for th in math.radians(deg) + np.arange(-half, half + 1e-12, fine):
                s, lag = periodicity(sub_k, float(th), lo, hi)
                if s > best[0]:
                    best = (s, math.degrees(th), lag)
            pk["per_known" if known else "per_unknown"] = best
        fine = min(math.radians(sc.EDGE_FINE_STEP_DEG), 0.3 * out["lag_unknown"][0] / max(sub.shape))
        bc = max((sc.line_energy(sub, float(th)), math.degrees(th)) for th in math.radians(deg) + np.arange(-math.radians(2.5), math.radians(2.5) + 1e-12, fine))
        pk["cle"] = bc
        out["peaks"].append(pk)
    return out


if __name__ == "__main__":
    first, n, jobs = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
    work = [(s, m) for s in range(first, first + n) for m in ("plywood", "glass", "mirror")]
    with Pool(jobs) as p:
        for r in p.imap_unordered(case, work):
            print(json.dumps(r), flush=True)

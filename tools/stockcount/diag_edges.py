"""Edge-direction diagnosis for evaluate.py camera cases: true edge angle in the image, the
orientation-histogram peaks with their strengths, and two scores per candidate window
(periodicity, coherent line energy).  python diag_edges.py <seed> <material> [...]"""
import math
import sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth
from evaluate import THICK


def build(seed, material):
    rng = np.random.default_rng(seed)
    t = float(rng.choice(THICK[material]))
    n_max = int(min(70, 600 / t))
    n = int(rng.integers(5, max(6, n_max)))
    face = synth.make_stack(material, n, t, rng, width=float(rng.uniform(250, 420)))
    standing = material != "plywood" and rng.random() < 0.6
    stack_mm = face.bottom - face.top
    dist = float(rng.uniform(0.6, 1.25))
    dist = max(dist, (stack_mm + 120) / 1000 / 1.2)
    shot = synth.render_camera(face, rng, distance_m=dist, yaw_deg=float(rng.uniform(-25, 25)),
                               pitch_deg=float(rng.uniform(-20, 20)), roll_deg=float(rng.uniform(-8, 8)),
                               standing=standing, bad_depth=0.15 if material != "plywood" else 0.03)
    return shot, face, t, n, standing


def true_across_deg(shot, face):
    """Angle (deg, 0..180) of the direction ACROSS the edges at the stack centre, in the image."""
    c = np.array([face.width / 2, (face.top + face.bottom) / 2, 0]) / 1000.0
    p0 = shot.R @ c + shot.origin
    p1 = shot.R @ (c + np.array([0, 0.002, 0])) + shot.origin   # along the stacking axis
    q0 = shot.K @ (p0 / p0[2]); q1 = shot.K @ (p1 / p1[2])
    d = q1[:2] - q0[:2]
    return math.degrees(math.atan2(d[1], d[0])) % 180


def peaks_with_strength(sub):
    g = sc.blur2d(sub, 1.0)
    gx = (g[:-2, 2:] + 2 * g[1:-1, 2:] + g[2:, 2:]) - (g[:-2, :-2] + 2 * g[1:-1, :-2] + g[2:, :-2])
    gy = (g[2:, :-2] + 2 * g[2:, 1:-1] + g[2:, 2:]) - (g[:-2, :-2] + 2 * g[:-2, 1:-1] + g[:-2, 2:])
    mag2 = (gx * gx + gy * gy).ravel()
    cap = float(np.percentile(mag2, 90)) + 1e-12
    wgt = np.minimum(mag2, cap)
    phi = np.mod(np.arctan2(gy, gx).ravel(), math.pi)
    bins = np.floor(np.degrees(phi)).astype(int) % 180
    hist = np.bincount(bins, weights=wgt, minlength=180)
    kern = np.array([1, 2, 3, 2, 1], dtype=float) / 9
    hs = sum(kern[j] * np.roll(hist, 2 - j) for j in range(5))
    peaks = [i for i in range(180) if hs[i] >= hs[i - 1] and hs[i] > hs[(i + 1) % 180]]
    peaks.sort(key=lambda i: -hs[i])
    tot = hs.sum()
    return [(i + 0.5, hs[i] / tot * 180) for i in peaks[:4]]


def cle(sub, theta):
    """Coherent line energy: sum over projection bins of N * (dP)^2."""
    h, w = sub.shape
    c, s_ = math.cos(theta), math.sin(theta)
    ys, xs = np.mgrid[0:h, 0:w]
    proj = ((xs - w / 2) * c + (ys - h / 2) * s_).ravel()
    proj = proj - proj.min()
    b0 = np.floor(proj).astype(int)
    f = proj - b0
    vals = sub.ravel()
    n = int(b0.max()) + 2
    cnt = np.bincount(b0, weights=1 - f, minlength=n) + np.bincount(b0 + 1, weights=f, minlength=n)
    tot = np.bincount(b0, weights=(1 - f) * vals, minlength=n) + np.bincount(b0 + 1, weights=f * vals, minlength=n)
    keep = cnt >= max(8, 0.25 * cnt.max())
    P = np.where(keep, tot / np.maximum(cnt, 1e-9), np.nan)
    dP = np.diff(P)
    N = np.minimum(cnt[:-1], cnt[1:])
    ok = np.isfinite(dP)
    return float(np.sum(N[ok] * dP[ok] ** 2))


if __name__ == "__main__":
    for i in range(1, len(sys.argv), 2):
        seed, material = int(sys.argv[i]), sys.argv[i + 1]
        shot, face, t, n, standing = build(seed, material)
        x0, y0, x1, y1 = [int(round(v)) for v in shot.roi]
        sub = shot.gray[max(0, y0):y1, max(0, x0):x1].astype(float)
        step = max(1, int(round(max(sub.shape) / sc.EDGE_SEARCH_PX)))
        sub = sc.decimate(sub, step)
        truth = true_across_deg(shot, face)
        d, score = sc.edge_direction(shot.gray, shot.roi)
        chosen = (math.degrees(math.atan2(d[1], d[0])) - 90) % 180   # direction across = edge dir - 90
        pk = peaks_with_strength(sub)
        out = []
        for deg, strength in pk:
            best_c = max((cle(sub, math.radians(deg + o)), deg + o) for o in np.arange(-2.5, 2.51, 0.25))
            out.append(f"{deg:6.1f}(str {strength:4.2f}, cle {best_c[0]:8.2f} @ {best_c[1]:6.2f})")
        print(f"{seed} {material:7s} n {n:3d} t {t:4.1f} standing {standing!s:5s} roi {sub.shape} truth {truth:6.1f} chosen {chosen:6.1f} | " + "  ".join(out))

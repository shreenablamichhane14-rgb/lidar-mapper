"""Score the stack counter on synthetic stacks.

  python tools/stockcount/evaluate.py face --n 60          # straight-on faces, quick
  python tools/stockcount/evaluate.py camera --n 40        # full pipeline: camera angle + LiDAR depth
  python tools/stockcount/evaluate.py one plywood 18 30    # one stack, prints details, saves a picture

Prints exact-count accuracy, mean absolute error and thickness accuracy per material.
`--jobs N` spreads the cases over N processes (the render PC has 32 threads).
"""
from __future__ import annotations

import argparse
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import os  # noqa: E402
import stackcount as sc  # noqa: E402
import synth  # noqa: E402

if os.environ.get("SWITCH_COST"):
    sc.SWITCH_COST = float(os.environ["SWITCH_COST"])

# Scene switches for A/B runs: SYNTH_SLANT=1 lays the lower part of every stack at a small angle,
# SYNTH_GROUND=floor puts a real floor under the stack, SYNTH_LOOSE=1 places the guide box the
# way people do (one end of the stack outside it, plenty of room at the other end).
SLANT = os.environ.get("SYNTH_SLANT") == "1"
GROUND = os.environ.get("SYNTH_GROUND", "flush")
LOOSE = os.environ.get("SYNTH_LOOSE") == "1"


def scene(face, seed: int) -> dict:
    """The extra scene choices of one case, drawn apart from the case's own random stream so the
    standard cases stay what they were."""
    r = np.random.default_rng(seed + 7919)
    stack_mm = face.bottom - face.top
    if SLANT and face.count >= 8:
        i = int(face.count * r.uniform(0.3, 0.7))
        face.slant = (float(face.starts[i]), float(r.choice([-1, 1]) * r.uniform(0.015, 0.045)))
    margins = (25.0, 25.0)
    if LOOSE:
        cut, room = -r.uniform(0.0, 0.3) * stack_mm, r.uniform(0.1, 0.8) * stack_mm
        margins = (cut, room) if r.random() < 0.5 else (room, cut)
    return dict(ground=GROUND, box_margins=margins)


THICK = {
    "plywood": [4, 6, 9, 12, 18, 25],
    "glass": [3, 4, 5, 6, 8, 10, 12],
    "mirror": [3, 4, 5, 6],
}


def face_case(args):
    seed, material, known = args
    rng = np.random.default_rng(seed)
    t = float(rng.choice(THICK[material]))
    n_max = int(min(80, 700 / t))
    n = int(rng.integers(5, max(6, n_max)))
    face = synth.make_stack(material, n, t, rng)
    scene(face, seed)
    # pixel size: what a 12 MP photo gives between 0.5 and 1.3 m
    s = float(rng.uniform(0.17, 0.45))
    img, cb, cr = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s, color=True)
    res = sc.analyze_face(img, s, 2 * s, material, known_t=t if known else None, chroma=(cb, cr))
    true_t = float(np.mean(face.thicknesses))
    return dict(seed=seed, material=material, t=t, n=n, est=res.count, conf=res.confidence,
                pitch_mm=res.thickness_mm, true_mm=true_t, snapped=res.snapped_mm, s=s,
                px=true_t / s, reasons=res.reasons)


def camera_case(args):
    seed, material, known = args
    rng = np.random.default_rng(seed)
    t = float(rng.choice(THICK[material]))
    n_max = int(min(70, 600 / t))
    n = int(rng.integers(5, max(6, n_max)))
    face = synth.make_stack(material, n, t, rng, width=float(rng.uniform(250, 420)))
    standing = material != "plywood" and rng.random() < 0.6
    stack_mm = face.bottom - face.top
    dist = float(rng.uniform(0.6, 1.25))
    # keep the stack inside the frame: the long side of a 4:3 frame covers ~1.33 x distance
    dist = max(dist, (stack_mm + 120) / 1000 / 1.2)
    extra = scene(face, seed)
    shot = synth.render_camera(face, rng, distance_m=dist, yaw_deg=float(rng.uniform(-25, 25)),
                               pitch_deg=float(rng.uniform(-20, 20)), roll_deg=float(rng.uniform(-8, 8)),
                               standing=standing, bad_depth=0.15 if material != "plywood" else 0.03, **extra)
    res = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material,
                          known_t=t if known else None, conf=shot.confidence, chroma=(shot.cb, shot.cr))
    true_t = float(np.mean(face.thicknesses))
    return dict(seed=seed, material=material, t=t, n=n, est=res.face.count, conf=res.face.confidence,
                pitch_mm=res.face.thickness_mm, true_mm=true_t, snapped=res.face.snapped_mm,
                s=res.rect.s_y, px=true_t / max(res.rect.s_y, 1e-6), dist=dist, standing=standing,
                plane=res.plane.from_depth, reasons=res.face.reasons,
                lines=getattr(res.face, "line_counts", None), by_lines=getattr(res.face, "by_lines", None),
                fused=getattr(res.face, "fused_count", None), filled=getattr(res.face, "filled", None),
                beyond=getattr(getattr(res, "span", None), "beyond_box", None),
                by_height=getattr(res, "by_height", None))


def report(rows, title):
    print(f"\n== {title}: {len(rows)} cases")
    for material in ["plywood", "glass", "mirror"]:
        rs = [r for r in rows if r["material"] == material]
        if not rs:
            continue
        err = np.array([r["est"] - r["n"] for r in rs])
        exact = float(np.mean(err == 0))
        mae = float(np.mean(np.abs(err)))
        within1 = float(np.mean(np.abs(err) <= 1))
        tk = [r for r in rs if r["snapped"] is not None]
        t_ok = float(np.mean([r["snapped"] is not None and abs(r["snapped"] - r["t"]) < 1e-6 for r in rs])) if rs else 0
        hi = [r for r in rs if r["conf"] == "high"]
        hi_exact = float(np.mean([r["est"] == r["n"] for r in hi])) if hi else float("nan")
        print(f"  {material:8s} exact {exact:5.1%}  within1 {within1:5.1%}  MAE {mae:5.2f}  thickness-ok {t_ok:5.1%}  "
              f"high-conf {len(hi)}/{len(rs)} exact {hi_exact:5.1%}")
    bad = [r for r in rows if r["est"] != r["n"]]
    bad.sort(key=lambda r: -abs(r["est"] - r["n"]))
    for r in bad[:12]:
        extra = f" dist {r.get('dist', 0):.2f} standing {r.get('standing', '')} plane {r.get('plane', '')}" if "dist" in r else ""
        print(f"    seed {r['seed']:5d} {r['material']:7s} t {r['t']:4.1f} n {r['n']:3d} est {r['est']:3d} conf {r['conf']:6s} "
              f"px/sheet {r['px']:5.1f} pitch {r['pitch_mm']:5.2f} true {r['true_mm']:5.2f}{extra}")


def run(kind, n, jobs, known, seed0):
    cases = []
    for i in range(n):
        for j, material in enumerate(["plywood", "glass", "mirror"]):
            cases.append((seed0 + i * 3 + j, material, known))
    fn = face_case if kind == "face" else camera_case
    t0 = time.time()
    if jobs > 1:
        with ProcessPoolExecutor(jobs) as ex:
            rows = list(ex.map(fn, cases, chunksize=2))
    else:
        rows = [fn(c) for c in cases]
    report(rows, f"{kind} known={known} ({time.time() - t0:.0f} s)")
    if os.environ.get("EVAL_DUMP"):
        import json
        with open(os.environ["EVAL_DUMP"], "w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r, default=lambda o: o.item() if hasattr(o, "item") else str(o)) + "\n")
    return rows


def one(material, t, n, seed, camera):
    rng = np.random.default_rng(seed)
    face = synth.make_stack(material, n, t, rng)
    if camera:
        shot = synth.render_camera(face, rng, distance_m=1.0, yaw_deg=15, pitch_deg=-10, roll_deg=4)
        res = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material, conf=shot.confidence)
        fr, img, s = res.face, res.rect.face, res.rect.s_y
        print(f"plane from depth {res.plane.from_depth} inliers {res.plane.inliers:.2f} rms {res.plane.rms_mm:.1f} mm "
              f"dist {res.rect.distance_m:.3f} tilt {res.rect.tilt_deg:.1f} coherence {res.edge_coherence:.2f}")
    else:
        s = 0.3
        img = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=0.6)
        fr = sc.analyze_face(img, s, 0.6, material)
    print("true bundles", [b - a + 1 for a, b in face.bundles])
    print(f"true n {n} t {np.mean(face.thicknesses):.2f}  est {fr.count} pitch {fr.thickness_mm:.2f} mm snapped {fr.snapped_mm} "
          f"conf {fr.confidence} periodicity {fr.periodicity:.2f} agreement {fr.agreement:.2f}")
    print("strip counts", [s_.count for s_ in fr.strips], "bundles", fr.bundle_counts, "candidates", [(round(float(a), 2), round(float(b), 2)) for a, b in fr.candidates])
    for r in fr.reasons:
        print("  -", r)
    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        out = Path(__file__).resolve().parent / "out"
        out.mkdir(exist_ok=True)
        fig, ax = plt.subplots(1, 1, figsize=(4, 10))
        ax.imshow(np.nan_to_num(img, nan=0.0), cmap="gray", aspect="auto")
        for a_, b_ in fr.sheets:
            ax.axhline(a_, color="red", lw=0.4)
            ax.axhline(b_, color="red", lw=0.4)
        path = out / f"one_{material}_{t}_{n}_{seed}{'_cam' if camera else ''}.png"
        fig.savefig(path, dpi=150)
        print("picture", path)
    except Exception as exc:  # pragma: no cover
        print("no picture:", exc)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("kind", choices=["face", "camera", "one"])
    ap.add_argument("rest", nargs="*")
    ap.add_argument("--n", type=int, default=30)
    ap.add_argument("--jobs", type=int, default=1)
    ap.add_argument("--known", action="store_true")
    ap.add_argument("--seed", type=int, default=1000)
    ap.add_argument("--camera", action="store_true")
    a = ap.parse_args()
    if a.kind == "one":
        material, t, n = a.rest[0], float(a.rest[1]), int(a.rest[2])
        one(material, t, n, a.seed, a.camera)
    else:
        run(a.kind, a.n, a.jobs, a.known, a.seed)

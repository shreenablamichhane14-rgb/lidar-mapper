"""Where do the counting errors come from? Compares the counted slots of the fused counter with
the truth on synthetic faces and tallies missed sheets and false sheets by place
(top end, bottom end, inside a bundle, spacer, background).

  python tools/stockcount/diag_errors.py --n 40 --jobs 8 [--known]
"""
import argparse
import collections
import sys
from concurrent.futures import ProcessPoolExecutor

import numpy as np

sys.path.insert(0, '.')
import stackcount as sc  # noqa: E402
import synth  # noqa: E402

THICK = {"plywood": [4, 6, 9, 12, 18, 25], "glass": [3, 4, 5, 6, 8, 10, 12], "mirror": [3, 4, 5, 6]}


def truth_of(face, yc_mm):
    j = np.searchsorted(face.starts, yc_mm, side="right") - 1
    if any(y0 <= yc_mm < y1 for y0, y1, _ in face.spacers):
        return "spacer", -1
    if 0 <= j < face.count and yc_mm < face.starts[j] + face.thicknesses[j]:
        return "sheet", int(j)
    if yc_mm < face.top:
        return "above", -1
    if yc_mm >= face.bottom:
        return "below", -1
    return "gap", int(j)


def case(args):
    seed, known = args
    rng = np.random.default_rng(1000 + seed)
    material = ["plywood", "glass", "mirror"][seed % 3]
    t = float(rng.choice(THICK[material]))
    n = int(rng.integers(5, max(6, int(min(80, 700 / t)))))
    face = synth.make_stack(material, n, t, rng)
    s = float(rng.uniform(0.17, 0.45))
    img, cb, cr = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s, color=True)
    res = sc.analyze_face(img, s, 2 * s, material, known_t=t if known else None, chroma=(cb, cr))
    st = res.strips[0] if res.strips else None
    tally = collections.Counter()
    if st is None or not st.slots:
        tally["no result"] += n
        return material, n, res.count, tally, seed
    xc = face.width / 2
    warp = face.warp_amp * np.sin(2 * np.pi * xc / face.warp_len + face.warp_phase)
    seen = set()
    for sl in st.slots:
        yc = (sl.start + sl.end) / 2 * s - warp
        kind, j = truth_of(face, yc)
        if sl.sheet:
            if kind == "sheet" and j not in seen:
                seen.add(j)
            elif kind == "sheet":
                tally["double"] += 1
            else:
                tally["false " + kind] += 1
    for j in range(face.count):
        if j not in seen:
            place = "top end" if j == 0 else ("bottom end" if j == face.count - 1 else "inside")
            for a, b in face.bundles:
                if j in (a, b) and place == "inside":
                    place = "bundle end"
            tally["missed " + place] += 1
    return material, n, res.count, tally, seed


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=40)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--known", action="store_true")
    a = ap.parse_args()
    with ProcessPoolExecutor(a.jobs) as ex:
        out = list(ex.map(case, [(i, a.known) for i in range(a.n * 3)]))
    for material in ["plywood", "glass", "mirror"]:
        rs = [o for o in out if o[0] == material]
        tot = collections.Counter()
        for o in rs:
            tot.update(o[3])
        exact = np.mean([o[1] == o[2] for o in rs])
        print(f"{material:8s} exact {exact:5.1%}  " + ", ".join(f"{k} {v}" for k, v in tot.most_common()))
        worst = sorted(rs, key=lambda o: -abs(o[1] - o[2]))[:4]
        print("   worst:", [(o[4], o[1], o[2], dict(o[3])) for o in worst])

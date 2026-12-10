"""Per-slot features with truth labels over many synthetic faces (for tuning the slot rules)."""
import sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth

rows = []
for seed in range(int(sys.argv[1]) if len(sys.argv) > 1 else 40):
    rng = np.random.default_rng(5000 + seed)
    material = ["plywood", "glass", "mirror"][seed % 3]
    t = float(rng.choice({"plywood": [4, 6, 9, 12, 18, 25], "glass": [3, 4, 5, 6, 8, 10, 12], "mirror": [3, 4, 5, 6]}[material]))
    n = int(rng.integers(5, max(6, int(min(80, 700 / t)))))
    face = synth.make_stack(material, n, t, rng)
    s = float(rng.uniform(0.17, 0.45))
    img = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s)
    res = sc.analyze_face(img, s, 2 * s, material, known_t=t)
    h, w = img.shape
    for k, (st, (a, b)) in enumerate(zip(res.strips, res.strip_cols)):
        xc = (a + b) / 2 * 2 * s
        warp = face.warp_amp * np.sin(2 * np.pi * xc / face.warp_len + face.warp_phase) + face.tilt * (xc - face.width / 2)
        for sl in st.slots:
            yc = (sl.start + sl.end) / 2 * s - warp
            i = np.searchsorted(face.starts, yc, side="right") - 1
            in_sheet = 0 <= i < face.count and yc < face.starts[i] + face.thicknesses[i]
            in_sp = any(y0 <= yc < y1 for y0, y1, _ in face.spacers)
            label = "sheet" if in_sheet and not in_sp else ("spacer" if in_sp else ("above" if yc < face.top else "below"))
            rows.append((material, t, s, label, sl.similarity, sl.strong_start, sl.strong_end, (sl.end - sl.start) / res.pitch_px if res.pitch_px else 0, sl.sheet))
import collections
for material in ["plywood", "glass", "mirror"]:
    print("==", material)
    for label in ["sheet", "spacer", "above", "below"]:
        r = [x for x in rows if x[0] == material and x[3] == label]
        if not r:
            continue
        sims = np.array([x[4] for x in r])
        both = np.array([x[5] and x[6] for x in r])
        called = np.array([x[8] for x in r])
        print(f"  {label:7s} n {len(r):5d} sim p10 {np.percentile(sims,10):5.2f} p50 {np.median(sims):5.2f} p90 {np.percentile(sims,90):5.2f}  both-strong {both.mean():5.1%}  called-sheet {called.mean():5.1%}")

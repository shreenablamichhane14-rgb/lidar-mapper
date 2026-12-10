import sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth
from diag_errors import THICK, truth_of
seed = int(sys.argv[1])
rng = np.random.default_rng(1000 + seed)
material = ["plywood", "glass", "mirror"][seed % 3]
t = float(rng.choice(THICK[material]))
n = int(rng.integers(5, max(6, int(min(80, 700 / t)))))
face = synth.make_stack(material, n, t, rng)
s = float(rng.uniform(0.17, 0.45))
img = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=2 * s)
print(material, "t", t, "n", n, "s", round(s, 3), "bundles", [b - a + 1 for a, b in face.bundles], "spacers", [(round(a), round(b), round(l, 2)) for a, b, l in face.spacers], "above", face.above, "below", face.below)
h, w = img.shape
k = int(np.clip(round(w * 2 * s / sc.STRIP_MM), sc.MIN_STRIPS, sc.MAX_STRIPS))
cols = [(int(i * w / k), int((i + 1) * w / k)) for i in range(k)]
profiles = [sc.robust_profile(img[:, a:b]) for a, b in cols]
res = sc.analyze_face(img, s, 2 * s, material, known_t=t)
pitch = res.pitch_px
evs = [sc.evidence(p) for p in profiles]
offs = [sc.strip_offset(evs[len(evs) // 2], e, max(1, int(round(0.5 * pitch)))) for e in evs]
st = res.strips[0]
beats = np.array(st.beats)
size_ratio = np.diff(beats) / pitch
F = [sc.slot_features(p, e, beats - off, pitch) for p, e, off in zip(profiles, evs, offs)]
L = np.array([sc.slot_llr(f, size_ratio) for f in F])
fused = np.median(L, axis=0)
warp = face.warp_amp * np.sin(2 * np.pi * (face.width / 2) / face.warp_len + face.warp_phase)
lo_i = int(sys.argv[2]) if len(sys.argv) > 2 else 0
hi_i = int(sys.argv[3]) if len(sys.argv) > 3 else len(st.slots)
print("count", res.count, "pitch px", round(pitch, 2))
for i, sl in enumerate(st.slots[lo_i:hi_i], start=lo_i):
    yc = (sl.start + sl.end) / 2 * s - warp
    kind, j = truth_of(face, yc)
    med = lambda key: float(np.median([f[key][i] for f in F]))
    rel = np.median([[min(f["rel"][i], 2), min(f["rel"][i + 1], 2)] for f in F], axis=0)
    print(f"{i:3d} {sl.start:7.1f} {kind:6s} sheet={int(sl.sheet)} llr {fused[i]:5.2f} sim {med('sim'):5.2f} rel {rel[0]:4.2f}/{rel[1]:4.2f} dev {abs(np.log(size_ratio[i])):4.2f} nb {med('nb'):5.2f} z {med('z'):5.2f} mean {med('mean'):4.2f} tex {med('tex'):5.3f}")

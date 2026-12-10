"""Picture of one synthetic case: face, counted sheets, truth and the fused slot scores."""
import sys
import numpy as np
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
sys.path.insert(0, '.')
import stackcount as sc
import synth

material, t, n, seed = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
y0 = float(sys.argv[5]) if len(sys.argv) > 5 else None
y1 = float(sys.argv[6]) if len(sys.argv) > 6 else None
rng = np.random.default_rng(seed)
face = synth.make_stack(material, n, t, rng)
s = 0.3
img = synth.render_face(face, s_mm=s, rng=rng, s_x_mm=0.6)
profiles = [sc.robust_profile(img[:, a:b]) for a, b in [(int(i * img.shape[1] / 7), int((i + 1) * img.shape[1] / 7)) for i in range(7)]]
res = sc.analyze_face(img, s, 0.6, material)
st = res.strips[0]
fr, offs, fused = sc.count_fused(profiles, res.pitch_px)
fig, axes = plt.subplots(1, 2, figsize=(9, 14), sharey=True, gridspec_kw={"width_ratios": [3, 1]})
ax = axes[0]
ax.imshow(img, cmap="gray", aspect="auto", vmin=0, vmax=1)
for i, sl in enumerate(st.slots):
    col = "lime" if sl.sheet else "red"
    ax.plot([0, img.shape[1] * 0.15], [sl.start, sl.start], color=col, lw=0.6)
for i in range(face.count):
    ax.plot([img.shape[1] * 0.85, img.shape[1]], [face.starts[i] / s, face.starts[i] / s], color="cyan", lw=0.6)
for y0_, y1_, _ in face.spacers:
    ax.axhspan(y0_ / s, y1_ / s, xmin=0.9, xmax=1.0, color="yellow", alpha=0.4)
ax2 = axes[1]
mids = [(sl.start + sl.end) / 2 for sl in st.slots]
ax2.barh(mids, fused, height=[(sl.end - sl.start) * 0.8 for sl in st.slots], color=["lime" if sl.sheet else "red" for sl in st.slots])
ax2.axvline(0, color="k", lw=0.5)
if y0 is not None:
    ax.set_ylim(y1 / s, y0 / s)
ax.set_title(f"{material} {t} n={n} est={res.count} bundles={res.bundle_counts} true={[b - a + 1 for a, b in face.bundles]}")
fig.tight_layout()
out = f"out/viz_{material}_{t}_{n}_{seed}.png"
fig.savefig(out, dpi=110)
print(out)

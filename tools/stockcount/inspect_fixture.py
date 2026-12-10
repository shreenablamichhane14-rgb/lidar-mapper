"""Replay camera case i of make_fixtures.py and save the rectified face with counted slots."""
import sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth
from make_fixtures import THICK, MATERIALS
from PIL import Image, ImageDraw

i = int(sys.argv[1])
rng = np.random.default_rng(8000 + i)
material = MATERIALS[i % 3]
t = float(rng.choice(THICK[material]))
n = int(rng.integers(5, max(6, int(min(50, 400 / t)))))
face = synth.make_stack(material, n, t, rng, width=float(rng.uniform(250, 400)))
standing = material != "plywood" and rng.random() < 0.5
dist = max(float(rng.uniform(0.6, 1.1)), (face.bottom - face.top + 120) / 1000 / 1.2)
shot = synth.render_camera(face, rng, distance_m=dist, yaw_deg=float(rng.uniform(-20, 20)),
                           pitch_deg=float(rng.uniform(-15, 15)), roll_deg=float(rng.uniform(-6, 6)),
                           standing=standing, bad_depth=0.1 if material != "plywood" else 0.03)
known = t if i % 2 == 0 else None
res = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material, known_t=known,
                      conf=shot.confidence, chroma=(shot.cb, shot.cr))
r = res.rect
valid = sc.on_face_rows(r, shot.depth, shot.K_depth, res.plane)
print(f"{material} t {t} n {n} standing {standing} dist {dist:.2f} known {known} -> {res.face.count} {res.face.bundle_counts} "
      f"pitch {res.face.thickness_mm:.2f}mm edge {res.edge_coherence:.2f} face {r.face.shape} s_y {r.s_y:.3f} "
      f"plane inl {res.plane.inliers:.2f} valid {None if valid is None else int(valid.sum())}")
print("bundles", face.bundles, "spacers", [(round(a), round(b)) for a, b, _ in face.spacers], "top", round(face.top), "bottom", round(face.bottom), "above", face.above, "below", face.below)
img = (np.clip(np.nan_to_num(r.face), 0, 1) * 255).astype(np.uint8)
h, w = img.shape
canvas = Image.new("RGB", (w + 40, h), (40, 40, 40))
canvas.paste(Image.fromarray(img).convert("RGB"), (40, 0))
d = ImageDraw.Draw(canvas)
for k, sl in enumerate(res.face.strips[0].slots if res.face.strips else []):
    d.line([(30, sl.start), (30, sl.end)], fill=(0, 220, 0) if sl.sheet else (200, 0, 0), width=6 if k % 2 else 3)
if valid is not None:
    for y in range(h):
        if not valid[y]:
            d.point((5, y), fill=(255, 255, 0)); d.point((6, y), fill=(255, 255, 0))
canvas.save(f"out/fix_cam_{i}.png")
x0, y0, x1, y1 = [int(v) for v in shot.roi]
Image.fromarray((np.clip(shot.gray[y0:y1, x0:x1], 0, 1) * 255).astype(np.uint8)).save(f"out/fix_cam_{i}_roi.png")

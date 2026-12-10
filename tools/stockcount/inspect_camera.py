"""Replay one camera case of evaluate.py and save the rectified face with the counted slots.
  python inspect_camera.py <seed> <material> [--known]"""
import sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc
import synth
from evaluate import THICK
from PIL import Image, ImageDraw

seed, material = int(sys.argv[1]), sys.argv[2]
known = "--known" in sys.argv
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
res = sc.analyze_shot(shot.gray, shot.K, shot.depth, shot.K_depth, shot.roi, material,
                      known_t=t if known else None, conf=shot.confidence, chroma=(shot.cb, shot.cr))
r = res.rect
print(f"material {material} t {t} n {n} standing {standing} dist {dist:.2f} -> count {res.face.count} pitch_px {res.face.pitch_px:.2f} "
      f"t_mm {res.face.thickness_mm:.2f} s_y {r.s_y:.3f} s_x {r.s_x:.3f} face {r.face.shape} tilt {r.tilt_deg:.1f} "
      f"plane inl {res.plane.inliers:.2f} rms {res.plane.rms_mm:.1f} coherence {res.edge_coherence:.2f}")
print("roi", [round(v) for v in shot.roi], "stack top/bottom mm", round(face.top), round(face.bottom), "height", round(stack_mm))
valid = sc.on_face_rows(r, shot.depth, shot.K_depth, res.plane)
print("on-face rows:", None if valid is None else f"{valid.sum()} of {len(valid)}")
print("reasons:", res.face.reasons)
img = np.nan_to_num(r.face, nan=0.0)
img = (np.clip(img, 0, 1) * 255).astype(np.uint8)
h, w = img.shape
canvas = Image.new("RGB", (w + 40, h), (40, 40, 40))
canvas.paste(Image.fromarray(img).convert("RGB"), (40, 0))
d = ImageDraw.Draw(canvas)
st = res.face.strips[0] if res.face.strips else None
if st:
    for i, sl in enumerate(st.slots):
        col = (0, 220, 0) if sl.sheet else (200, 0, 0)
        d.line([(30, sl.start), (30, sl.end)], fill=col, width=6 if i % 2 else 3)
if valid is not None:
    for y in range(h):
        if not valid[y]:
            d.point((5, y), fill=(255, 255, 0))
canvas.save(f"out/cam_{seed}_{material}.png")
Image.fromarray((np.clip(shot.gray, 0, 1) * 255).astype(np.uint8)).save(f"out/cam_{seed}_{material}_photo.jpg", quality=85)
print("saved", f"out/cam_{seed}_{material}.png")

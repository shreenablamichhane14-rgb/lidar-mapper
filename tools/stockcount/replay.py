"""Count saved phone items again on the computer, the way the phone did, and compare.

    python replay.py <folder>              # a Stock folder, a stocktake folder or one item folder
    python replay.py <folder> --known 18   # force a thickness (mm) for every item
    python replay.py <folder> --show       # also write the straightened face next to each item

A photo item folder from the app (Documents/Stock/<stocktake>/item-xxxxxxxx) holds photo.heic,
depth.bin (LiDAR depth and confidence), result.json (guide box, intrinsics, the phone's count)
and face.png. The material and the final, checked count come from the stocktake.json beside it.
The final count is what the user saved after checking, so it is the truth for the evaluation.
"""
from __future__ import annotations

import argparse
import json
import math
import struct
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
import stackcount as sc  # noqa: E402


def load_depth(path: Path) -> tuple[np.ndarray, np.ndarray | None]:
    raw = path.read_bytes()
    w, h = struct.unpack("<ii", raw[:8])
    n = w * h
    depth = np.frombuffer(raw[8:8 + 4 * n], dtype="<f4").reshape(h, w).astype(np.float64)
    conf = None
    if len(raw) >= 8 + 5 * n:
        conf = np.frombuffer(raw[8 + 4 * n:8 + 5 * n], dtype=np.uint8).reshape(h, w)
    return depth, conf


def load_rgb(path: Path, want_w: int, want_h: int) -> np.ndarray:
    """RGB in the sensor's orientation (the one the guide box and intrinsics refer to)."""
    import pillow_heif
    heif = pillow_heif.open_heif(str(path), convert_hdr_to_8bit=True)
    img = np.asarray(heif)
    if img.shape[1] != want_w and img.shape[0] == want_w and img.shape[1] == want_h:
        img = np.rot90(img, k=1)     # decoded upright (rotated 90 degrees clockwise): undo it
    if img.shape[1] != want_w or img.shape[0] != want_h:
        raise ValueError(f"photo is {img.shape[1]}x{img.shape[0]}, expected {want_w}x{want_h}")
    return img[..., :3].astype(np.float64) / 255.0


def planes(rgb: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    r, g, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    y = 0.299 * r + 0.587 * g + 0.114 * b
    return y, 0.564 * (b - y), 0.713 * (r - y)


def item_info(item_dir: Path) -> dict:
    st = item_dir.parent / "stocktake.json"
    if st.exists():
        data = json.loads(st.read_text(encoding="utf-8"))
        for it in data.get("items", []):
            if it.get("evidence") == item_dir.name:
                return it
    return {}


def replay(item_dir: Path, known: float | None = None, show: bool = False, material: str | None = None,
           final: int | None = None) -> dict | None:
    """Counts one photo item again. `material` and `final` come from stocktake.json beside the
    item unless given (test stacks keep them in sample.json)."""
    rj = item_dir / "result.json"
    if not rj.exists():
        return None
    result = json.loads(rj.read_text(encoding="utf-8"))
    geo = {k: (float("nan") if isinstance(v, str) else v) for k, v in result.get("geometry", {}).items()}
    info = item_info(item_dir)
    if material is None:
        material = info.get("material", result.get("material", "?"))
    row = dict(item=item_dir.name, material=material, final=final if final is not None else info.get("count"),
               phone=result.get("count", {}).get("count"), method=result.get("method"),
               known=known if known is not None else result.get("knownThickness"))
    if result.get("method") != "photo" or "image_w" not in geo or not (item_dir / "photo.heic").exists():
        row["note"] = "not a photo item with replay data"
        return row
    W, H = int(geo["image_w"]), int(geo["image_h"])
    gray, cb, cr = planes(load_rgb(item_dir / "photo.heic", W, H))
    roi = (geo["roi_x0"] * W, geo["roi_y0"] * H, geo["roi_x1"] * W, geo["roi_y1"] * H)
    if "crop_x0" in geo:
        # build 12 on: the crop the phone handed to the counter is saved with the photo
        x0, y0 = int(round(geo["crop_x0"] * W)), int(round(geo["crop_y0"] * H))
        x1, y1 = int(round(geo["crop_x1"] * W)), int(round(geo["crop_y1"] * H))
    else:
        # up to build 11 the phone cropped the guide box grown by 3% of the image on each side
        # (CGRect.integral). In those builds the box was also counted 0.0649 of the image's long
        # side higher than it was drawn on the screen: add that to roi_x0 and roi_x1 to get the
        # box the person saw.
        x0 = max(0, math.floor(roi[0] - 0.03 * W)); y0 = max(0, math.floor(roi[1] - 0.03 * H))
        x1 = min(W, math.ceil(roi[2] + 0.03 * W)); y1 = min(H, math.ceil(roi[3] + 0.03 * H))
    g, b_, r_ = gray[y0:y1, x0:x1], cb[y0:y1, x0:x1], cr[y0:y1, x0:x1]
    K = np.array([[geo["fx"], 0, geo["cx"] - x0], [0, geo["fy"], geo["cy"] - y0], [0, 0, 1.0]])
    local = (roi[0] - x0, roi[1] - y0, roi[2] - x0, roi[3] - y0)
    depth = conf = Kd = None
    if (item_dir / "depth.bin").exists() and "depth_fx" in geo:
        depth, conf = load_depth(item_dir / "depth.bin")
        Kd = np.array([[geo["depth_fx"], 0, geo["depth_cx"]], [0, geo["depth_fy"], geo["depth_cy"]], [0, 0, 1.0]])
    material = row["material"] if row["material"] in sc.MATERIALS else "other"
    res = sc.analyze_shot(g, K, depth, Kd, local, material, known_t=row["known"], conf=conf, chroma=(b_, r_),
                          catalog=result.get("catalog"))
    f = res.face
    row.update(replay=f.count, conf=f.confidence, pitch_mm=round(f.thickness_mm, 2),
               dist=round(res.rect.distance_m, 3), rows=res.rect.face.shape[0], plane=res.plane.from_depth,
               reasons=f.reasons, from_face=f.filled, lines=f.line_counts, by_lines=f.by_lines, averaged=f.fused_count,
               by_height=res.by_height,
               ends_seen=None if res.span is None else (bool(res.span.closed_start), bool(res.span.closed_end)))
    if show:
        face = np.clip(res.rect.face, 0, 1)
        try:
            from PIL import Image
            Image.fromarray((face * 255).astype(np.uint8)).save(item_dir / "face_replay.png")
        except Exception as e:  # noqa: BLE001
            row["note"] = f"face not written: {e}"
    return row


def items_under(root: Path) -> list[Path]:
    if (root / "result.json").exists():
        return [root]
    return sorted(p.parent for p in root.rglob("result.json"))


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("folder")
    ap.add_argument("--known", type=float)
    ap.add_argument("--show", action="store_true")
    a = ap.parse_args()
    rows = []
    for d in items_under(Path(a.folder)):
        try:
            r = replay(d, a.known, a.show)
        except Exception as e:  # noqa: BLE001
            r = dict(item=d.name, note=f"failed: {e}")
        if r:
            rows.append(r)
            print(f"{r['item']:14s} {r.get('material', '?'):8s} known {str(r.get('known')):5s} "
                  f"final {str(r.get('final')):4s} phone {str(r.get('phone')):4s} replay {str(r.get('replay')):4s} "
                  f"{r.get('conf', ''):6s} pitch {r.get('pitch_mm', '')} dist {r.get('dist', '')} {r.get('note', '')}")
    scored = [r for r in rows if r.get("replay") is not None and r.get("final") is not None]
    if scored:
        exact = sum(r["replay"] == r["final"] for r in scored)
        near = sum(abs(r["replay"] - r["final"]) <= 1 for r in scored)
        print(f"\n{len(scored)} photo items: replay exact {exact}, within 1 {near}")


if __name__ == "__main__":
    main()

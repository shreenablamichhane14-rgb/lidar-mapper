"""Synthetic sheet stacks for testing the stack counter (plywood, glass, mirror).

All geometry is in millimetres on the stack face: y runs along the stacking axis (down from
the top of the rendered region), x runs along the sheet edges.

  face = make_stack("plywood", n=40, t_nominal=18, rng=np.random.default_rng(1))
  img = render_face(face, s_mm=0.3, rng=rng)                 # straight-on view, rows = y
  shot = render_camera(face, distance_m=1.0, yaw_deg=15, ...) # pinhole view + LiDAR-like depth

The truth (sheet count, real thicknesses, top and bottom surface y) travels with the stack so a
test can score the counter. Appearance is a rough model of what a phone camera sees on a stack
edge: plywood plies with glue lines and gap shadows, glass edges with arris highlights and V
grooves between sheets, mirror edges with a dark backing layer. It is deliberately varied and
noisy; it is not a photo-realistic renderer.
"""
from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np


@dataclass
class Face:
    material: str
    thicknesses: np.ndarray          # real thickness of each sheet, top to bottom (mm)
    starts: np.ndarray               # y of each sheet's top face (mm), before waviness
    top: float                       # y of the stack's top surface (mm)
    bottom: float                    # y of the stack's bottom surface (mm)
    width: float                     # face width along x (mm)
    height: float                    # rendered region height along y (mm)
    t_nominal: float
    # per-sheet appearance
    shade: np.ndarray                # brightness factor per sheet
    plies: list = field(default_factory=list)   # plywood: per sheet (fractions, kinds, shades)
    gap_luma: np.ndarray = None      # luma of the gap after each sheet
    warp_amp: float = 0.0            # common waviness amplitude (mm)
    warp_len: float = 500.0          # waviness wavelength (mm)
    warp_phase: float = 0.0
    tilt: float = 0.0                # residual tilt of the edges (mm of y per mm of x)
    jitter: np.ndarray = None        # per-sheet extra offset amplitude (mm)
    jitter_phase: np.ndarray = None
    above: str = "wall"              # background above the stack
    below: str = "pallet"            # background below the stack
    seam_width: np.ndarray = None    # dark seam after each sheet (mm), the line between sheets
    seam_luma: np.ndarray = None
    bundles: list = field(default_factory=list)   # (first sheet, last sheet) per bundle
    spacers: list = field(default_factory=list)   # (y0, y1, luma) spacer battens between bundles
    straps: list = field(default_factory=list)    # (x0, x1) white straps across the face
    prints: list = field(default_factory=list)    # (x0, y0, x1, y1) printed marks on the edges
    tex_seed: int = 0
    # (y, slope): below y (mm) the sheets slope by `slope` mm per mm against the ones above. A
    # hand-built pile is like that: one bundle lies at a small angle on the next.
    slant: tuple | None = None
    _tex: dict = field(default_factory=dict, repr=False)

    @property
    def count(self) -> int:
        return len(self.thicknesses)


def make_stack(material: str, n: int, t_nominal: float, rng: np.random.Generator,
               margin_top: float = 60.0, margin_bottom: float = 60.0, width: float = 320.0,
               undersize: float | None = None, gap_scale: float = 1.0, warp: float | None = None,
               above: str | None = None, below: str | None = None, bundles: int | None = None,
               straps: int | None = None, prints: bool | None = None) -> Face:
    """A stack of `n` sheets of nominal thickness `t_nominal` mm with realistic variation."""
    if undersize is None:
        # Plywood is often sold under its nominal thickness; glass is close to nominal.
        undersize = rng.uniform(0.93, 1.01) if material == "plywood" else rng.uniform(0.98, 1.02)
    t = t_nominal * undersize * (1 + rng.normal(0, 0.008 if material != "plywood" else 0.015, n))
    if material == "plywood":
        gaps = np.abs(rng.normal(0, 0.25 * gap_scale, n - 1)).clip(0, 1.5)
    else:
        gaps = np.abs(rng.normal(0, 0.05 * gap_scale, n - 1)).clip(0, 0.4)
    # Bundles: sheets come in packs separated by spacer battens.
    if bundles is None:
        bundles = 1 if n < 12 or rng.random() < 0.6 else int(rng.integers(2, 4))
    cuts = sorted(rng.choice(np.arange(4, n - 3), size=bundles - 1, replace=False)) if bundles > 1 and n > 10 else []
    starts = np.zeros(n)
    spacer_list = []
    bundle_list = []
    first = 0
    y = margin_top
    for i in range(n):
        starts[i] = y
        y += t[i] + (gaps[i] if i < n - 1 else 0)
        if i + 1 in cuts:
            hgt = rng.uniform(25, 60)
            spacer_list.append((y, y + hgt, rng.uniform(0.25, 0.6)))
            y += hgt
            bundle_list.append((first, i))
            first = i + 1
    bundle_list.append((first, n - 1))
    bottom = y
    height = bottom + margin_bottom
    shade = rng.uniform(0.88, 1.1, n)
    plies = []
    if material == "plywood":
        for i in range(n):
            k = int(np.clip(round(t[i] / 1.7), 3, 15))
            if k % 2 == 0:
                k += 1
            w = rng.uniform(0.7, 1.3, k)
            w[0] = w[-1] = rng.uniform(0.15, 0.3)          # thin face veneers
            fr = np.concatenate([[0], np.cumsum(w) / w.sum()])
            kinds = np.array([j % 2 for j in range(k)])     # 0 = long grain (light), 1 = cross grain (dark)
            base = np.where(kinds == 0, rng.uniform(0.58, 0.72, k), rng.uniform(0.38, 0.52, k))
            plies.append((fr, kinds, base))
        gap_luma = rng.uniform(0.08, 0.25, n)
    else:
        gap_luma = rng.uniform(0.15, 0.35, n)
    if material == "plywood":
        seam_w = rng.uniform(0.25, 1.0, n)
        seam_l = rng.uniform(0.12, 0.35, n)
    elif material == "glass":
        seam_w = rng.uniform(0.15, 0.45, n)
        seam_l = rng.uniform(0.15, 0.32, n)
    else:
        seam_w = rng.uniform(0.15, 0.4, n)
        seam_l = rng.uniform(0.12, 0.3, n)
    n_straps = int(rng.integers(0, 3)) if straps is None else straps
    strap_list = []
    for _ in range(n_straps):
        x0 = rng.uniform(0, width - 25)
        strap_list.append((x0, x0 + rng.uniform(12, 25)))
    print_list = []
    if (prints if prints is not None else rng.random() < 0.4) and bottom - margin_top > 45:
        for _ in range(int(rng.integers(1, 4))):
            x0 = rng.uniform(0, width - 60)
            y0 = rng.uniform(margin_top, bottom - 30)
            print_list.append((x0, y0, x0 + rng.uniform(20, 80), y0 + rng.uniform(10, 40)))
    return Face(
        material=material, thicknesses=t, starts=starts, top=margin_top, bottom=bottom, width=width,
        seam_width=seam_w, seam_luma=seam_l, bundles=bundle_list, spacers=spacer_list, straps=strap_list,
        prints=print_list,
        height=height, t_nominal=t_nominal, shade=shade, plies=plies, gap_luma=gap_luma,
        warp_amp=rng.uniform(0, 1.2) if warp is None else warp, warp_len=rng.uniform(250, 900),
        warp_phase=rng.uniform(0, 2 * np.pi), tilt=rng.normal(0, 0.004),
        jitter=np.abs(rng.normal(0, 0.25, n)), jitter_phase=rng.uniform(0, 2 * np.pi, n),
        above=above or rng.choice(["wall", "dark", "busy"]), below=below or rng.choice(["pallet", "floor"]),
        tex_seed=int(rng.integers(0, 2**31)),
    )


def _textures(face: Face) -> dict:
    if face._tex:
        return face._tex
    r = np.random.default_rng(face.tex_seed)
    ny = int(face.height / 0.05) + 8
    nx2 = int(face.width / 0.4) + 8
    ny2 = int(face.height / 0.25) + 8
    face._tex = {
        "rows": r.normal(0, 1, ny),                      # streaks along x (long grain, glass hackle)
        "speckle": r.normal(0, 1, (ny2, nx2)),           # end grain pores, dust
        "wall": r.normal(0, 1, (ny2, nx2)),
    }
    return face._tex


REGION_ABOVE, REGION_FLOOR, REGION_PALLET, REGION_SHEET, REGION_SEAM, REGION_SPACER, REGION_STRAP, REGION_PRINT = range(8)


def face_luma(face: Face, x: np.ndarray, y: np.ndarray, with_region: bool = False):
    """Luma (0..1) of the stack face at (x, y) mm. Points outside [0,width] x [0,height] get background.
    With `with_region`, also returns a region code per point (REGION_*), for colour."""
    tex = _textures(face)
    x = np.asarray(x, dtype=np.float64)
    y = np.asarray(y, dtype=np.float64)
    out = np.empty(np.broadcast(x, y).shape)
    x, y = np.broadcast_arrays(x, y)
    warp = face.warp_amp * np.sin(2 * np.pi * x / face.warp_len + face.warp_phase) + face.tilt * (x - face.width / 2)
    if face.slant is not None:
        y_s, slope = face.slant
        warp = warp + slope * (x - face.width / 2) * np.clip((y - y_s) / 20.0, 0.0, 1.0)
    yw = y - warp                                          # undo the common warp
    idx = np.searchsorted(face.starts, yw, side="right") - 1
    idx_c = idx.clip(0, face.count - 1)
    jit = face.jitter[idx_c] * np.sin(2 * np.pi * x / 400.0 + face.jitter_phase[idx_c])
    yl = yw - jit
    idx = np.searchsorted(face.starts, yl, side="right") - 1
    idx_c = idx.clip(0, face.count - 1)
    local = yl - face.starts[idx_c]
    t = face.thicknesses[idx_c]
    in_stack = (idx >= 0) & (yl < face.bottom - 0.0) & ~((idx == face.count - 1) & (local >= t))
    for y0_, y1_, _ in face.spacers:
        in_stack &= ~((yl >= y0_) & (yl < y1_))
    in_sheet = in_stack & (local < t)
    in_gap = in_stack & ~in_sheet

    def rows(scale):  # 1-D streak texture sampled along y
        i = (y / 0.05).astype(int).clip(0, len(tex["rows"]) - 1)
        return tex["rows"][i] * scale

    def speckle(name, scale):
        sp = tex[name]
        iy = (y / 0.25).astype(int).clip(0, sp.shape[0] - 1)
        ix = (x.clip(0, face.width) / 0.4).astype(int).clip(0, sp.shape[1] - 1)
        return sp[iy, ix] * scale

    # Sheets of the same bundle touch: the "gap" region plus the seam half-widths form the dark line.
    lum = np.zeros_like(out)
    region = np.full(out.shape, REGION_ABOVE, dtype=np.int8)
    # Background above and below.
    above = ~in_stack & (yl < face.top)
    below = ~in_stack & ~above
    if face.above == "wall":
        lum[above] = 0.78 + speckle("wall", 0.01)[above]
    elif face.above == "dark":
        lum[above] = 0.12 + speckle("wall", 0.01)[above]
    else:  # busy: big random blobs (a shop behind the stack)
        lum[above] = (0.45 + speckle("wall", 0.18))[above]
    if face.below == "pallet":
        # a pallet: a rough-sawn deck board right under the stack, a dark cavity, then a block
        dy = y - face.bottom
        board = (dy >= 0.6) & (dy < 0.6 + 20)
        pal = np.where(board, 0.42 + rows(0.12) + speckle("speckle", 0.08),
                       np.where(dy < 0.6, 0.12, np.where(dy < 60, 0.1 + speckle("wall", 0.02), 0.38 + rows(0.1))))
        lum[below] = pal[below]
        region[below & ((dy < 0.6) | (dy >= 20.6) & (dy < 60))] = REGION_FLOOR
        region[below & (board | (dy >= 60))] = REGION_PALLET
    else:
        lum[below] = 0.3 + speckle("wall", 0.02)[below]
        region[below] = REGION_FLOOR

    if face.material == "plywood":
        frac = np.where(in_sheet, local / np.maximum(t, 1e-6), 0)
        base = np.zeros_like(out)
        kind = np.zeros_like(out, dtype=int)
        glue = np.zeros_like(out)
        sheet_ids = np.unique(idx_c[in_sheet])
        for s in sheet_ids:
            m = in_sheet & (idx_c == s)
            fr, kinds, b = face.plies[s]
            j = np.searchsorted(fr, frac[m], side="right") - 1
            j = j.clip(0, len(kinds) - 1)
            base[m] = b[j]
            kind[m] = kinds[j]
            # glue lines: darken within 0.06 mm of every ply boundary
            dist = np.min(np.abs(frac[m][:, None] - fr[None, 1:-1]), axis=1) * t[m] if len(fr) > 2 else np.full(m.sum(), 9.0)
            glue[m] = np.where(dist < 0.06, 0.12, 0.0)
        tex_long = rows(0.035)
        tex_cross = speckle("speckle", 0.07)
        sheet_l = (base + np.where(kind == 0, tex_long, tex_cross) - glue * 0.5) * face.shade[idx_c]
        lum[in_sheet] = sheet_l[in_sheet]
        lum[in_gap] = (face.gap_luma[idx_c] + speckle("speckle", 0.02))[in_gap]
        region[in_sheet] = REGION_SHEET
        region[in_gap] = REGION_SEAM
    else:
        base = 0.5 * face.shade[idx_c]
        sheet_l = base + rows(0.03) + speckle("speckle", 0.015)
        # arris highlights near both faces and a V-groove shadow right at the faces
        d_top = local
        d_bot = t - local
        sheet_l += np.where((d_top > 0.12) & (d_top < 0.3), 0.14, 0) + np.where((d_bot > 0.12) & (d_bot < 0.3), 0.14, 0)
        sheet_l -= np.where(d_top < 0.12, 0.22 * (1 - d_top / 0.12), 0) + np.where(d_bot < 0.12, 0.22 * (1 - d_bot / 0.12), 0)
        if face.material == "mirror":
            sheet_l = np.where(d_bot < 0.25, 0.14 + speckle("speckle", 0.01), sheet_l)
        lum[in_sheet] = sheet_l[in_sheet]
        lum[in_gap] = (face.gap_luma[idx_c] + speckle("speckle", 0.01))[in_gap]
        region[in_sheet] = REGION_SHEET
        region[in_gap] = REGION_SEAM
    # The seam: a dark line centred on each boundary between touching sheets (eased edges, shadow).
    if face.seam_width is not None:
        prev_end = face.starts[idx_c] - 0.0
        d_top = local                                   # distance below this sheet's top face
        d_bot = t - local                               # distance above its bottom face
        half = face.seam_width[idx_c] / 2
        prev_half = face.seam_width[(idx_c - 1).clip(0)] / 2
        dark = in_sheet & (((d_bot < half)) | ((d_top < prev_half) & (idx_c > 0)))
        lum = np.where(dark, np.minimum(lum, face.seam_luma[idx_c] + speckle("speckle", 0.02)), lum)
        region = np.where(dark, REGION_SEAM, region).astype(np.int8)
        if face.material == "plywood":
            # the top sheet's upper edge and the bottom sheet's lower edge are eased too
            outer = in_sheet & (((idx_c == 0) & (d_top < half)) | ((idx_c == face.count - 1) & (d_bot < half)))
            lum = np.where(outer, np.minimum(lum, 0.3), lum)
    # Spacer battens between bundles.
    for y0, y1, l in face.spacers:
        m = (y >= y0) & (y < y1)
        lum = np.where(m, l + rows(0.12) + speckle("speckle", 0.08), lum)
        region = np.where(m, REGION_SPACER, region).astype(np.int8)
    # Printed marks and straps sit on top of everything.
    for x0, y0, x1, y1 in face.prints:
        m = (x >= x0) & (x < x1) & (y >= y0) & (y < y1) & (speckle("wall", 1.0) > -0.3)
        lum = np.where(m, 0.3, lum)
        region = np.where(m, REGION_PRINT, region).astype(np.int8)
    for x0, x1 in face.straps:
        m = (x >= x0) & (x < x1) & (y > face.top - 30) & (y < face.bottom + 5)
        lum = np.where(m, 0.9 + speckle("wall", 0.02), lum)
        region = np.where(m, REGION_STRAP, region).astype(np.int8)
    if with_region:
        return lum, region
    return lum


# Colour (Cb, Cr offsets, about -0.5..0.5) of every region. Wood is yellow-orange, glass edges
# green-cyan, the background grey.
SHEET_CHROMA = {"plywood": (-0.10, 0.07), "glass": (-0.02, -0.05), "mirror": (-0.02, -0.045), "other": (0.0, 0.0)}


def face_chroma(face: Face, region: np.ndarray, x: np.ndarray, y: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    r = np.random.default_rng(face.tex_seed + 7)
    sheet_cb, sheet_cr = SHEET_CHROMA.get(face.material, (0.0, 0.0))
    sheet_var = r.normal(0, 0.012, (face.count, 2))
    cb = np.zeros(region.shape)
    cr = np.zeros(region.shape)
    yw = np.asarray(y, dtype=float)
    idx = (np.searchsorted(face.starts, yw, side="right") - 1).clip(0, face.count - 1)
    sheet = (region == REGION_SHEET) | (region == REGION_SEAM)
    cb = np.where(sheet, sheet_cb + sheet_var[idx, 0], cb)
    cr = np.where(sheet, sheet_cr + sheet_var[idx, 1], cr)
    wood_cb, wood_cr = r.normal(-0.085, 0.02), r.normal(0.085, 0.02)
    for code, (a, b) in ((REGION_SPACER, (wood_cb, wood_cr)), (REGION_PALLET, (wood_cb + 0.01, wood_cr - 0.01)),
                         (REGION_PRINT, (-0.05, -0.1)), (REGION_STRAP, (0.0, 0.0))):
        cb = np.where(region == code, a, cb)
        cr = np.where(region == code, b, cr)
    bg = (region == REGION_ABOVE) | (region == REGION_FLOOR)
    cb = np.where(bg, r.normal(0, 0.02), cb)
    cr = np.where(bg, r.normal(0, 0.02), cr)
    return cb, cr


def render_face(face: Face, s_mm: float, rng: np.random.Generator, blur_px: float | None = None,
                noise: float | None = None, light: float | None = None, s_x_mm: float | None = None,
                supersample: int = 3, color: bool = False):
    """Straight-on image of the face: rows = y (s_mm per pixel), cols = x (s_x_mm per pixel).
    With `color`, returns (luma, cb, cr)."""
    s_x = s_x_mm or s_mm
    h = int(face.height / s_mm)
    w = int(face.width / s_x)
    ys = (np.arange(h * supersample) + 0.5) / supersample * s_mm
    xs = (np.arange(w) + 0.5) * s_x
    X, Y = np.broadcast_arrays(xs[None, :], ys[:, None])
    lum, region = face_luma(face, X, Y, with_region=True)
    lum = lum.reshape(h, supersample, w).mean(axis=1)
    img = _camera_effects(lum, rng, blur_px, noise, light)
    if not color:
        return img
    cb, cr = face_chroma(face, region, X, Y)
    from scipy.ndimage import gaussian_filter
    cb = gaussian_filter(cb.reshape(h, supersample, w).mean(axis=1), 1.0) + rng.normal(0, 0.01, (h, w))
    cr = gaussian_filter(cr.reshape(h, supersample, w).mean(axis=1), 1.0) + rng.normal(0, 0.01, (h, w))
    return img, cb, cr


def _camera_effects(lum, rng, blur_px=None, noise=None, light=None):
    from scipy.ndimage import gaussian_filter
    blur_px = rng.uniform(0.6, 1.6) if blur_px is None else blur_px
    noise = rng.uniform(0.01, 0.04) if noise is None else noise
    light = rng.uniform(0.0, 0.35) if light is None else light
    h, w = lum.shape
    gy, gx = rng.uniform(-light, light, 2)
    yy, xx = np.mgrid[0:h, 0:w]
    illum = 1 + gy * (yy / h - 0.5) + gx * (xx / w - 0.5)
    img = gaussian_filter(lum * illum, blur_px)
    img = img + rng.normal(0, noise, img.shape)
    return np.round(img.clip(0, 1) * 255) / 255


# ---------------------------------------------------------------------------------------------
# Camera view with depth (full pipeline test)

@dataclass
class Shot:
    gray: np.ndarray          # H x W luma 0..1 (sensor orientation)
    K: np.ndarray             # 3x3 intrinsics for `gray`
    depth: np.ndarray         # h x w metres (0 = no reading)
    K_depth: np.ndarray       # intrinsics for `depth`
    confidence: np.ndarray    # 0 low, 1 medium, 2 high
    R: np.ndarray             # face-to-camera rotation (columns: face x, face y, face normal)
    origin: np.ndarray        # camera-frame position of face point (0, 0) in metres
    roi: tuple                # (x0, y0, x1, y1) pixels covering the stack plus margin
    cb: np.ndarray | None = None   # H x W colour difference planes (about -0.5..0.5), same grid as gray
    cr: np.ndarray | None = None


def _rot(yaw, pitch, roll):
    cy, sy = np.cos(yaw), np.sin(yaw)
    cp, sp = np.cos(pitch), np.sin(pitch)
    cr, sr = np.cos(roll), np.sin(roll)
    Ry = np.array([[cy, 0, sy], [0, 1, 0], [-sy, 0, cy]])
    Rx = np.array([[1, 0, 0], [0, cp, -sp], [0, sp, cp]])
    Rz = np.array([[cr, -sr, 0], [sr, cr, 0], [0, 0, 1]])
    return Rz @ Rx @ Ry


def render_camera(face: Face, rng: np.random.Generator, distance_m: float = 1.0, yaw_deg: float = 0.0,
                  pitch_deg: float = 0.0, roll_deg: float = 0.0, width: int = 2016, height: int = 1512,
                  hfov_deg: float = 67.4, depth_size=(256, 192), depth_noise_m: float = 0.004,
                  bad_depth: float = 0.0, standing: bool = False, wall_gap_m: float = 0.6,
                  blur_px=None, noise=None, light=None, ground: str = "flush",
                  box_margins: tuple = (25.0, 25.0)) -> Shot:
    """Pinhole view of the face. `standing` turns the stack 90 degrees (sheets standing on edge,
    stacking axis horizontal in the image), as glass usually sits on an A-frame.

    `ground`: "flush" keeps everything past the stack's bottom on the face plane (a pallet or
    another stack flush with this one). "floor" puts a real floor there: a plane square to the
    face that runs toward the camera, so the LiDAR sees it nearer than the face (lying stacks:
    under the bottom sheet; standing sheets: under their lower ends, and open air past the last
    sheet). `box_margins`: how far the guide box reaches past the first and the last sheet, in
    mm; a negative value leaves sheets outside the box, as people do."""
    fx = (width / 2) / np.tan(np.radians(hfov_deg) / 2)
    K = np.array([[fx, 0, width / 2], [0, fx, height / 2], [0, 0, 1.0]])
    # Face frame in camera coordinates (x right, y down, z forward). Face x along the edges,
    # face y along the stacking axis (down), normal toward the camera (-z).
    base = np.eye(3) if not standing else np.array([[0, 1, 0], [-1, 0, 0], [0, 0, 1.0]])
    R = _rot(np.radians(yaw_deg), np.radians(pitch_deg), np.radians(roll_deg)) @ base
    center_face = np.array([face.width / 2, (face.top + face.bottom) / 2, 0]) / 1000.0
    origin = np.array([0, 0, distance_m]) - R @ center_face
    n_cam = R @ np.array([0, 0, 1.0])                     # face normal in camera frame
    # The floor in face coordinates: the plane where face axis `f_axis` equals `f_at` (mm), seen
    # only when the camera is on the stack's side of it.
    f_axis, f_at = (0, 0.0) if standing else (1, float(face.bottom))
    cam_f = -(origin @ R) * 1000.0
    floor_on = ground == "floor" and (cam_f[0] > 0 if standing else cam_f[1] < f_at)
    f_rng = np.random.default_rng(face.tex_seed + 5)
    f_tex = f_rng.normal(0, 1, 4096)
    f_ph = f_rng.uniform(0, 2 * np.pi, 2)

    def trace(u, v, Kmat):
        rays = np.stack([(u - Kmat[0, 2]) / Kmat[0, 0], (v - Kmat[1, 2]) / Kmat[1, 1], np.ones_like(u)], -1)
        tt = (n_cam @ origin) / (rays @ n_cam)
        pts = rays * tt[..., None]
        local = (pts - origin) @ R                         # face coords (m)
        fx_, fy_, z_ = local[..., 0] * 1000, local[..., 1] * 1000, pts[..., 2]
        if not floor_on:
            return fx_, fy_, z_, None, None
        # Rays that meet the floor before they reach the face plane.
        d = rays @ R[:, f_axis]
        with np.errstate(divide="ignore", invalid="ignore"):
            tf = (f_at - cam_f[f_axis]) / 1000.0 / d
        hit = np.isfinite(tf) & (tf > 0) & (tf < tt)
        o_axis = 1 if standing else 0                       # the other in-face axis
        a = cam_f[o_axis] + tf * (rays @ R[:, o_axis]) * 1000.0
        b = cam_f[2] + tf * (rays @ R[:, 2]) * 1000.0
        # Concrete: slow patches plus fine grain.
        ia = np.where(hit, a, 0).astype(np.int64)
        ib = np.where(hit, b, 0).astype(np.int64)
        grain = f_tex[(ia * 73 + ib * 151) % 4096]
        lum_f = 0.42 + 0.05 * np.sin(a / 61.0 + f_ph[0]) * np.sin(b / 47.0 + f_ph[1]) + 0.035 * grain
        return fx_, fy_, np.where(hit, tf, z_), hit, lum_f
    ss = 2
    us = (np.arange(width * ss) + 0.5) / ss
    vs = (np.arange(height * ss) + 0.5) / ss
    U, V = np.meshgrid(us, vs)
    fxm, fym, z, on_floor, lum_floor = trace(U, V, K)
    lum, region = face_luma(face, fxm, fym, with_region=True)
    outside = (fxm < 0) | (fxm > face.width) | (fym < 0) | (fym > face.height)
    if floor_on:
        outside |= (fym > face.bottom) | on_floor
    lum = np.where(outside, 0.35, lum)
    if floor_on:
        lum = np.where(on_floor, lum_floor, lum)
    lum = lum.reshape(height, ss, width, ss).mean(axis=(1, 3))
    gray = _camera_effects(lum, rng, blur_px, noise, light)
    cb, cr = face_chroma(face, region, fxm, fym)
    cb = np.where(outside, 0.0, cb).reshape(height, ss, width, ss).mean(axis=(1, 3))
    cr = np.where(outside, 0.0, cr).reshape(height, ss, width, ss).mean(axis=(1, 3))
    from scipy.ndimage import gaussian_filter
    cb = gaussian_filter(cb, 1.0) + rng.normal(0, 0.01, cb.shape)
    cr = gaussian_filter(cr, 1.0) + rng.normal(0, 0.01, cr.shape)
    # Depth: the face plane inside the stack, the wall `wall_gap_m` further away above it.
    dw, dh = depth_size
    Kd = K.copy()
    Kd[0] *= dw / width
    Kd[1] *= dh / height
    U, V = np.meshgrid(np.arange(dw) + 0.5, np.arange(dh) + 0.5)
    fxm, fym, z, on_floor, _ = trace(U, V, Kd)
    beyond = (fym < face.top) | (fxm < 0) | (fxm > face.width)
    if floor_on:
        beyond = (beyond | (fym > face.bottom)) & ~on_floor
    depth = np.where(beyond, z + wall_gap_m, z) + rng.normal(0, depth_noise_m, z.shape)
    conf = np.full(z.shape, 2)
    if bad_depth > 0:
        bad = rng.random(z.shape) < bad_depth
        depth = np.where(bad, depth + rng.uniform(-0.3, 0.8, z.shape), depth)
        conf = np.where(bad, rng.integers(0, 2, z.shape), conf)
    # ROI: project the stack corners plus a margin.
    m = 25.0
    m0, m1 = box_margins
    corners = np.array([[-m, face.top - m0], [face.width + m, face.top - m0], [-m, face.bottom + m1], [face.width + m, face.bottom + m1]])
    corners[:, 0] = corners[:, 0].clip(0, face.width)
    pts = (R @ np.c_[corners / 1000.0, np.zeros(4)].T).T + origin
    px = (K @ (pts / pts[:, 2:3]).T).T
    x0, y0 = px[:, 0].min(), px[:, 1].min()
    x1, y1 = px[:, 0].max(), px[:, 1].max()
    roi = (max(0, x0), max(0, y0), min(width, x1), min(height, y1))
    return Shot(gray=gray, K=K, depth=depth, K_depth=Kd, confidence=conf, R=R, origin=origin, roi=roi, cb=cb, cr=cr)

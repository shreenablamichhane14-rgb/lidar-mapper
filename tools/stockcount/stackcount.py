"""Reference implementation of the sheet stack counter. The app's Swift code
(`ios/Sources/StockCount/`) follows this file step by step; change both together.

Why it works this way (from the physics, not from habit):
- The iPhone LiDAR measures distance well (about 1 cm at 1 m) but sees the world through a
  few hundred laser dots, upsampled to a 256 x 192 depth map. A sheet edge is 2 to 25 mm, far
  below what the LiDAR can separate. So the camera counts and the LiDAR gives the geometry:
  how far the stack face is and how it is tilted. That turns pixels into millimetres, which
  is what tells 12 mm from 18 mm plywood, and it straightens the face so every sheet has the
  same pitch in the image.
- Glass and mirror faces fool the LiDAR (light passes through or bounces), but a stack is
  counted from its EDGE face, which scatters light like any rough surface. If the depth is
  still unusable, the count works anyway: only the thickness reading needs the scale.

Pipeline for one photo:
  1. plane_from_depth  RANSAC plane through LiDAR points inside the region of interest
  2. edge_direction    dominant direction of the sheet edges (structure tensor)
  3. rectify           resample the photo onto the face plane: rows run along the stacking
                       axis at s_y mm per row, columns along the edges at s_x mm per column
  4. analyze_face      per strip: boundary evidence -> sheet pitch (autocorrelation with
                       harmonic support) -> boundary tracking (dynamic programming, one
                       boundary per pitch, missing lines filled) -> sheet slots that look
                       like the typical sheet -> count; strips vote; thickness snaps to the
                       catalog; confidence says how much to trust it.
"""
from __future__ import annotations

import math
import os
import warnings
from dataclasses import dataclass, field

import numpy as np

# Thickness ranges and the usual sizes sold (mm). The app lets the shop edit the catalog.
MATERIALS: dict[str, dict] = {
    "plywood": {"t_min": 2.5, "t_max": 32.0, "catalog": [3, 4, 6, 8, 9, 12, 15, 16, 18, 19, 25]},
    "glass": {"t_min": 1.8, "t_max": 20.0, "catalog": [2, 3, 3.5, 4, 5, 6, 8, 10, 12, 15, 19]},
    "mirror": {"t_min": 1.8, "t_max": 10.0, "catalog": [2, 3, 4, 5, 6, 8]},
    "other": {"t_min": 1.5, "t_max": 40.0, "catalog": []},
}

# Tunables (mirrored in Swift: StackAnalyzer.Tuning).
STRIP_MM = 45.0            # target strip width along the edges
MIN_STRIPS, MAX_STRIPS = 3, 8
VALLEY_SIGMA_PX = 1.0      # scale of the line detector
EDGE_WEIGHT = 0.5          # weight of steps against thin dark lines in the evidence
TRACK_LAMBDA = 30.0        # how strongly boundaries keep the pitch
TRACK_MIN, TRACK_MAX = 0.6, 1.6   # allowed spacing between boundaries, in pitches
KNOWN_LO, KNOWN_HI = 0.80, 1.10   # search band around a thickness the user picked
SLOT_SIMILAR = 0.5         # a slot counts as a sheet above this correlation with the typical sheet
SLOT_WITH_LINES = 0.1      # ... or above this when both of its boundary lines are clearly visible
STRONG_LINE = 0.4          # a boundary is "clearly visible" above this share of the typical seam
END_OUTLIER = 4.0          # robust z-score that drops a pallet board or spacer at a run's end
MIN_RUN = 2                # shortest bundle that counts when there is more than one run
# Logistic weights for a slot being a sheet: bias, then similarity, weaker line, stronger line,
# |log size ratio|, neighbour similarity, brightness/texture/colour z (capped at 8), line
# contrast. Fitted by fit_llr.py on labelled synthetic slots; clipped to +-LLR_CLIP.
LLR_W = (1.18, 0.565, 1.019, 2.207, -10.821, 0.392, -1.272, 0.501)
REF_PERCENTILE = 50.0      # second pass: the clearest half of the first pass's sheets set the scale
LLR_CLIP = 4.0
SWITCH_COST = 4.0          # cost of starting or ending a run of sheets
# A slot just outside a counted run joins it when it looks like the stack's own sheets: the
# stack's last sheet usually meets the floor, a pallet or the wall with a step, not a seam, so
# the slot model (which scores seams) tends to drop it.
END_SIM = 0.8              # pattern correlation with the typical sheet
END_Z = 2.5                # brightness, texture and colour within this robust z of the sheets
END_DEV = 0.15             # |log(size / pitch)|
END_LINE = 0.6             # the seam it shares with the run, relative to the typical seam
EXTEND_ENDS = os.environ.get("STOCK_EXTEND", "1") == "1"
# Texture of a slot: spread of its own profile around a straight line (the high-passed profile
# would carry a neighbouring step, such as the floor under the last sheet, into the slot).
TEX_DETREND = os.environ.get("STOCK_TEX", "detrend") == "detrend"
BODY_TRIM = 0.15           # share of the pitch left out at each end of a slot (the seams)
CANDIDATES = 6             # pitch candidates checked by boundary tracking
CHROMA_FLOOR = 0.012       # smallest colour spread used for colour z-scores (camera noise)
MIN_PITCH_PX = 5.0         # below this the camera cannot separate the sheets reliably
EDGE_SEARCH_PX = 600       # the edge-direction search works on the ROI scaled to this size
EDGE_FINE_STEP_DEG = 0.2   # finest angular step of the edge search (smaller for wide boxes)
EDGE_REFINE_DEG = 2.5      # search this far either side of each histogram peak
# A real stack is not a plane: hand-stacked sheets stick out or sit back by centimetres, and the
# wall behind a stack is usually metres away. (First real photos, 2026-12: a stack at 1.85 m in
# front of a wall at 4.5 m, its top sheets 9 cm proud of the rest.)
DETAIL_FLOOR = 0.02        # plane vote of a depth point with no fine detail on it (a plain wall)
DETAIL_CAP_PCT = 97.0      # detail above this percentile counts no more (a strap, a label)
DETAIL_REACH = 0.02        # a depth point shares the detail found within this share of the box side
FRONT_M = 0.15             # a sheet may stand this far proud of the stack face
BEHIND_M = 0.03            # ... or sit back this far (or the depth tolerance, if that is more)
BEHIND_FAR_M = 0.06        # the widest a sheet may sit back: rows up to here may still be counted
FILL_SEAMS = 3             # a stretch between counted sheets counts when one in this many of its inner seams shows
FILL_COVER = 0.8           # the count is taken to cover the LiDAR face above this share of its slots
MISMATCH_SCORE = 1.5       # a thicker sheet is offered when its edges score this much better
# A hand-built pile is not parallel: one bundle lies at a small angle to the next, so no single
# direction lines up every sheet across the face and the averaged edges smear (first real stack:
# the lower third lay 1.5 degrees off the rest, a sheet and a half over the width). A narrow line
# down the stack still sees every edge, so the stack is also counted along several lines.
VOTE_STRIPS = 12           # lines down the stack that are counted one by one
VOTE_GAP = 2               # the lines overrule the averaged count when they differ by this much
# The guide box only points at the stack. Along the stacking axis the LiDAR finds where the stack
# starts and ends, up to STACK_REACH box heights beyond the box (both first real photos had the
# stack's lowest sheets under the box).
STACK_REACH = 1.0
STACK_STEP_MM = 2.0        # row spacing of the search for the stack's ends
STACK_JOIN_MM = 30.0       # rows off the stack no longer than this do not end it (a LiDAR hole)
STACK_MARGIN_MM = 40.0     # background kept beyond each end of the stack found
STACK_MIN_MM = 15.0        # shorter than this is no stack
STACK_RAGGED_MM = 60.0     # a ragged end reaches at most this far past the rows that are surely stack
END_SEEN_MM = 10.0         # this much past an end must be in the picture, and off the plane, for the end to be seen
END_ROWS = 3               # rows at each end of the face that must be off the stack for it to be seen whole
STACK_INSIDE = 0.5         # the stack found is taken whole when at least this share of it lies in the box
PLANE_MAX_TILT_DEG = 60.0  # a face seen flatter than this cannot be counted: a floor, a shelf or the top of the pile is not taken for it
TILT_WARN_DEG = 40.0       # beyond this the sheet edges are seen from the side: say so, and never high
AIR_MAX = 0.07             # sheets lying on each other leave up to this much air (share of the height)
HEIGHT_SLACK = 1           # the count may leave the range the height gives by this many sheets


@dataclass
class Slot:
    start: float                     # row of the boundary above the slot
    end: float                       # row of the boundary below it
    similarity: float                # correlation with the typical sheet
    strong_start: bool               # the boundary line is clearly visible
    strong_end: bool
    valid: bool                      # inside the stack face (depth check), when known
    sheet: bool = False              # counted as a sheet
    bridged: bool = False            # counted although it looked unlike a sheet (between two sheets)


@dataclass
class StripResult:
    count: int
    runs: list[tuple[int, int]]      # (first slot, last slot) of every counted bundle
    beats: list[float]
    slots: list[Slot]
    filled: int = 0                  # slots counted from the LiDAR face (fill_stack)


@dataclass
class FaceResult:
    count: int
    bundle_counts: list[int]
    pitch_px: float
    thickness_mm: float
    snapped_mm: float | None
    confidence: str
    reasons: list[str]
    strips: list[StripResult]
    periodicity: float
    agreement: float
    height_mm: float
    sheets: list[tuple[float, float]]    # (start, end) rows of every counted sheet, consensus strip
    best_strip: int
    strip_cols: list[tuple[int, int]]
    candidates: list[tuple[float, float]] = field(default_factory=list)   # (pitch mm, score)
    alternatives: list[tuple[float, int]] = field(default_factory=list)   # (thickness mm, count)
    filled: int = 0                      # sheets counted from the LiDAR face, not from their look
    looks_like_mm: float | None = None   # a catalog thickness the edges fit better than the chosen one
    line_counts: list[int] = field(default_factory=list)   # the count along each narrow line
    by_lines: bool = False               # the lines overruled the averaged count
    fused_count: int = 0                 # the count on the averaged edges, before the lines


# ---------------------------------------------------------------------------------------------
# 1-D helpers

def gaussian_kernel(sigma: float) -> np.ndarray:
    r = max(1, int(math.ceil(3 * sigma)))
    x = np.arange(-r, r + 1, dtype=np.float64)
    k = np.exp(-0.5 * (x / sigma) ** 2)
    return k / k.sum()


def smooth(p: np.ndarray, sigma: float) -> np.ndarray:
    if sigma <= 0:
        return p.astype(np.float64).copy()
    k = gaussian_kernel(sigma)
    r = len(k) // 2
    if len(p) <= r:
        return p.astype(np.float64).copy()
    pp = np.pad(p.astype(np.float64), r, mode="reflect")
    return np.convolve(pp, k, mode="valid")


def evidence(p: np.ndarray, sigma: float = VALLEY_SIGMA_PX) -> np.ndarray:
    """Boundary evidence along a profile: thin dark lines (seams between sheets, V grooves
    between glass edges, mirror backing) plus steps (a light sheet next to a dark one).
    Non-negative, unit mean."""
    ps = smooth(p, sigma)
    d2 = np.zeros_like(ps)
    d2[1:-1] = ps[:-2] - 2 * ps[1:-1] + ps[2:]
    valley = np.maximum(d2, 0)
    g = np.zeros_like(ps)
    g[1:-1] = np.abs(ps[2:] - ps[:-2]) / 2
    v = valley / (valley.mean() + 1e-12)
    e = g / (g.mean() + 1e-12)
    out = v + EDGE_WEIGHT * e
    return out / (out.mean() + 1e-12)


def autocorr(e: np.ndarray, max_lag: int) -> np.ndarray:
    x = e - e.mean()
    denom = float(np.dot(x, x)) + 1e-12
    n = len(x)
    max_lag = max(1, min(max_lag, n - 1))
    r = np.zeros(max_lag + 1)
    for lag in range(max_lag + 1):
        r[lag] = float(np.dot(x[: n - lag], x[lag:])) / denom
    return r


def interp(r: np.ndarray, x: float) -> float:
    if x < 0 or x > len(r) - 1:
        return 0.0
    i = int(x)
    f = x - i
    if i + 1 >= len(r):
        return float(r[i])
    return float(r[i] * (1 - f) + r[i + 1] * f)


def pitch_candidates(acf: np.ndarray, lag_lo: float, lag_hi: float, n: int) -> list[tuple[float, float, float]]:
    """Local maxima of the autocorrelation inside [lag_lo, lag_hi], refined to sub-pixel and
    scored by harmonic support (a true pitch repeats at 2x, 3x, 4x). (lag, score, height)."""
    lo = max(2, int(math.floor(lag_lo)))
    hi = min(len(acf) - 2, int(math.ceil(lag_hi)))
    out: list[tuple[float, float, float]] = []
    for lag in range(lo, hi + 1):
        if acf[lag] >= acf[lag - 1] and acf[lag] >= acf[lag + 1] and acf[lag] > 0:
            a, b, c = acf[lag - 1], acf[lag], acf[lag + 1]
            den = a - 2 * b + c
            off = 0.5 * (a - c) / den if abs(den) > 1e-12 else 0.0
            L = lag + max(-0.5, min(0.5, off))
            score = weight = 0.0
            for m in range(1, 5):
                if m * L > min(len(acf) - 1, n / 2):
                    break
                score += interp(acf, m * L) / math.sqrt(m)
                weight += 1 / math.sqrt(m)
            if weight > 0:
                out.append((L, score / weight, interp(acf, L)))
    out.sort(key=lambda c: -c[1])
    return out


def track_boundaries(o: np.ndarray, pitch: float, lam: float = TRACK_LAMBDA) -> list[int]:
    """One boundary per pitch along the whole profile, placed on strong evidence (dynamic
    programming as in Ellis 2007 beat tracking). Spacing may stretch from TRACK_MIN to
    TRACK_MAX pitches; a hidden line is bridged by a boundary on weak evidence."""
    n = len(o)
    C = o.astype(np.float64).copy()
    P = np.full(n, -1, dtype=np.int64)
    lo_off = max(1, int(round(TRACK_MIN * pitch)))
    hi_off = max(lo_off, int(round(TRACK_MAX * pitch)))
    offs = np.arange(lo_off, hi_off + 1)
    pen = lam * np.log(offs / pitch) ** 2
    for y in range(lo_off, n):
        ps = y - offs
        ok = ps >= 0
        cand = C[ps[ok]] - pen[ok]
        k = int(np.argmax(cand))
        C[y] = o[y] + cand[k]
        P[y] = ps[ok][k]
    tail = max(1, min(n, int(round(pitch))))
    end = int(np.argmax(C[n - tail:])) + n - tail
    beats = [end]
    while P[beats[-1]] >= 0:
        beats.append(int(P[beats[-1]]))
    beats.reverse()
    return beats


def salience(o: np.ndarray, beats: list[int]) -> np.ndarray:
    return np.array([o[max(0, b - 1):b + 2].max() for b in beats]) if beats else np.zeros(0)


def interior_peaks(o: np.ndarray, beats: list[int]) -> np.ndarray:
    out = []
    for a, b in zip(beats[:-1], beats[1:]):
        m = int(math.ceil(0.2 * (b - a)))
        seg = o[a + m + 1:b - m]
        out.append(seg.max() if len(seg) else 0.0)
    return np.array(out)


def boundary_contrast(o: np.ndarray, beats: list[int]) -> float:
    """How much stronger the tracked boundaries are than the strongest line inside the sheets.
    A sheet boundary is the strongest line in each repeat: at the true pitch every boundary is
    a seam (high), at half the pitch half of them sit on ply lines (low), at twice the pitch
    every other seam sits inside a slot (interior high)."""
    if len(beats) < 4:
        return 0.0
    sal = salience(o, beats)
    inner = interior_peaks(o, beats)
    return float(np.percentile(sal, 25) / (np.percentile(inner, 75) + 1e-9))


def _corr_rows(rows: np.ndarray, t: np.ndarray) -> np.ndarray:
    tc = t - t.mean()
    tn = np.sqrt((tc * tc).sum()) + 1e-12
    rc = rows - rows.mean(axis=1, keepdims=True)
    rn = np.sqrt((rc * rc).sum(axis=1)) + 1e-12
    return (rc @ tc) / (rn * tn)


def slot_matrix(p: np.ndarray, beats: list[float], length: int) -> np.ndarray:
    segs = []
    grid = np.arange(len(p))
    for a, b in zip(beats[:-1], beats[1:]):
        xs = a + (np.arange(length) + 0.5) * (b - a) / length
        segs.append(np.interp(xs, grid, p))
    return np.array(segs) if segs else np.zeros((0, length))


def _runs(flags: list[bool]) -> list[tuple[int, int]]:
    runs, i, n = [], 0, len(flags)
    while i < n:
        if flags[i]:
            j = i
            while j + 1 < n and flags[j + 1]:
                j += 1
            runs.append((i, j))
            i = j + 1
        else:
            i += 1
    return runs


def strip_offset(ref: np.ndarray, e: np.ndarray, max_shift: int) -> int:
    """Shift (rows) that best aligns evidence `e` with `ref` (lines tilt a little across the face)."""
    n = len(ref)
    best, best_s = -1e18, 0
    for sft in range(-max_shift, max_shift + 1):
        a0, a1 = max(0, sft), min(n, n + sft)
        v = float(np.dot(ref[a0:a1], e[a0 - sft:a1 - sft]))
        if v > best:
            best, best_s = v, sft
    return best_s


def slot_features(p: np.ndarray, o: np.ndarray, beats: np.ndarray, pitch: float,
                  chroma: tuple[np.ndarray, np.ndarray] | None = None,
                  ref: np.ndarray | None = None) -> dict:
    """Features of every slot between consecutive boundaries in one strip, each measured against
    the stack's own sheets: `ref` marks the slots taken as clear sheets (from a first pass); without
    it, slots bounded by two clearly visible lines stand in.
      sim  correlation with the typical sheet (template)
      rel  boundary line strength relative to the typical seam (per boundary)
      con  how much the slot's boundary lines stand out over the strongest line inside it
      nb   similarity to the slot next to it
      z    brightness, texture and colour against the reference sheets (robust z, worst of all)"""
    n = len(p)
    m = len(beats) - 1
    length = max(8, int(round(pitch)))
    hp = p - smooth(p, 3 * pitch)
    b = np.clip(beats, 0, n - 1)
    bi = [int(round(x)) for x in b]
    segs = slot_matrix(hp, [float(x) for x in b], length)
    centered = segs - segs.mean(axis=1, keepdims=True)
    sal = salience(o, bi)
    inner = interior_peaks(o, bi)
    use_ref = ref is not None and int(np.sum(ref)) >= 3
    if use_ref:
        edges = np.zeros(m + 1, dtype=bool)
        edges[:-1] |= ref
        edges[1:] |= ref
        seam = float(np.median(sal[edges]))
    else:
        top = np.sort(sal)[len(sal) // 2:]
        seam = float(np.median(top)) if len(top) else 1.0
    rel = sal / (seam + 1e-9)
    strong = rel >= STRONG_LINE
    seed = np.array([strong[i] and strong[i + 1] for i in range(m)])
    base = ref if use_ref else seed
    template = np.median(centered[base], axis=0) if base.sum() >= 3 else np.median(centered, axis=0)
    sims = _corr_rows(centered, template)
    if not use_ref:
        good = sims >= np.percentile(sims, 50)
        if good.sum() >= 3:
            template = np.median(centered[good], axis=0)
            sims = _corr_rows(centered, template)
    lo_line = np.minimum(sal[:-1], sal[1:])
    con = np.clip(np.log((lo_line + 0.05) / (inner + 0.05)), -3.0, 3.0)
    # Brightness, texture and colour of each sheet's body: the seam rows are left out (the
    # outer seam of the stack's last sheet is the floor or the wall, not a seam).
    trim = max(1, int(round(BODY_TRIM * pitch))) if TEX_DETREND else 0

    def body(i: int) -> slice:
        a, b = bi[i] + trim, bi[i + 1] + 1 - trim
        return slice(a, b) if b - a >= 2 else slice(bi[i], bi[i + 1] + 1)

    means = np.array([p[body(i)].mean() for i in range(m)])
    if TEX_DETREND:
        tex = np.array([_detrended_std(p[body(i)]) for i in range(m)])
    else:
        tex = np.array([hp[bi[i]:bi[i + 1] + 1].std() for i in range(m)])
    nrm = centered / (np.sqrt((centered * centered).sum(axis=1, keepdims=True)) + 1e-12)
    pair = (nrm[:-1] * nrm[1:]).sum(axis=1) if m > 1 else np.zeros(0)
    nb = np.full(m, -1.0)
    if len(pair):
        nb[:-1] = np.maximum(nb[:-1], pair)
        nb[1:] = np.maximum(nb[1:], pair)
    zref = base if base.sum() >= 3 else np.ones(m, dtype=bool)

    def robust_z(x: np.ndarray, floor: float) -> np.ndarray:
        med = float(np.median(x[zref]))
        mad = float(np.median(np.abs(x[zref] - med))) * 1.4826 + floor
        return np.abs(x - med) / mad

    z = np.maximum(robust_z(means, 0.01), robust_z(tex, 0.003))
    if chroma is not None:
        for ch in chroma:
            cm = np.array([ch[body(i)].mean() for i in range(m)])
            z = np.maximum(z, robust_z(cm, CHROMA_FLOOR))
    return {"sim": sims, "rel": rel, "strong": strong, "con": con, "mean": means, "tex": tex, "nb": nb, "z": z}


def _detrended_std(x: np.ndarray) -> float:
    """Standard deviation of x around its least-squares straight line."""
    n = len(x)
    if n < 3:
        return float(np.std(x)) if n else 0.0
    t = np.arange(n, dtype=float) - (n - 1) / 2
    slope = float((t * (x - x.mean())).sum() / (t * t).sum())
    return float(np.std(x - x.mean() - slope * t))


def feature_matrix(f: dict, size_ratio: np.ndarray) -> np.ndarray:
    """Rows = slots, columns = the inputs of the slot model (see LLR_W)."""
    rel = np.minimum(f["rel"], 2.0)
    lo = np.minimum(rel[:-1], rel[1:])
    hi = np.maximum(rel[:-1], rel[1:])
    dev = np.abs(np.log(np.maximum(size_ratio, 1e-3)))
    return np.stack([f["sim"], lo, hi, dev, f["nb"], np.minimum(f["z"], 8.0), f["con"]], axis=1)


def slot_llr(f: dict, size_ratio: np.ndarray) -> np.ndarray:
    """Log-likelihood ratio (sheet vs not) of every slot from one strip: a logistic model whose
    weights were fitted on labelled synthetic slots (tools/stockcount/fit_llr.py)."""
    x = LLR_W[0] + feature_matrix(f, size_ratio) @ np.array(LLR_W[1:])
    return np.clip(x, -LLR_CLIP, LLR_CLIP)


def viterbi_sheets(llr: np.ndarray, switch_cost: float) -> np.ndarray:
    """Most likely sheet / not-sheet labelling of a slot sequence: emission = llr for 'sheet',
    0 for 'not'; every change of state costs `switch_cost`. Long runs win over flickers."""
    n = len(llr)
    if n == 0:
        return np.zeros(0, dtype=bool)
    score = np.zeros((n, 2))
    back = np.zeros((n, 2), dtype=np.int8)
    score[0] = [0.0, llr[0]]
    for i in range(1, n):
        for st in (0, 1):
            em = llr[i] if st == 1 else 0.0
            stay = score[i - 1, st]
            move = score[i - 1, 1 - st] - switch_cost
            if stay >= move:
                score[i, st], back[i, st] = stay + em, st
            else:
                score[i, st], back[i, st] = move + em, 1 - st
    out = np.zeros(n, dtype=bool)
    st = int(np.argmax(score[-1]))
    for i in range(n - 1, -1, -1):
        out[i] = st == 1
        st = back[i, st]
    return out


@dataclass
class Fused:
    beats: np.ndarray
    offsets: list[int]
    feats: list[dict]
    size_ratio: np.ndarray
    fused: np.ndarray
    labels: np.ndarray
    ref: np.ndarray | None
    filled: int = 0


def _shift(e: np.ndarray, off: int) -> np.ndarray:
    n = len(e)
    sh = np.zeros(n)
    if off >= 0:
        sh[off:] = e[:n - off] if off else e
    else:
        sh[:n + off] = e[-off:]
    return sh


def fuse_slots(profiles: list[np.ndarray], pitch: float, valid: np.ndarray | None = None,
               chroma_profiles: list[tuple[np.ndarray, np.ndarray]] | None = None,
               stack_rows: np.ndarray | None = None) -> Fused | None:
    """Align the strips, track one set of boundaries on the averaged evidence, then label the
    slots in two passes: the first finds the clearest sheets, the second measures every slot
    against them (the stack calibrates itself, so a busy wall or pallet cannot set the scale)."""
    evs = [evidence(p) for p in profiles]
    ref_i = len(evs) // 2
    max_shift = max(1, int(round(0.5 * pitch)))
    offs = [strip_offset(evs[ref_i], e, max_shift) for e in evs]
    o_avg = np.mean([_shift(e, off) for e, off in zip(evs, offs)], axis=0)
    beats = np.array(track_boundaries(o_avg, pitch), dtype=float)
    if len(beats) < 3:
        return None
    size_ratio = np.diff(beats) / pitch
    vmask = None
    if valid is not None:
        mids = ((beats[:-1] + beats[1:]) / 2).astype(int).clip(0, len(valid) - 1)
        vmask = valid[mids]

    def run_pass(ref):
        feats = []
        for k, (p, e, off) in enumerate(zip(profiles, evs, offs)):
            ch = chroma_profiles[k] if chroma_profiles is not None else None
            feats.append(slot_features(p, e, beats - off, pitch, ch, ref))
        fused = np.median(np.array([slot_llr(f, size_ratio) for f in feats]), axis=0)
        if vmask is not None:
            fused = np.where(vmask, fused, -10.0)
        return feats, fused, viterbi_sheets(fused, SWITCH_COST)

    feats, fused, labels = run_pass(None)
    ref = None
    if labels.sum() >= 4:
        cut = np.percentile(fused[labels], REF_PERCENTILE)
        ref = labels & (fused >= cut)
        if ref.sum() >= 3:
            feats, fused, labels = run_pass(ref)
    if EXTEND_ENDS:
        labels = extend_ends(labels, feats, size_ratio, vmask)
    filled = 0
    if stack_rows is not None and len(stack_rows) == len(profiles[0]):
        on = slots_on_stack(beats, stack_rows)
        strong = np.mean(np.array([f["strong"] for f in feats]), axis=0) >= 0.5
        grown = fill_stack(labels, strong, on)
        filled = int(grown.sum() - labels.sum())
        labels = grown
    return Fused(beats, offs, feats, size_ratio, fused, labels, ref, filled)


def slots_on_stack(beats: np.ndarray, stack_rows: np.ndarray) -> np.ndarray:
    """Per slot: at least half of its rows lie on the stack according to the LiDAR."""
    n = len(stack_rows)
    cum = np.concatenate([[0], np.cumsum(stack_rows.astype(np.int64))])
    out = np.zeros(len(beats) - 1, dtype=bool)
    for i in range(len(beats) - 1):
        a = int(min(max(round(float(beats[i])), 0), n))
        b = int(min(max(round(float(beats[i + 1])), a + 1), n))
        out[i] = b > a and (cum[b] - cum[a]) * 2 >= (b - a)
    return out


def fill_stack(labels: np.ndarray, strong: np.ndarray, on: np.ndarray) -> np.ndarray:
    """What the LiDAR adds to the camera's count. A real stack is messy: sheets sit back in the
    shadow of the sheet above or stand proud of the rest, and such a slot looks nothing like the
    clear sheets, so the slot model drops it. But between two sheets of one stack there is only
    more stack. When the counted sheets cover less than FILL_COVER of the slots the LiDAR puts on
    the stack:
      1. between the first and the last counted sheet, a stretch of slots on the stack counts
         when seams show in it (one inner boundary in FILL_SEAMS, or a single slot). Sheets in
         shadow still show most of their seams (first real stack: 19 of 24 sheets were dropped
         by their look, with 12 of their 17 inner seams clear). A spacer between two bundles
         shows none;
      2. from each end the count goes on over the slots on the stack, as far as the outermost
         two neighbours that show both their seams (sheets again, so all between is stack), and
         from there across one hidden seam at a time. It never ends on a slot whose outer seam
         is not clear: a floor, a batten or a beam flush with the face has no seams. And only
         toward an end the LiDAR sees: where the face plane runs on to the edge of the picture
         (a pallet or another stack flush with this one) nothing says where this stack stops,
         and the camera's own count stands.
    `strong` has one flag per boundary, `on` one per slot."""
    m = len(labels)
    idx = np.flatnonzero(on)
    if m == 0 or len(idx) == 0 or not labels.any():
        return labels
    a, b = int(idx[0]), int(idx[-1])
    if labels[a:b + 1].sum() >= FILL_COVER * (b - a + 1):
        return labels
    out = labels.copy()
    counted = np.flatnonzero(labels)
    first, last = int(counted[0]), int(counted[-1])
    j = first
    while j <= last:
        if labels[j] or not on[j]:
            j += 1
            continue
        e = j
        while e + 1 <= last and on[e + 1] and not labels[e + 1]:
            e += 1
        inner = strong[j + 1:e + 1]
        if FILL_SEAMS * int(inner.sum()) >= len(inner):
            out[j:e + 1] = True
        j = e + 1

    def walk(j: int, step: int) -> None:
        stretch: list[int] = []
        while 0 <= j < m and on[j]:
            stretch.append(j)
            j += step
        if not 0 <= j < m:
            return
        outer = [bool(strong[t + 1] if step > 0 else strong[t]) for t in stretch]
        both = [bool(strong[t] and strong[t + 1]) for t in stretch]
        reach = -1
        for k in range(len(stretch) - 1):
            if both[k] and both[k + 1]:
                reach = k + 1
        k = reach + 1
        while k < len(stretch):
            if outer[k]:
                reach, k = k, k + 1
            elif k + 1 < len(stretch) and outer[k + 1]:
                reach, k = k + 1, k + 2
            else:
                break
        for t in stretch[:reach + 1]:
            out[t] = True

    walk(first - 1, -1)
    walk(last + 1, 1)
    return out


def extend_ends(labels: np.ndarray, feats: list[dict], size_ratio: np.ndarray,
                vmask: np.ndarray | None) -> np.ndarray:
    """Adds the slot just outside each end of every counted run when it matches the stack's own
    sheets (pattern, size, brightness, texture, colour) and shares a clear seam with the run.
    One slot per end at most, so the run cannot creep into a look-alike pallet or wall."""
    m = len(labels)
    if m == 0 or not labels.any():
        return labels
    sims = np.median(np.array([f["sim"] for f in feats]), axis=0)
    z = np.median(np.array([f["z"] for f in feats]), axis=0)
    rel = np.median(np.array([f["rel"] for f in feats]), axis=0)
    dev = np.abs(np.log(np.maximum(size_ratio, 1e-6)))
    out = labels.copy()

    def fits(j: int, shared: int) -> bool:
        return (0 <= j < m and not labels[j] and (vmask is None or bool(vmask[j]))
                and sims[j] >= END_SIM and z[j] <= END_Z and dev[j] <= END_DEV and rel[shared] >= END_LINE)

    for a, b in _runs(list(labels)):
        if fits(b + 1, b + 1):
            out[b + 1] = True
        if fits(a - 1, a):
            out[a - 1] = True
    return out


def count_fused(profiles: list[np.ndarray], pitch: float, valid: np.ndarray | None = None,
                chroma_profiles: list[tuple[np.ndarray, np.ndarray]] | None = None,
                stack_rows: np.ndarray | None = None) -> tuple[StripResult, list[float], np.ndarray]:
    """Count with all strips at once (median of the per-strip slot scores, so a strip under a
    strap or a printed mark cannot outvote the rest). Returns the result, per-strip offsets and
    the fused per-slot score."""
    fz = fuse_slots(profiles, pitch, valid, chroma_profiles, stack_rows)
    if fz is None:
        return StripResult(0, [], [], []), [], np.zeros(0)
    beats, labels, fused = fz.beats, fz.labels, fz.fused
    sims = np.median(np.array([f["sim"] for f in fz.feats]), axis=0)
    strong = np.mean(np.array([f["strong"] for f in fz.feats]), axis=0) >= 0.5
    slots = []
    for i in range(len(beats) - 1):
        mid = int((beats[i] + beats[i + 1]) // 2)
        ok = True if valid is None else bool(valid[min(mid, len(valid) - 1)])
        slots.append(Slot(start=float(beats[i]), end=float(beats[i + 1]), similarity=float(sims[i]),
                          strong_start=bool(strong[i]), strong_end=bool(strong[i + 1]), valid=ok,
                          sheet=bool(labels[i]), bridged=bool(labels[i] and fused[i] < 0)))
    runs = [r for r in _runs(list(labels)) if r[1] - r[0] + 1 >= MIN_RUN]
    if not runs:
        runs = _runs(list(labels))[:1]
    counted = set(i for a, b in runs for i in range(a, b + 1))
    for i, sl in enumerate(slots):
        sl.sheet = i in counted
    count = sum(b - a + 1 for a, b in runs)
    res = StripResult(count=count, runs=runs, beats=[float(x) for x in beats], slots=slots)
    res.filled = fz.filled
    return res, [float(x) for x in fz.offsets], fused


def vote_columns(w: int, s_x: float) -> list[tuple[int, int]]:
    """Column ranges of the lines counted one by one: up to VOTE_STRIPS of them spread over the
    face, each no wider than STRIP_MM, so a sheet that slopes across the face stays sharp."""
    k = int(np.clip(round(w * s_x / STRIP_MM), MIN_STRIPS, VOTE_STRIPS))
    k = max(1, min(k, max(1, w // 4)))
    half = max(2, int(round(STRIP_MM / s_x / 2)))
    cols = []
    for i in range(k):
        a, b = int(i * w / k), int((i + 1) * w / k)
        mid = (a + b) // 2
        cols.append((max(a, mid - half), min(b, mid + half)))
    return cols


def line_vote(counts: list[int]) -> tuple[int, int] | None:
    """The count most lines agree on within one sheet, and how many lines agree. None when fewer
    than half of the lines (or fewer than three) do. Ties go to the count more lines give
    exactly, then to the smaller count."""
    best = None
    for n in sorted(set(c for c in counts if c > 0)):
        near = sum(1 for c in counts if abs(c - n) <= 1)
        exact = sum(1 for c in counts if c == n)
        if best is None or (near, exact) > (best[1], best[2]):
            best = (n, near, exact)
    if best is None or best[1] < max(3, (len(counts) + 1) // 2):
        return None
    return best[0], best[1]


def robust_profile(block: np.ndarray) -> np.ndarray:
    """Interquartile mean of every row: a strap or a printed mark over part of a strip does not
    pull the profile."""
    w = block.shape[1]
    if w < 4:
        return block.mean(axis=1)
    srt = np.sort(block, axis=1)
    a, b = w // 4, w - w // 4
    return srt[:, a:b].mean(axis=1)


def face_span(valid: np.ndarray | None, h: int) -> tuple[int, int] | None:
    """The rows from the first to the last one on the stack face (LiDAR), end exclusive."""
    if valid is None or len(valid) != h:
        return None
    idx = np.flatnonzero(valid)
    if len(idx) == 0:
        return None
    return int(idx[0]), int(idx[-1]) + 1


def snap_thickness(t_mm: float, catalog: list[float], tolerance: float = 0.12) -> float | None:
    if not catalog:
        return None
    best = min(catalog, key=lambda c: abs(c - t_mm) / c)
    return float(best) if abs(best - t_mm) / best <= tolerance else None


def periodicity_at(profiles: list[np.ndarray], pitch: float, lag_hi: float, h: int) -> float:
    """Autocorrelation of the boundary evidence at `pitch` over the whole picture, the same
    number choose_pitch reports for its pick when it sees the whole picture."""
    evs = [evidence(p) for p in profiles]
    max_lag = int(min(h - 2, math.ceil(lag_hi * 4.5) + 2))
    acf = np.mean([autocorr(e, max_lag) for e in evs], axis=0)
    return float(max(0.0, interp(acf, pitch)))


def choose_pitch(profiles: list[np.ndarray], lag_lo: float, lag_hi: float, h: int,
                 catalog_px: list[float] | None = None) -> tuple[float, float, list[tuple[float, float, float]]]:
    """Pick the sheet pitch: autocorrelation candidates, each checked by tracking boundaries
    and measuring boundary contrast. Returns (pitch, periodicity, scored candidates)."""
    evs = [evidence(p) for p in profiles]
    max_lag = int(min(h - 2, math.ceil(lag_hi * 4.5) + 2))
    acf = np.mean([autocorr(e, max_lag) for e in evs], axis=0)
    cands = pitch_candidates(acf, lag_lo, lag_hi, h)[:CANDIDATES]
    if catalog_px:
        # Usual thicknesses come first: add the catalog sizes as candidates too.
        for c in catalog_px:
            if lag_lo <= c <= lag_hi and all(abs(c - L) > 0.06 * c for L, _, _ in cands):
                cands.append((c, interp(acf, c), interp(acf, c)))
    scored = []
    for L, harm, height in cands:
        if L < 2:
            continue
        contrasts = []
        for e in evs:
            beats = track_boundaries(e, L)
            contrasts.append(boundary_contrast(e, beats))
        R = float(np.median(contrasts))
        scored.append((L, max(harm, 0.0) * min(R, 6.0), height))
    if not scored:
        return 0.0, 0.0, []
    scored.sort(key=lambda c: -c[1])
    return scored[0][0], float(max(0.0, scored[0][2])), scored


def analyze_face(face: np.ndarray, s_y: float, s_x: float, material: str = "plywood",
                 known_t: float | None = None, catalog: list[float] | None = None,
                 valid: np.ndarray | None = None,
                 chroma: tuple[np.ndarray, np.ndarray] | None = None,
                 pitch_rows: np.ndarray | None = None,
                 stack_rows: np.ndarray | None = None) -> FaceResult:
    """Count the sheets in a rectified face image (rows along the stacking axis). `valid`
    marks rows that lie on the stack face (from LiDAR); rows off the face are never counted.
    `pitch_rows` marks rows known tightly to be stack face: the sheet pitch is chosen from the
    first to the last of them (None: from the whole picture). `stack_rows` marks the rows the
    LiDAR puts on the stack, not widened: where the count covers little of them, sheets in
    shadow are counted from them (fill_stack)."""
    spec = MATERIALS.get(material, MATERIALS["other"])
    catalog = list(spec["catalog"] if catalog is None else catalog)
    if np.isnan(face).any():
        face = np.where(np.isfinite(face), face, np.nanmean(face))
    h, w = face.shape
    # What the LiDAR adds (sheets counted from its face, the count along single lines) holds
    # only for a stack it sees whole: both ends. Where the face plane runs on to the edge of the
    # picture, what lies on it is not all stack (a pallet, the next stack), and a fill or a line
    # counts that too (first benchmark: 5 mirror sheets came out as 37).
    if stack_rows is not None and not (len(stack_rows) == h and h > 2 * END_ROWS and stack_rows.any()
                                       and not stack_rows[:END_ROWS].any() and not stack_rows[-END_ROWS:].any()):
        stack_rows = None
    k = int(np.clip(round(w * s_x / STRIP_MM), MIN_STRIPS, MAX_STRIPS))
    k = max(1, min(k, max(1, w // 4)))
    cols = [(int(i * w / k), int((i + 1) * w / k)) for i in range(k)]
    profiles = [robust_profile(face[:, a:b]) for a, b in cols]
    chroma_profiles = None
    if chroma is not None:
        cb, cr = chroma
        chroma_profiles = [(robust_profile(np.nan_to_num(cb[:, a:b])), robust_profile(np.nan_to_num(cr[:, a:b]))) for a, b in cols]
    reasons: list[str] = []

    if known_t:
        lag_lo, lag_hi = KNOWN_LO * known_t / s_y, KNOWN_HI * known_t / s_y
        cat_px = [known_t / s_y]
    else:
        lag_lo, lag_hi = spec["t_min"] / s_y, spec["t_max"] / s_y
        cat_px = [c / s_y for c in catalog]
    lag_hi = min(lag_hi, h / 3)
    if lag_hi <= max(2.0, lag_lo):
        return FaceResult(0, [], 0, 0, None, "none", ["The stack is too short in this picture."], [], 0, 0, 0, [], -1, cols)
    # The pitch comes from the stack face alone when the LiDAR marked it: the wall above and
    # the floor below have no seams, so tracking boundaries through them makes the true pitch
    # look weak, and their edges can win (a short stack in a tall picture read as 4 thick
    # sheets in place of 14 thin ones). At least three sheets must fit in the span.
    pitch_profiles, h_p, lag_hi_p = profiles, h, lag_hi
    span = face_span(pitch_rows, h)
    if span is not None and span[1] - span[0] < h:
        n_span = span[1] - span[0]
        if min(lag_hi, n_span / 3) > max(2.0, lag_lo):
            pitch_profiles = [p[span[0]:span[1]] for p in profiles]
            h_p, lag_hi_p = n_span, min(lag_hi, n_span / 3)
    pitch, periodicity, scored = choose_pitch(pitch_profiles, lag_lo, lag_hi_p, h_p, cat_px)
    if pitch > 0 and pitch_profiles is not profiles:
        # Confidence stays on its old footing, the whole picture: on the face rows alone the
        # plies of plywood look as regular as sheets and wrong counts came out "high".
        periodicity = periodicity_at(profiles, pitch, lag_hi, h)
    if pitch <= 0 and known_t:
        pitch, periodicity = known_t / s_y, 0.0
    if pitch <= 0:
        return FaceResult(0, [], 0, 0, None, "none", ["No repeating sheet edges found. Point at the side of the stack where the sheet edges show."],
                          [], 0, 0, 0, [], -1, cols)

    fused_res, offsets, fused = count_fused(profiles, pitch, valid, chroma_profiles, stack_rows)
    fused_count = fused_res.count
    # The same stack counted along narrow lines, one at a time. When the lines agree with each
    # other and not with the averaged count, the sheets do not lie straight across the face and
    # the lines are right: the count and the marks come from the middle line that gives it.
    # Only where the LiDAR marks the stack: a narrow line sees little, and with nothing to hold
    # it to the stack it counts the wall and the floor (5 mirror sheets came out as 34).
    line_counts: list[int] = []
    by_lines = None
    if stack_rows is not None and len(stack_rows) == h:
        vcols = vote_columns(w, s_x)
        lines = []
        for a_, b_ in vcols:
            ch = None
            if chroma is not None:
                ch = [(robust_profile(np.nan_to_num(chroma[0][:, a_:b_])), robust_profile(np.nan_to_num(chroma[1][:, a_:b_])))]
            lines.append(count_fused([robust_profile(face[:, a_:b_])], pitch, valid, ch, stack_rows))
        line_counts = [r.count for r, _, _ in lines]
        vote = line_vote(line_counts)
        if vote is not None and abs(vote[0] - fused_res.count) >= VOTE_GAP:
            picks = [i for i, c in enumerate(line_counts) if c == vote[0]]
            i_best = min(picks, key=lambda i: (abs(i - (len(lines) - 1) / 2), i))
            fused_res, offsets, fused = lines[i_best]
            cols = [vcols[i_best]]
            by_lines = (vote[1], len(lines))
    strips = [fused_res]
    consensus = fused_res.count
    if consensus == 0:
        return FaceResult(0, [], pitch, pitch * s_y, None, "none", ["The sheet edges were too faint to count."], strips, periodicity, 0, 0, [], -1, cols)
    best_strip = 0
    best = fused_res
    sheets = [(sl.start, sl.end) for a_, b_ in best.runs for sl in best.slots[a_:b_ + 1]]
    bundle_counts = [b_ - a_ + 1 for a_, b_ in best.runs]
    lengths = np.array([e - s_ for s_, e in sheets]) if sheets else np.array([pitch])
    pitch_mm = float(np.mean(lengths)) * s_y if len(sheets) >= 3 else float(np.median(lengths)) * s_y
    snapped = known_t if known_t else snap_thickness(pitch_mm, catalog)
    height_mm = (sheets[-1][1] - sheets[0][0]) * s_y if sheets else 0.0
    counted_scores = np.array([fused[i] for a_, b_ in best.runs for i in range(a_, b_ + 1)])
    doubtful = int(np.sum(counted_scores < 1.0)) if len(counted_scores) else 0
    near_miss = int(sum(1 for i, sl in enumerate(best.slots) if not sl.sheet and fused[i] > -1.0
                        and any(abs(i - a_) <= 2 or abs(i - b_) <= 2 for a_, b_ in best.runs)))
    agreement = 1.0 - min(1.0, (doubtful + near_miss) / max(1, consensus))

    alternatives = []
    for L, sc_, _ in scored[1:3]:
        if sc_ > 0.5 * scored[0][1] and abs(L - pitch) > 0.15 * pitch:
            alt, _, _ = count_fused(profiles, L, valid, chroma_profiles, stack_rows)
            if alt.count > 0:
                alternatives.append((L * s_y, alt.count))
    # A thickness was chosen, but do the edges agree? The search above only looked near it, so a
    # wrong choice (8 mm left on from the last stack, the sheets 18 mm) still returns a count.
    # Look over the whole range once: when a thicker catalog sheet scores clearly better, say so
    # and offer its count. A finer pitch is never offered: the plies of plywood and the two
    # edges of a glass sheet repeat at a fraction of the sheet, and score well (12 mm plywood
    # chosen rightly drew "looks like 6 mm").
    looks_like = None
    if known_t and scored:
        wide_lo, wide_hi = spec["t_min"] / s_y, min(spec["t_max"] / s_y, h / 3)
        if wide_hi > max(2.0, wide_lo):
            h_w, hi_w, prof_w = h, wide_hi, profiles
            if pitch_profiles is not profiles and min(wide_hi, h_p / 3) > max(2.0, wide_lo):
                h_w, hi_w, prof_w = h_p, min(wide_hi, h_p / 3), pitch_profiles
            p_w, _, scored_w = choose_pitch(prof_w, wide_lo, hi_w, h_w, [c / s_y for c in catalog])
            snap_w = snap_thickness(p_w * s_y, catalog) if p_w > 0 else None
            if (p_w > 1.1 * lag_hi and snap_w is not None and snap_w > known_t
                    and scored_w[0][1] >= MISMATCH_SCORE * scored[0][1]):
                alt, _, _ = count_fused(profiles, p_w, valid, chroma_profiles, stack_rows)
                if alt.count > 0:
                    looks_like = snap_w
                    alternatives.insert(0, (p_w * s_y, alt.count))

    filled = doubtful
    from_face = fused_res.filled
    cv = float(np.std(lengths) / max(1e-9, np.mean(lengths))) if len(lengths) > 2 else 1.0
    if pitch < MIN_PITCH_PX:
        reasons.append(f"Each sheet is only {pitch:.1f} pixels thick in this picture. Move closer or use the close-up sweep.")
    if near_miss:
        reasons.append(f"{near_miss} slots next to the counted sheets looked almost like sheets. Check both ends.")
    if len(bundle_counts) > 1:
        reasons.append("Bundles: " + " + ".join(str(c) for c in bundle_counts) + f" = {consensus}.")
    if by_lines is not None:
        reasons.append(f"The sheets do not lie straight across this stack, so it was counted along {by_lines[1]} lines. "
                       f"{by_lines[0]} of them agree on {consensus}.")
    if from_face:
        reasons.append(f"{from_face} sheets sit in shadow or out of line and were counted from the LiDAR face. Check them.")
    elif filled:
        reasons.append(f"{filled} sheets were hard to see and were counted from their neighbours. Check them.")
    if cv > 0.15:
        reasons.append("The sheets are not evenly spaced. Mixed thicknesses or a messy stack?")
    if known_t and abs(pitch_mm - known_t) / known_t > 0.07:
        reasons.append(f"Measured {pitch_mm:.1f} mm per sheet, not {known_t:g} mm. Check the thickness.")
    if not known_t and snapped is None and catalog:
        reasons.append(f"Measured {pitch_mm:.1f} mm per sheet, which is not one of the usual thicknesses.")
    if looks_like is not None:
        t_alt, n_alt = alternatives[0]
        reasons.append(f"The edges are {t_alt:.1f} mm apart: this looks like {looks_like:g} mm sheets, not {known_t:g} mm "
                       f"({n_alt} sheets). Check the thickness.")
    for t_alt, n_alt in alternatives[(1 if looks_like is not None else 0):]:
        reasons.append(f"Could also be {t_alt:.1f} mm sheets ({n_alt}). Pick the thickness if you know it.")
    # Plywood plies are lines as regular as the sheet seams: with no thickness given the count
    # can be the plies, so it is never "high" (camera benchmark: 15% exact for plywood on auto).
    plies_risk = material == "plywood" and not known_t
    if plies_risk:
        reasons.append("Plywood layers can look like sheets. Choose the thickness to be sure.")
    if (agreement >= 0.9 and periodicity >= 0.15 and cv <= 0.12 and pitch >= MIN_PITCH_PX
            and not alternatives and not plies_risk and by_lines is None and not from_face):
        confidence = "high"
    elif agreement >= 0.7 and pitch >= 0.7 * MIN_PITCH_PX:
        confidence = "medium"
    else:
        confidence = "low"
    return FaceResult(count=consensus, bundle_counts=bundle_counts, pitch_px=pitch, thickness_mm=pitch_mm,
                      snapped_mm=snapped, confidence=confidence, reasons=reasons, strips=strips,
                      periodicity=periodicity, agreement=agreement, height_mm=height_mm, sheets=sheets,
                      best_strip=best_strip, strip_cols=cols,
                      candidates=[(c[0] * s_y, c[1]) for c in scored[:6]], alternatives=alternatives,
                      filled=from_face, looks_like_mm=looks_like, line_counts=line_counts,
                      by_lines=by_lines is not None, fused_count=fused_count)


# ---------------------------------------------------------------------------------------------
# Geometry: plane from LiDAR, edge direction, rectification

@dataclass
class PlaneFit:
    normal: np.ndarray       # unit, pointing toward the camera (n_z < 0)
    d: float                 # n . X + d = 0
    inliers: float           # share of the usable points on the plane, each weighed by its detail
    rms_mm: float
    from_depth: bool
    focus: tuple[float, float] | None = None   # middle of the points on the plane, depth pixels


def depth_box(depth: np.ndarray, roi_d: tuple[float, float, float, float]) -> tuple[int, int, int, int]:
    x0, y0, x1, y1 = [int(round(v)) for v in roi_d]
    return max(0, x0), max(0, y0), min(depth.shape[1], x1), min(depth.shape[0], y1)


def box_max(a: np.ndarray, r: int) -> np.ndarray:
    """Largest value within r cells along both axes."""
    if r <= 0:
        return a
    out = a
    for axis in (0, 1):
        src = out
        out = src.copy()
        n = src.shape[axis]
        for k in range(1, r + 1):
            if k >= n:
                break
            lo = [slice(None)] * 2
            hi = [slice(None)] * 2
            lo[axis], hi[axis] = slice(0, n - k), slice(k, n)
            out[tuple(lo)] = np.maximum(out[tuple(lo)], src[tuple(hi)])
            out[tuple(hi)] = np.maximum(out[tuple(hi)], src[tuple(lo)])
    return out


def detail_weights(gray: np.ndarray, K: np.ndarray, Kd: np.ndarray,
                   box: tuple[int, int, int, int]) -> np.ndarray | None:
    """One weight (DETAIL_FLOOR to 1 + DETAIL_FLOOR) per depth pixel of the box: how much fine
    detail of the photo lies on or near it. Sheet edges are fine detail; a plain wall or floor
    is not. The plane is fitted where the detail is, so a stack that fills a third of the guide
    box still wins against the wall that fills the rest."""
    x0, y0, x1, y1 = box
    if x1 - x0 < 2 or y1 - y0 < 2:
        return None
    h, w = gray.shape
    xe = np.clip(np.round(K[0, 0] * (np.arange(x0, x1 + 1) - Kd[0, 2]) / Kd[0, 0] + K[0, 2]).astype(int), 0, w - 1)
    ye = np.clip(np.round(K[1, 1] * (np.arange(y0, y1 + 1) - Kd[1, 2]) / Kd[1, 1] + K[1, 2]).astype(int), 0, h - 1)
    if xe[-1] - xe[0] < 2 or ye[-1] - ye[0] < 2:
        return None
    sub = np.nan_to_num(gray[ye[0]:ye[-1] + 1, xe[0]:xe[-1] + 1].astype(np.float64))
    g = np.zeros_like(sub)
    g[:, :-1] += np.abs(sub[:, 1:] - sub[:, :-1])
    g[:-1, :] += np.abs(sub[1:, :] - sub[:-1, :])
    cum = np.zeros((g.shape[0] + 1, g.shape[1] + 1))
    cum[1:, 1:] = g.cumsum(axis=0).cumsum(axis=1)
    xa, xb = xe[:-1] - xe[0], xe[1:] - xe[0]
    ya, yb = ye[:-1] - ye[0], ye[1:] - ye[0]
    tot = cum[yb][:, xb] - cum[ya][:, xb] - cum[yb][:, xa] + cum[ya][:, xa]
    area = np.outer(yb - ya, xb - xa)
    e = np.where(area > 0, tot / np.maximum(area, 1), 0.0)
    e = box_max(e, max(1, int(round(DETAIL_REACH * min(e.shape)))))
    cap = float(np.percentile(e, DETAIL_CAP_PCT))
    if cap <= 1e-9:
        return None
    return np.minimum(e, cap) / cap + DETAIL_FLOOR


class SplitMix64:
    """The random generator of the Swift core (StackRandom), with numpy's `random(n)` call. The
    plane fit draws the same points here and in the app, so a photo counts the same in both."""
    MASK = (1 << 64) - 1

    def __init__(self, seed: int = 7):
        self.state = (seed + 0x9E3779B97F4A7C15) & self.MASK

    def next(self) -> int:
        self.state = (self.state + 0x9E3779B97F4A7C15) & self.MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & self.MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & self.MASK
        return z ^ (z >> 31)

    def random(self, n: int) -> np.ndarray:
        return np.array([(self.next() >> 11) / float(1 << 53) for _ in range(n)])


def plane_from_depth(depth: np.ndarray, Kd: np.ndarray, roi_d: tuple[float, float, float, float],
                     conf: np.ndarray | None = None, rng=None,
                     iterations: int = 300, weights: np.ndarray | None = None,
                     max_tilt_deg: float | None = None) -> PlaneFit:
    """RANSAC plane through the LiDAR points of the box, refined by PCA. `weights` (one per depth
    pixel of the box, from detail_weights) decide which points are drawn and how much each one
    on the plane counts. With `max_tilt_deg`, a plane seen flatter than that from the middle of
    the box is not taken, however many points lie on it."""
    rng = rng or SplitMix64(7)
    x0, y0, x1, y1 = depth_box(depth, roi_d)
    vs, us = np.mgrid[y0:y1, x0:x1]
    z = depth[y0:y1, x0:x1].ravel()
    us = us.ravel() + 0.5
    vs = vs.ravel() + 0.5
    ok = np.isfinite(z) & (z > 0.15) & (z < 6.0)
    if conf is not None:
        ok &= conf[y0:y1, x0:x1].ravel() >= 1
    if ok.sum() < 30:
        zm = float(np.median(z[np.isfinite(z) & (z > 0)])) if np.any(np.isfinite(z) & (z > 0)) else 1.0
        return PlaneFit(np.array([0, 0, -1.0]), zm, 0.0, 0.0, False)
    wts = np.ones(len(z)) if weights is None or weights.shape != (y1 - y0, x1 - x0) else weights.ravel().astype(np.float64)
    z, us, vs, wts = z[ok], us[ok], vs[ok], wts[ok]
    pts = np.stack([(us - Kd[0, 2]) / Kd[0, 0] * z, (vs - Kd[1, 2]) / Kd[1, 1] * z, z], axis=1)
    order = np.argsort(z, kind="stable")
    cz = np.cumsum(wts[order])
    zmed = float(z[order][min(len(z) - 1, int(np.searchsorted(cz, 0.5 * cz[-1])))])
    tol = max(0.006, 0.012 * zmed)
    cdf = np.cumsum(wts)
    # The person points the phone at the sheet edges. A plane seen almost edge-on (the floor in
    # front of a low pile, a shelf, the top of the pile) is not that face: on such a plane the
    # box would cover metres.
    ray = np.array([((x0 + x1) / 2 - Kd[0, 2]) / Kd[0, 0], ((y0 + y1) / 2 - Kd[1, 2]) / Kd[1, 1], 1.0])
    ray /= np.linalg.norm(ray)
    cos_max = math.cos(math.radians(max_tilt_deg)) if max_tilt_deg is not None else -1.0
    best_n, best_d, best_in = None, 0.0, -1.0
    for _ in range(iterations):
        i, j, k = (min(len(pts) - 1, int(np.searchsorted(cdf, r * cdf[-1], side="right"))) for r in rng.random(3))
        if i == j or j == k or i == k:
            continue
        a, b, c = pts[i], pts[j], pts[k]
        n = np.cross(b - a, c - a)
        ln = np.linalg.norm(n)
        if ln < 1e-9:
            continue
        n /= ln
        if abs(float(n @ ray)) < cos_max:
            continue
        d = -float(n @ a)
        inl = float(wts[np.abs(pts @ n + d) < tol].sum())
        if inl > best_in:
            best_n, best_d, best_in = n, d, inl
    if best_n is None:
        return PlaneFit(np.array([0, 0, -1.0]), zmed, 0.0, 0.0, False)
    for _ in range(2):
        m = np.abs(pts @ best_n + best_d) < tol
        q = pts[m]
        mean = q.mean(axis=0)
        cov = np.cov((q - mean).T)
        vals, vecs = np.linalg.eigh(cov)
        best_n = vecs[:, 0]
        best_d = -float(best_n @ mean)
    if best_n[2] > 0:
        best_n, best_d = -best_n, -best_d
    m = np.abs(pts @ best_n + best_d) < tol
    if not m.any():
        return PlaneFit(np.array([0, 0, -1.0]), zmed, 0.0, 0.0, False)
    rms = float(np.sqrt(np.mean((pts[m] @ best_n + best_d) ** 2))) * 1000
    wm = wts[m]
    focus = (float((us[m] * wm).sum() / wm.sum()), float((vs[m] * wm).sum() / wm.sum()))
    return PlaneFit(best_n, best_d, float(wm.sum() / wts.sum()), rms, True, focus)


def projection_profile(sub: np.ndarray, theta: float) -> np.ndarray:
    """Mean of the image along lines perpendicular to direction theta (radians): one sample per
    pixel of distance along theta. Each pixel is split linearly between its two nearest bins
    (nearest-bin rounding makes moire patterns that look periodic at oblique angles). Bins
    near the corners, where few pixels fall, are dropped."""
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
    keep = np.flatnonzero(cnt >= max(8, 0.25 * cnt.max()))
    if len(keep) < 8:
        return np.zeros(0)
    seg = slice(keep[0], keep[-1] + 1)
    return tot[seg] / np.maximum(cnt[seg], 1e-9)


def blur2d(img: np.ndarray, sigma: float) -> np.ndarray:
    """Separable Gaussian blur with the same edge handling as smooth()."""
    out = np.array([smooth(r, sigma) for r in img])
    return np.array([smooth(c, sigma) for c in out.T]).T


def decimate(img: np.ndarray, step: int) -> np.ndarray:
    """Mean of every step x step block (NaN aware). Taking every step-th pixel instead would drop
    thin sheet seams that fall between the samples."""
    if step <= 1:
        return img
    h2, w2 = img.shape[0] // step, img.shape[1] // step
    blk = img[:h2 * step, :w2 * step].reshape(h2, step, w2, step)
    with np.errstate(invalid="ignore"), warnings.catch_warnings():
        warnings.simplefilter("ignore", RuntimeWarning)
        return np.nanmean(blk, axis=(1, 3))


def orientation_peaks(sub: np.ndarray, k: int = 3, with_strength: bool = False) -> list:
    """Directions (radians, 0..pi) across the strongest families of parallel edges: a histogram
    of local gradient directions, each pixel's weight capped so a few very strong edges (a
    strap, the stack outline) cannot outvote many moderate sheet edges. With `with_strength`,
    (angle, share of the capped gradient energy x 180) pairs."""
    g = blur2d(sub, 1.0)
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
    if not peaks:
        return [(0.0, 1.0), (math.pi / 2, 1.0)] if with_strength else [0.0, math.pi / 2]
    total = float(hs.sum()) + 1e-12
    if with_strength:
        return [(math.radians(i + 0.5), float(hs[i]) / total * 180) for i in peaks[:k]]
    return [math.radians(i + 0.5) for i in peaks[:k]]


def line_energy(sub: np.ndarray, theta: float) -> float:
    """How much of the image is straight lines across direction theta: the sum over projection
    bins of (pixels on the line) x (step to the next line)^2. Averaging along true lines keeps
    their contrast; at any other angle they smear out."""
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


def edge_search_image(gray: np.ndarray, roi: tuple[float, float, float, float],
                      lag_px: tuple[float, float] | None = None,
                      center: tuple[float, float] | None = None) -> tuple[np.ndarray, float, float]:
    """The part of the ROI the direction search looks at, with the pitch range in its pixels:
    a crop at full resolution (glass seams are a pixel or two wide and vanish when the image is
    shrunk), shrunk by block means only when the sheets are thick enough to keep at least five
    pixels each. The crop sits on `center` (the middle of the stack face found by the LiDAR)
    when given, else on the middle of the ROI, and stays inside the ROI."""
    x0, y0, x1, y1 = [int(round(v)) for v in roi]
    x0, y0 = max(0, x0), max(0, y0)
    x1, y1 = min(gray.shape[1], x1), min(gray.shape[0], y1)
    lo, hi = (2.0, 80.0) if lag_px is None else (max(2.0, lag_px[0]), max(4.0, lag_px[1]))
    step = max(1, int(lo // 5))
    side = int(EDGE_SEARCH_PX * step)
    w, h = min(x1 - x0, side), min(y1 - y0, side)
    cx, cy = ((x0 + x1) / 2, (y0 + y1) / 2) if center is None else center
    xa = min(max(int(round(cx - w / 2)), x0), x1 - w)
    ya = min(max(int(round(cy - h / 2)), y0), y1 - h)
    sub = decimate(gray[ya:ya + h, xa:xa + w].astype(np.float64), step)
    if sub.size and np.isnan(sub).any():
        fill = np.nanmean(sub) if np.isfinite(sub).any() else 0.0
        sub = np.where(np.isfinite(sub), sub, fill)
    return sub, lo / step, hi / step


def edge_direction(gray: np.ndarray, roi: tuple[float, float, float, float],
                   lag_px: tuple[float, float] | None = None,
                   center: tuple[float, float] | None = None) -> tuple[np.ndarray, float]:
    """Unit 2-D direction (dx, dy) of the sheet edges in the ROI and a 0..1 periodicity score.
    The strongest family of parallel edges in a capped histogram of gradient directions picks
    the rough direction; the exact angle is where the edges, averaged along it, stay sharpest.
    `lag_px` is the expected pitch range in full-resolution pixels when the scale is known."""
    sub, lo, hi = edge_search_image(gray, roi, lag_px, center)
    if sub.size == 0 or min(sub.shape) < 8:
        return np.array([1.0, 0.0]), 0.0

    def periodicity(theta: float) -> float:
        prof = projection_profile(sub, theta)
        if len(prof) < 16:
            return 0.0
        e = evidence(prof)
        top = min(hi, len(e) / 3)
        if top <= lo:
            return 0.0
        acf = autocorr(e, int(math.ceil(top)) + 2)
        cands = pitch_candidates(acf, lo, top, len(e))
        return max(0.0, cands[0][1]) if cands else 0.0

    # Angular step: the lines must stay within a third of a pitch across the whole crop.
    fine = min(math.radians(EDGE_FINE_STEP_DEG), 0.3 * lo / max(sub.shape))
    half = math.radians(EDGE_REFINE_DEG)
    c = orientation_peaks(sub, k=1)[0]
    best, best_e = c, -1.0
    for t in c + np.arange(-half, half + 1e-12, fine):
        en = line_energy(sub, float(t))
        if en > best_e:
            best, best_e = float(t), en
    # best is the direction across the lines; the edges run perpendicular to it.
    return np.array([-math.sin(best), math.cos(best)]), periodicity(best)


def _ray_plane(K: np.ndarray, px: np.ndarray, plane: PlaneFit) -> np.ndarray:
    ray = np.array([(px[0] - K[0, 2]) / K[0, 0], (px[1] - K[1, 2]) / K[1, 1], 1.0])
    t = -plane.d / float(plane.normal @ ray)
    return ray * t


@dataclass
class Rectified:
    face: np.ndarray
    s_y: float
    s_x: float
    origin: np.ndarray      # 3-D point of face pixel (row 0, col 0) corner
    u: np.ndarray           # 3-D unit vector along columns (edges)
    v: np.ndarray           # 3-D unit vector along rows (stacking axis)
    distance_m: float
    tilt_deg: float
    cb: np.ndarray | None = None
    cr: np.ndarray | None = None


@dataclass
class FaceFrame:
    """The stack plane's own axes and the guide box on it."""
    X0: np.ndarray           # the box centre on the plane (camera frame, metres)
    u: np.ndarray            # unit vector along the sheet edges
    v: np.ndarray            # unit vector along the stacking axis
    box: tuple[float, float, float, float]   # the guide box on the plane: u_min, u_max, v_min, v_max, mm from X0
    distance_m: float
    native_mm: float         # size of a photo pixel on the plane at the box centre


def face_frame(K: np.ndarray, plane: PlaneFit, roi: tuple[float, float, float, float],
               edge_dir: np.ndarray) -> FaceFrame:
    x0, y0, x1, y1 = roi
    c = np.array([(x0 + x1) / 2, (y0 + y1) / 2])
    X0 = _ray_plane(K, c, plane)
    X1 = _ray_plane(K, c + 40 * edge_dir, plane)
    u = X1 - X0
    u /= np.linalg.norm(u)
    v = np.cross(plane.normal, u)
    v /= np.linalg.norm(v)
    # Rows should run down the image for flat stacks and to the right for standing ones.
    probe = K @ (X0 + 0.01 * v)
    probe = probe[:2] / probe[2]
    if abs(edge_dir[0]) >= abs(edge_dir[1]):
        if probe[1] < c[1]:
            v = -v
    elif probe[0] < c[0]:
        v = -v
    corners = [np.array(p, dtype=float) for p in [(x0, y0), (x1, y0), (x0, y1), (x1, y1)]]
    uv = []
    for p in corners:
        X = _ray_plane(K, p, plane)
        uv.append(((X - X0) @ u, (X - X0) @ v))
    uv = np.array(uv)
    dist = float(np.linalg.norm(X0))
    box = (float(uv[:, 0].min() * 1000), float(uv[:, 0].max() * 1000),
           float(uv[:, 1].min() * 1000), float(uv[:, 1].max() * 1000))
    return FaceFrame(X0=X0, u=u, v=v, box=box, distance_m=dist, native_mm=dist / K[0, 0] * 1000)


def rectify(gray: np.ndarray, K: np.ndarray, plane: PlaneFit, roi: tuple[float, float, float, float],
            edge_dir: np.ndarray, oversample: float = 1.25, max_rows: int = 6000, max_cols: int = 800,
            chroma: tuple[np.ndarray, np.ndarray] | None = None,
            v_window: tuple[float, float] | None = None) -> Rectified:
    """Resample the photo onto the stack plane. The face covers the guide box, or along the
    stacking axis `v_window` (mm from the box centre on the plane) when given."""
    fr = face_frame(K, plane, roi, edge_dir)
    X0, u, v, dist = fr.X0, fr.u, fr.v, fr.distance_m
    s_y = fr.native_mm / oversample
    s_x = fr.native_mm * 2
    u_min, u_max, v_min, v_max = fr.box
    if v_window is not None:
        v_min, v_max = v_window
    rows = int((v_max - v_min) / s_y)
    cols = int((u_max - u_min) / s_x)
    if rows > max_rows:
        s_y *= rows / max_rows
        rows = max_rows
    if cols > max_cols:
        s_x *= cols / max_cols
        cols = max_cols
    us = (u_min + (np.arange(cols) + 0.5) * s_x) / 1000
    vs = (v_min + (np.arange(rows) + 0.5) * s_y) / 1000
    P = X0[None, None, :] + us[None, :, None] * u[None, None, :] + vs[:, None, None] * v[None, None, :]
    px = P[..., 0] / P[..., 2] * K[0, 0] + K[0, 2] - 0.5
    py = P[..., 1] / P[..., 2] * K[1, 1] + K[1, 2] - 0.5
    face = bilinear(gray, px, py)
    cb = cr = None
    if chroma is not None:
        cb, cr = bilinear(chroma[0], px, py), bilinear(chroma[1], px, py)
    tilt = math.degrees(math.acos(min(1.0, abs(float(plane.normal @ (-X0 / dist))))))
    origin = X0 + (u_min / 1000) * u + (v_min / 1000) * v
    return Rectified(face=face, s_y=s_y, s_x=s_x, origin=origin, u=u, v=v, distance_m=dist, tilt_deg=tilt, cb=cb, cr=cr)


def bilinear(img: np.ndarray, x: np.ndarray, y: np.ndarray) -> np.ndarray:
    h, w = img.shape
    inside = (x >= 0) & (x <= w - 1) & (y >= 0) & (y <= h - 1)
    xc = np.clip(x, 0, w - 1.001)
    yc = np.clip(y, 0, h - 1.001)
    x0 = xc.astype(int)
    y0 = yc.astype(int)
    fx = xc - x0
    fy = yc - y0
    a = img[y0, x0] * (1 - fx) + img[y0, x0 + 1] * fx
    b = img[y0 + 1, x0] * (1 - fx) + img[y0 + 1, x0 + 1] * fx
    out = a * (1 - fy) + b * fy
    return np.where(inside, out, np.nan)


def rows_on_stack(origin: np.ndarray, u: np.ndarray, v: np.ndarray, s_y: float, width_mm: float, rows: int,
                  depth: np.ndarray, Kd: np.ndarray, behind_m: float = BEHIND_M) -> tuple[np.ndarray, np.ndarray]:
    """For a grid of rows on the stack plane (row r lies (r + 0.5) * s_y mm along v from
    `origin`, the grid is `width_mm` wide along u): which rows the LiDAR puts on the stack, and
    how many of the seven probes of each row fall inside the depth map.

    A stack is not a plane. Sheets that sit back up to `behind_m` count as on it. Sheets that stand
    proud of it (up to FRONT_M) count too, but only as a run of rows with the stack plane or the
    far background on both sides: the floor in front of a stack is also nearer than its face,
    and it runs on toward the camera or to the edge of the picture."""
    us = np.linspace(0.1, 0.9, 7) * width_mm / 1000
    vs = (np.arange(rows) + 0.5) * s_y / 1000
    P = origin[None, None, :] + vs[:, None, None] * v[None, None, :] + us[None, :, None] * u[None, None, :]
    with np.errstate(divide="ignore", invalid="ignore"):
        ud = P[..., 0] / P[..., 2] * Kd[0, 0] + Kd[0, 2]
        vd = P[..., 1] / P[..., 2] * Kd[1, 1] + Kd[1, 2]
    H, W = depth.shape
    front = P[..., 2] > 0.05
    ud = np.where(front & np.isfinite(ud), ud, -1.0)
    vd = np.where(front & np.isfinite(vd), vd, -1.0)
    iu = np.floor(ud).astype(int)
    iv = np.floor(vd).astype(int)
    inside = (iu >= 0) & (iu < W) & (iv >= 0) & (iv < H)
    zd = depth[iv.clip(0, H - 1), iu.clip(0, W - 1)]
    tol = np.maximum(0.008, 0.015 * P[..., 2])
    seen = inside & np.isfinite(zd) & (zd > 0)
    off = np.where(seen, zd - P[..., 2], np.inf)          # > 0: the surface lies behind the plane
    good = seen & (off > -tol) & (off < np.maximum(tol, behind_m))
    proud = seen & (off <= -tol) & (off > -FRONT_M)
    near = seen & (off <= -FRONT_M)
    n_in = inside.sum(axis=1)
    ok = (good.sum(axis=1) * 2 >= n_in) & (n_in > 0)
    is_proud = ~ok & ((good | proud).sum(axis=1) * 2 >= n_in) & (n_in > 0)
    is_near = ~ok & ~is_proud & ((good | proud | near).sum(axis=1) * 2 >= n_in) & (n_in > 0)
    r = 0
    while r < rows:
        if not is_proud[r]:
            r += 1
            continue
        e = r
        while e + 1 < rows and is_proud[e + 1]:
            e += 1
        # the run joins the stack unless it meets the edge of the grid or rows nearer still
        if r > 0 and e < rows - 1 and not is_near[r - 1] and not is_near[e + 1]:
            ok[r:e + 1] = True
        r = e + 1
    return ok, n_in


@dataclass
class StackSpan:
    v0: float                # where the stack starts and ends along the stacking axis,
    v1: float                # mm from the box centre on the plane
    far0: float              # the same with sheets that sit back up to BEHIND_FAR_M taken in:
    far1: float              # the stack's ragged ends lie between the two
    closed_start: bool       # the LiDAR sees this end of the stack: the face plane stops there
    closed_end: bool
    cut_start: bool          # not seen, because the picture ends there
    cut_end: bool

    @property
    def beyond_box(self) -> bool:
        """An end the LiDAR does not see was taken from the box."""
        return not (self.closed_start and self.closed_end)

    @property
    def height_lo(self) -> float:
        return self.v1 - self.v0

    @property
    def height_hi(self) -> float:
        return self.far1 - self.far0


def _joined_runs(flags: np.ndarray, join: int) -> list[list[int]]:
    """Runs of true flags as [first, last], runs no more than `join` apart joined."""
    runs: list[list[int]] = []
    for a, b in _runs(list(flags)):
        if runs and a - runs[-1][1] - 1 <= join:
            runs[-1][1] = b
        else:
            runs.append([a, b])
    return runs


def _best_run(flags: np.ndarray, join: int, r0: float, r1: float) -> tuple[int, int] | None:
    """The joined run of true flags that shares the most rows with [r0, r1)."""
    best, best_ov = None, 0.0
    for a, b in _joined_runs(flags, join):
        ov = min(b + 1, r1) - max(a, r0)
        if ov > best_ov:
            best, best_ov = (a, b), ov
    return best


def find_stack(fr: FaceFrame, depth: np.ndarray, Kd: np.ndarray, plane: PlaneFit) -> StackSpan | None:
    """Where the stack starts and ends along the stacking axis, by the LiDAR. People place the
    guide box loosely (both first real photos had the lowest sheets under the box), so the box
    only says which stack is meant: of the runs of rows on the stack plane, the one that shares
    the most rows with the box, searched up to STACK_REACH box heights beyond the box.

    Each end is the LiDAR's only where the LiDAR sees it: the plane stops there, inside the
    search and inside the picture. Where the plane runs on (a pallet or another stack flush with
    this one, a pile taller than the picture) nothing says where this stack stops, and that end
    is the box's. Both ends are the box's when less than STACK_INSIDE of what is left lies in the
    box: the face belongs to something bigger. None when the LiDAR sees no stack in the box.

    A real end is ragged and the depth map rounds off a small step, so a seen end is a range:
    from the rows within BEHIND_M of the plane to those within BEHIND_FAR_M, no more than
    STACK_RAGGED_MM further out."""
    if not plane.from_depth or plane.inliers < 0.3:
        return None
    u_min, u_max, v_min, v_max = fr.box
    reach = STACK_REACH * (v_max - v_min)
    lo = v_min - reach
    rows = int((v_max - v_min + 2 * reach) / STACK_STEP_MM)
    if rows < 8 or u_max - u_min <= 0:
        return None
    origin = fr.X0 + (u_min / 1000) * fr.u + (lo / 1000) * fr.v
    ok, n_in = rows_on_stack(origin, fr.u, fr.v, STACK_STEP_MM, u_max - u_min, rows, depth, Kd)
    join = int(round(STACK_JOIN_MM / STACK_STEP_MM))
    b0, b1 = (v_min - lo) / STACK_STEP_MM, (v_max - lo) / STACK_STEP_MM
    run = _best_run(ok, join, b0, b1)
    if run is None or (run[1] - run[0] + 1) * STACK_STEP_MM < STACK_MIN_MM:
        return None
    a, b = run
    box_a, box_b = int(math.ceil(b0)), int(math.floor(b1)) - 1
    # An end is seen when the rows just past it are in the picture as fully as the rows in the
    # box, and off the plane. A row half out of the picture says nothing: the plane may run on.
    inner = n_in[max(a, box_a):min(b, box_b) + 1]
    n_full = int(inner.max()) if inner.size else int(n_in[a:b + 1].max())
    k = max(1, int(round(END_SEEN_MM / STACK_STEP_MM)))
    closed_start = bool(a - k >= 0 and (n_in[a - k:a] >= n_full).all() and not ok[a - k:a].any())
    closed_end = bool(b + k <= rows - 1 and (n_in[b + 1:b + 1 + k] >= n_full).all() and not ok[b + 1:b + 1 + k].any())
    cut_start = bool(not closed_start and (n_in[max(0, a - k):a] < n_full).any())
    cut_end = bool(not closed_end and (n_in[b + 1:b + 1 + k] < n_full).any())
    if not closed_start:
        a = max(a, box_a)
    if not closed_end:
        b = min(b, box_b)
    if b >= a and min(b + 1, b1) - max(a, b0) < STACK_INSIDE * (b + 1 - a):
        closed_start = closed_end = False
        a, b = max(a, box_a), min(b, box_b)
    if (b - a + 1) * STACK_STEP_MM < STACK_MIN_MM:
        return None
    fa, fb = a, b
    if closed_start or closed_end:
        ok_far, _ = rows_on_stack(origin, fr.u, fr.v, STACK_STEP_MM, u_max - u_min, rows, depth, Kd, BEHIND_FAR_M)
        far = _best_run(ok_far, join, a, b + 1)
        ragged = int(round(STACK_RAGGED_MM / STACK_STEP_MM))
        if far is not None:
            # The looser end counts only when it is an end too, and near the sure one.
            if closed_start and a - ragged <= far[0] < a and far[0] > 0 and n_in[far[0] - 1] >= n_full:
                fa = far[0]
            if closed_end and b < far[1] <= b + ragged and far[1] < rows - 1 and n_in[far[1] + 1] >= n_full:
                fb = far[1]

    def mm(r: int) -> float:
        return lo + r * STACK_STEP_MM

    return StackSpan(v0=mm(a), v1=mm(b + 1), far0=mm(fa), far1=mm(fb + 1),
                     closed_start=closed_start, closed_end=closed_end,
                     cut_start=bool(cut_start), cut_end=bool(cut_end))


def height_reason(lo_mm: float, hi_mm: float, fit: tuple[int, int], thickness_mm: float, count: int) -> str:
    tall = f"{lo_mm:.0f}" if round(lo_mm) == round(hi_mm) else f"{lo_mm:.0f} to {hi_mm:.0f}"
    sheets = f"{fit[0]}" if fit[0] == fit[1] else f"{fit[0]} to {fit[1]}"
    return (f"By LiDAR the stack is {tall} mm tall. That is {sheets} sheets of {thickness_mm:g} mm, not {count}. "
            "Check the thickness and the count.")


def height_count(lo_mm: float, hi_mm: float, thickness_mm: float) -> tuple[int, int]:
    """How many sheets of this thickness fit in a stack between lo_mm and hi_mm tall: from the
    lower height with AIR_MAX air between the sheets to the upper height with none."""
    lo = int(math.floor(lo_mm / (thickness_mm * (1 + AIR_MAX)) + 0.5))
    hi = int(math.floor(hi_mm / thickness_mm + 0.5))
    return max(lo, 1), max(hi, lo, 1)


def on_face_rows(rect: Rectified, depth: np.ndarray, Kd: np.ndarray, plane: PlaneFit,
                 dilate_mm: float = 15.0, behind_m: float = BEHIND_FAR_M) -> np.ndarray | None:
    """Rows of the rectified face that lie on the stack according to the LiDAR depth: a wall
    behind the stack, the floor in front of it or an empty shelf above it is off the plane. The
    depth is coarse (about 5 mm per depth pixel at 1 m, smeared at edges), so the mask is widened
    by `dilate_mm` and only rules rows out; the slot model decides the exact ends. None when the
    depth is unusable here (glass and mirror faces can fool the LiDAR). See rows_on_stack for
    what counts as on the stack."""
    if not plane.from_depth or plane.inliers < 0.3:
        return None
    rows, cols = rect.face.shape
    if rows == 0 or cols == 0:
        return None
    ok, _ = rows_on_stack(rect.origin, rect.u, rect.v, rect.s_y, cols * rect.s_x, rows, depth, Kd, behind_m)
    if ok.mean() < 0.2:
        return None
    d = int(round(dilate_mm / rect.s_y))
    if d > 0:
        idx = np.flatnonzero(ok)
        out = np.zeros(rows, dtype=bool)
        for i in idx:
            out[max(0, i - d):i + d + 1] = True
        ok = out
    return ok


@dataclass
class ShotResult:
    face: FaceResult
    rect: Rectified
    plane: PlaneFit
    edge_coherence: float
    on_face: np.ndarray | None = None      # rows on the stack, widened (never counted outside)
    stack_rows: np.ndarray | None = None   # rows on the stack, as measured
    span: StackSpan | None = None          # where the LiDAR found the stack along the stacking axis
    by_height: tuple[int, int] | None = None   # sheets of the given thickness that fit in the LiDAR height


def map_rect(roi: tuple[float, float, float, float], K: np.ndarray, Kd: np.ndarray) -> tuple[float, float, float, float]:
    """The same rectangle in the depth map: through the camera rays, so a cropped image (its
    principal point shifted) still lands on the right depth pixels."""
    def to_depth(x: float, y: float) -> tuple[float, float]:
        rx, ry = (x - K[0, 2]) / K[0, 0], (y - K[1, 2]) / K[1, 1]
        return Kd[0, 0] * rx + Kd[0, 2], Kd[1, 1] * ry + Kd[1, 2]
    a, b = to_depth(roi[0], roi[1]), to_depth(roi[2], roi[3])
    return min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1])


def tilt_reason(tilt_deg: float) -> str:
    return (f"The phone is at a slant of {tilt_deg:.0f} degrees to the sheet edges. "
            "Hold it square in front of them and take it again.")


def analyze_shot(gray: np.ndarray, K: np.ndarray, depth: np.ndarray | None, Kd: np.ndarray | None,
                 roi: tuple[float, float, float, float], material: str = "plywood",
                 known_t: float | None = None, conf: np.ndarray | None = None,
                 chroma: tuple[np.ndarray, np.ndarray] | None = None,
                 edge_dir: np.ndarray | None = None, catalog: list[float] | None = None,
                 pitch_from: str = "none") -> ShotResult:
    if depth is not None and Kd is not None:
        roi_d = map_rect(roi, K, Kd)
        plane = plane_from_depth(depth, Kd, roi_d, conf,
                                 weights=detail_weights(gray, K, Kd, depth_box(depth, roi_d)),
                                 max_tilt_deg=PLANE_MAX_TILT_DEG)
    else:
        plane = PlaneFit(np.array([0, 0, -1.0]), 1.0, 0.0, 0.0, False)
    focus = None
    if plane.focus is not None:
        focus = (K[0, 0] * (plane.focus[0] - Kd[0, 2]) / Kd[0, 0] + K[0, 2],
                 K[1, 1] * (plane.focus[1] - Kd[1, 2]) / Kd[1, 1] + K[1, 2])
    spec = MATERIALS.get(material, MATERIALS["other"])
    c = np.array([(roi[0] + roi[2]) / 2, (roi[1] + roi[3]) / 2])
    dist = float(np.linalg.norm(_ray_plane(K, c, plane)))
    native_mm = dist / K[0, 0] * 1000
    t_lo, t_hi = (0.8 * known_t, 1.1 * known_t) if known_t else (spec["t_min"], spec["t_max"])
    if edge_dir is None:
        edge_dir, coherence = edge_direction(gray, roi, (0.8 * t_lo / native_mm, 1.25 * t_hi / native_mm), focus)
    else:
        coherence = 0.0
    # The guide box says which stack; the LiDAR says where it starts and ends.
    span = find_stack(face_frame(K, plane, roi, edge_dir), depth, Kd, plane) if depth is not None and Kd is not None else None
    # A seen end gets a margin, so the counter sees what the stack ends against. An end taken
    # from the box gets none: what lies past it on the same plane is not this stack.
    window = None
    if span is not None:
        window = (span.far0 - (STACK_MARGIN_MM if span.closed_start else 0.0),
                  span.far1 + (STACK_MARGIN_MM if span.closed_end else 0.0))
    rect = rectify(gray, K, plane, roi, edge_dir, chroma=chroma, v_window=window)
    valid = on_face_rows(rect, depth, Kd, plane) if depth is not None and Kd is not None else None
    core = on_face_rows(rect, depth, Kd, plane, dilate_mm=0.0, behind_m=BEHIND_M) if valid is not None else None
    pitch_rows = None
    if pitch_from == "core":
        pitch_rows = core
    elif pitch_from == "dilated":
        pitch_rows = valid
    res = analyze_face(rect.face, rect.s_y, rect.s_x, material, known_t, catalog, valid=valid,
                       chroma=(rect.cb, rect.cr) if rect.cb is not None else None, pitch_rows=pitch_rows,
                       stack_rows=core)
    if not plane.from_depth:
        res.reasons.append("No usable LiDAR depth here, so the thickness is a guess. The count does not need it.")
    elif rect.tilt_deg > TILT_WARN_DEG:
        res.reasons.append(tilt_reason(rect.tilt_deg))
        if res.confidence == "high":
            res.confidence = "medium"
    by_height = None
    if span is not None:
        if span.beyond_box:
            cut = span.cut_start or span.cut_end
            res.reasons.append("The stack face runs to the edge of the picture, so only the sheets inside the box were counted. "
                               "If the stack is taller than the box, step back and take it again." if cut
                               else "The stack face goes on beyond the box. Only the sheets inside the box were counted.")
            # The LiDAR does not see where the stack stops, so the ends rest on the camera alone.
            if res.confidence == "high":
                res.confidence = "medium"
        else:
            # The LiDAR height is a second count: it does not depend on seeing the edges.
            t = known_t or snap_thickness(res.thickness_mm, catalog if catalog is not None else spec["catalog"])
            if t and res.count > 0:
                by_height = height_count(span.height_lo, span.height_hi, t)
                if not (by_height[0] - HEIGHT_SLACK <= res.count <= by_height[1] + HEIGHT_SLACK):
                    res.reasons.append(height_reason(span.height_lo, span.height_hi, by_height, t, res.count))
                    if res.confidence == "high":
                        res.confidence = "medium"
    return ShotResult(face=res, rect=rect, plane=plane, edge_coherence=coherence, on_face=valid, stack_rows=core,
                      span=span, by_height=by_height)

"""Prototype of the on-device self-test faces (StockSelfTest.swift draws the same stacks)."""
import math, sys
import numpy as np
sys.path.insert(0, '.')
import stackcount as sc

def face(kind, sheets, pitch, width=160, top=60, bottom=60, seed=1):
    rng = np.random.default_rng(seed)
    rows = int(top + sheets * pitch + bottom)
    img = np.zeros((rows, width), dtype=float)
    y = np.arange(rows)[:, None] + 0.5
    x = np.arange(width)[None, :] + 0.5
    base = {"plywood": 0.62, "glass": 0.55, "mirror": 0.45}[kind]
    img[:] = base
    rel = (y - top) / pitch
    k = np.floor(rel)
    frac = rel - k
    inside = (y >= top) & (y < top + sheets * pitch)
    if kind == "plywood":
        ply = 0.05 * np.cos(2 * math.pi * frac * 5)
        img = np.where(inside, base + ply, img)
    seam = np.exp(-0.5 * ((np.minimum(frac, 1 - frac) * pitch) / 0.8) ** 2)
    depth = {"plywood": 0.25, "glass": 0.18, "mirror": 0.22}[kind]
    img = np.where(inside, img - depth * seam, img)
    # boundaries at the top and bottom of the stack too
    img = np.where(y < top, 0.80, img)
    img = np.where(y >= top + sheets * pitch, 0.30 + 0.04 * np.cos(2 * math.pi * y / 37.0), img)
    img = img + rng.normal(0, 0.012, img.shape)
    return img

# The LiDAR fill, the stack rows per slot and the count along single lines, on fixed inputs.
# StockSelfTest.counterChecks (Swift) has the same tables: change both together, and take the
# answers from a run of this file, never by hand.
# fill_stack: one character per slot in the counted sheets and in the slots on the stack, one per
# boundary in the clear seams (one more than the slots).
# (name, counted sheets, clear seams, slots on the stack, result)
FILLS = [
    # Sheets counted in the middle of the stack, clear seams at both ends: filled to the ends.
    ("to the ends", "0000001101000000", "11111011111101111", "0011111111111100", "0011111111111100"),
    # The same with a beam flush with the face below (no seams): the fill stops before it.
    ("seamless tail", "0000001101000000", "11111011111101100", "0011111111111110", "0011111111111100"),
    # The stack plane runs on to the last slot below: no end is in sight there, nothing is added that way.
    ("runs to the edge", "0000001101000000", "11111011111101100", "0011111111111111", "0011111111000000"),
    # The count covers 8 of the 10 slots on the stack already: nothing is added.
    ("covered", "0001111111100000", "11111111111111111", "0011111111110000", "0001111111100000"),
    # No sheet counted at all: nothing is added.
    ("nothing counted", "0000000000000000", "11111111111111111", "0011111111111100", "0000000000000000"),
    # One hidden seam above is crossed; below, the stack ends with the last counted sheet.
    ("hidden seam", "0000001110000000", "11110111111111111", "0001111110000000", "0001111110000000"),
    # A spacer between two bundles: on the stack, between sheets, but no seam shows in it.
    ("spacer", "0011100000111000", "11111100001111111", "0011111111111000", "0011100000111000"),
    # Sheets in shadow between two bundles: half of their seams show, so they count.
    ("sheets in shadow", "0011100000111000", "11111101011111111", "0011111111111000", "0011111111111000"),
]
# slots_on_stack: 20 rows; the boundaries need rounding (4.5 goes to 4, 12.5 to 12) and clamping.
# Slot 1 is exactly half on the stack and counts, slot 3 is a quarter on it and does not, the
# last slot lies below the picture.
SLOT_BEATS = [-2, 4.5, 8, 12.5, 16, 23, 27]
SLOT_ROWS = "00001100111110001110"
SLOTS_ON = "011010"
# line_vote: lines that agree within one sheet, no majority, a full tie (the smaller count wins),
# a tie settled by the count more lines give exactly, and no lines at all.
VOTES = [
    ([12, 12, 13, 12, 0, 11, 12, 12], (12, 7)),
    ([10, 10, 14, 18, 22, 26], None),
    ([10, 10, 11, 11], (10, 4)),
    ([10, 11, 11], (11, 3)),
    ([], None),
]
# vote_columns: a wide face gives the full number of lines, each 44 columns (half a line is 22.5
# columns, rounded to 22); a narrow face gets one line per 4 columns. (width, s_x, columns)
COLUMNS = [
    (600, 1.0, [(3, 47), (53, 97), (103, 147), (153, 197), (203, 247), (253, 297),
                (303, 347), (353, 397), (403, 447), (453, 497), (503, 547), (553, 597)]),
    (11, 9.0, [(0, 4), (6, 10)]),
]

def bits(s):
    return np.array([c == "1" for c in s])

def text(a):
    return "".join("1" if v else "0" for v in a)

def same(what, got, want):
    print(what, '->', got if got == want else f'{got}, expected {want}')
    return got == want

def low_pile_depth():
    """A pile 0.2 m high on a floor, as the LiDAR sees it: 64 x 48 depth pixels, the floor 0.25 m
    below the camera, the pile's face 1 m away in rows 26 to 35 and columns 20 to 43."""
    w, h = 64, 48
    depth = np.zeros((h, w), dtype=np.float32)
    for v in range(26, h):
        depth[v, :] = 0.25 * 50 / (v + 0.5 - 24)
    depth[26:36, 20:44] = 1.0
    return depth.astype(np.float64), np.array([[50.0, 0, 32.0], [0, 50.0, 24.0], [0, 0, 1.0]])


def plane_checks():
    """The plane fit of a photo on a low pile that stands on a floor (StockSelfTest 7). Most
    LiDAR points of the box lie on the floor, so the plain fit takes the floor; with the tilt
    limit of a photo it takes the pile's face."""
    depth, Kd = low_pile_depth()
    box = (12.0, 24.0, 52.0, 48.0)
    plain = sc.plane_from_depth(depth, Kd, box)
    ok = same("plane without a tilt limit is the floor", bool(plain.from_depth and abs(plain.normal[1]) > 0.99), True)
    limited = sc.plane_from_depth(depth, Kd, box, max_tilt_deg=sc.PLANE_MAX_TILT_DEG)
    ok &= same("plane with the tilt limit is the pile's face",
               bool(limited.from_depth and abs(limited.normal[2]) > 0.99 and abs(limited.d - 1.0) < 0.01), True)
    return ok


def counter_checks():
    ok = True
    for name, sheets, seams, on, want in FILLS:
        ok &= same(f"fill {name}", text(sc.fill_stack(bits(sheets), bits(seams), bits(on))), want)
    ok &= same("slots on stack", text(sc.slots_on_stack(np.array(SLOT_BEATS, dtype=float), bits(SLOT_ROWS))), SLOTS_ON)
    for counts, want in VOTES:
        ok &= same(f"line vote {counts}", sc.line_vote(counts), want)
    for w, s_x, want in COLUMNS:
        ok &= same(f"vote columns {w} at {s_x} mm", [(int(a), int(b)) for a, b in sc.vote_columns(w, s_x)], want)
    return ok

if __name__ == "__main__":
    ok = True
    for kind, n, pitch, known in [("plywood", 24, 14.0, True), ("glass", 30, 9.0, True), ("mirror", 18, 10.0, False), ("plywood", 40, 12.0, False)]:
        f = face(kind, n, pitch)
        s_y = 0.4
        r = sc.analyze_face(f, s_y, 1.0, kind, known_t=pitch * s_y if known else None)
        print(kind, n, pitch, known, '->', r.count, r.confidence, round(r.thickness_mm, 2), r.snapped_mm)
        ok &= r.count == n
    # A short stack in a tall picture with the LiDAR face marked (StockSelfTest 2b).
    f = face("glass", 14, 9.0, width=120, top=40, bottom=30, seed=7)
    valid = np.array([40 <= r < 40 + 126 for r in range(f.shape[0])])
    r = sc.analyze_face(f, 5 / 9, 0.5, "glass", valid=valid, pitch_rows=valid)
    print("glass 14 short stack, tall picture ->", r.count, r.confidence, round(r.thickness_mm, 2))
    ok &= r.count == 14 and abs(r.thickness_mm - 5) <= 0.3
    # The LiDAR fill, the stack rows and the count along single lines (StockSelfTest 6).
    ok &= counter_checks()
    # The plane fit of a photo on a low pile (StockSelfTest 7).
    ok &= plane_checks()
    # The rows of a close-up sweep (StockSelfTest 8).
    import sweeprows
    sweep_failures = sweeprows.checks()
    for line in sweep_failures:
        print("sweep rows:", line)
    ok &= not sweep_failures
    print('ALL OK' if ok else 'FAIL')

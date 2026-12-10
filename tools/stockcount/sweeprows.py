"""Which rows of a close-up sweep are stack: the Python reference of the row rules in
ios/Sources/StockCount/Core/SweepRows.swift. The Swift code mirrors this file line by line.

    python sweeprows.py                    the checks (the app's self-test runs the same cases)
    python sweeprows.py --fixtures FILE    cases with their answers for the Swift parity test

While the phone moves along the stack, every row of the stack plane is probed with the LiDAR
on each frame. A probe sees a surface `delta` metres behind the plane (negative: in front of
it). A hand-built pile is not a plane: sheets stand proud of it or sit back by centimetres.
With one tolerance of 8 mm for everything (builds 9 to 14) both real sweeps of 2026-12-10 lost
their stack: on a pile of 24 sheets 44% of the pile's rows were "off the face", the longest
run of rows on it had rows off it on both sides after a second, so the sweep stopped by itself
two seconds after it began, and the saved face counted 6 with the right thickness given. The
same face with the rows of the pile taken as stack counts 24.

Rules:
  probe   sure: within the depth tolerance of the plane, or behind it by up to BACK_M (as in a
          photo). proud: in front of it by up to FRONT_M. deep: behind it by up to DEEP_M.
          near: in front by more. behind: behind by more (air, the wall).
  row     by its probes over all frames: sure when half of them are sure; out of line (proud
          or deep, whichever has more) when sure, proud and deep make up half; near when those
          and near make up half; else behind.
  stack   sure rows, and runs of rows out of line that belong to the pile: a proud run with
          stack on one side at least and nothing against it on the other (rows nearer still
          are the floor in front of the stack, which is proud of its face too and runs on
          toward the camera); a deep run with stack on both sides. A run that reaches the end
          of what was swept, or a row the LiDAR never saw, is pending: not stack yet, and no
          proof that the stack has ended. Rows at floor level (ARKit's floor plane) are floor
          when the LiDAR sees something in front of the plane there or nothing; a surface
          seen on or behind the plane cannot lie under the floor.
  ends    the longest run of stack rows, gaps up to JOIN_MM joined (never across a floor
          row). An end is seen when the sweep went on JOIN_MM past it and END_SEEN_MM of those
          rows are surely off the stack, or a floor row is among them.
  count   the counter gets the stack rows, widened at each end that faces air by the LiDAR's
          soft edge (SOFT_END of the distance): on the real sweep the top sheet was lost
          without it (23 for 24) and counted with 8 to 25 mm of it.
  finish  the sweep ends by itself when both ends are seen, the middle of the view has
          travelled MIN_TRAVEL_MM along the stack and has then rested for REST_SECONDS (a
          person stops at the end; a phone held still after Start has not swept anything, and
          where a gap splits a pile the phone is still moving).
"""
from __future__ import annotations

import random
import sys

FRONT_M = 0.15          # a sheet may stand this far proud of the stack face (as in a photo)
BACK_M = 0.03           # ... or sit back this far (as in a photo)
DEEP_M = 0.10           # ... or this far, when stack lies on both sides of it
JOIN_MM = 30.0          # rows off the stack no longer than this do not end it
END_SEEN_MM = 10.0      # this much of the rows just past an end must be surely off the stack
MIN_STACK_MM = 20.0     # shorter than this is no stack
FACE_SHARE = 4          # the LiDAR is trusted when one voted row in this many is stack
SOFT_END = 0.025        # a LiDAR edge is soft by this share of the distance
SOFT_END_MIN_MM = 8.0   # ... and by this much at least
REST_SECONDS = 1.5      # the view must rest this long at the end
REST_MM = 15.0          # ... within this much along the stack
MIN_TRAVEL_MM = 40.0    # ... after it has moved at least this far along the stack (in the app only)

# what a probe, or a row by its probes, shows of the stack plane
UNSEEN, SURE, PROUD, DEEP, NEAR, BEHIND = range(6)
KIND_CHARS = "-spdnx"
# a row after its neighbours were looked at (the first four are what the coverage bar draws)
S_UNSEEN, S_FACE, S_OFF, S_FLOOR, S_PENDING = range(5)
STATE_CHARS = ".FoLp"


def probe_kind(delta: float, plane_depth: float) -> int:
    """One LiDAR probe: `delta` = depth seen minus depth of the plane point, metres."""
    tol = max(0.008, 0.015 * plane_depth)
    if delta < -tol:
        return PROUD if delta > -FRONT_M else NEAR
    if delta <= max(tol, BACK_M):
        return SURE
    return DEEP if delta <= DEEP_M else BEHIND


def row_kind(sure: float, proud: float, deep: float, near: float, behind: float) -> int:
    """A row from its probe votes."""
    seen = sure + proud + deep + near + behind
    if seen <= 0:
        return UNSEEN
    if sure * 2 >= seen:
        return SURE
    if (sure + proud + deep) * 2 >= seen:
        return PROUD if proud >= deep else DEEP
    if (sure + proud + deep + near) * 2 >= seen:
        return NEAR
    return BEHIND


def resolve(kinds: list[int], floor: list[bool]) -> list[int]:
    """Row states from the row kinds and the floor flags (rows with floor votes)."""
    n = len(kinds)
    out = [S_UNSEEN] * n
    flag = [False] * n
    for j in range(n):
        k = kinds[j]
        flag[j] = floor[j] and k in (UNSEEN, PROUD, NEAR)
        if k == SURE:
            out[j] = S_FACE
        elif flag[j]:
            out[j] = S_FLOOR
        elif k == UNSEEN:
            out[j] = S_UNSEEN
        else:
            out[j] = S_OFF

    # What a run meets at row j: 2 stack, 1 nothing against it, 0 not known yet, -1 against it.
    def beside_proud(j: int) -> int:
        if j < 0 or j >= n:
            return 0
        if flag[j]:
            return -1
        k = kinds[j]
        if k == UNSEEN:
            return 0
        if k == SURE:
            return 2
        return 1 if k in (DEEP, BEHIND) else -1

    def beside_deep(j: int) -> int:
        if j < 0 or j >= n:
            return 0
        s = out[j]
        if s == S_FACE:
            return 2
        return 0 if s in (S_UNSEEN, S_PENDING) else -1

    for kind in (PROUD, DEEP):
        r = 0
        while r < n:
            if kinds[r] != kind or flag[r]:
                r += 1
                continue
            e = r
            while e + 1 < n and kinds[e + 1] == kind and not flag[e + 1]:
                e += 1
            if kind == PROUD:
                a, b = beside_proud(r - 1), beside_proud(e + 1)
            else:
                a, b = beside_deep(r - 1), beside_deep(e + 1)
            if a < 0 or b < 0:
                state = S_OFF
            elif a == 0 or b == 0:
                state = S_PENDING
            elif a == 2 or b == 2:
                state = S_FACE
            else:
                state = S_OFF
            for k in range(r, e + 1):
                out[k] = state
            r = e + 1
    return out


def stack_ends(states: list[int], s_y_mm: float) -> tuple[bool, bool, bool, tuple[int, int] | None]:
    """(top end seen, bottom end seen, floor at an end, (first, last) row of the stack run).
    'Top' is the end at the low row numbers. No run: the LiDAR saw too little face (glass and
    mirror can blind it) or the stack is shorter than MIN_STACK_MM."""
    n = len(states)
    voted = sum(1 for s in states if s != S_UNSEEN)
    face = sum(1 for s in states if s == S_FACE)
    if voted == 0 or face * FACE_SHARE < voted:
        return False, False, False, None
    join = max(1, int(JOIN_MM / s_y_mm))
    need = max(1, int(END_SEEN_MM / s_y_mm))
    best: tuple[int, int] | None = None
    start, last = 0, -1
    floor_since = False
    for r in range(n):
        s = states[r]
        if s == S_FLOOR:
            floor_since = True
        if s != S_FACE:
            continue
        if last < 0 or r - last - 1 > join or floor_since:
            start = r
        last = r
        floor_since = False
        if best is None or r - start > best[1] - best[0]:
            best = (start, r)
    if best is None or (best[1] - best[0] + 1) * s_y_mm < MIN_STACK_MM:
        return False, False, False, None
    a, b = best

    def seen(lo: int, hi: int) -> tuple[bool, bool]:
        """The rows lo..hi-1 just past an end: (end seen, floor among them)."""
        off, fl = 0, False
        for r in range(max(0, lo), min(n, hi)):
            if states[r] == S_OFF:
                off += 1
            elif states[r] == S_FLOOR:
                off += 1
                fl = True
        whole = lo >= 0 and hi <= n          # the sweep went on far enough past the end
        return (whole and off >= need) or fl, fl

    top, fl_top = seen(a - join - 1, a)
    bottom, fl_bottom = seen(b + 1, b + join + 2)
    return top, bottom, fl_top or fl_bottom, best


def soft_rows(distance_m: float, s_y_mm: float) -> int:
    """Rows by which a LiDAR edge is soft at this distance."""
    return int(max(SOFT_END_MIN_MM, SOFT_END * distance_m * 1000.0) / s_y_mm)


def counter_rows(states: list[int], kinds: list[int], soft: int) -> list[bool] | None:
    """The rows the counter may count on (and fills, and chooses the pitch on): stack rows and
    rows the LiDAR never saw, widened by up to `soft` rows where a stack row has air beside it.
    None when the LiDAR saw too little of the face to be trusted."""
    n = len(states)
    voted = sum(1 for s in states if s != S_UNSEEN)
    face = sum(1 for s in states if s == S_FACE)
    if voted * 2 < n or face * FACE_SHARE < voted:
        return None
    rows = [s in (S_FACE, S_UNSEEN) for s in states]

    def air(j: int) -> bool:
        return states[j] in (S_OFF, S_PENDING) and kinds[j] in (DEEP, BEHIND)

    for order in (range(n), range(n - 1, -1, -1)):
        budget = 0
        for j in order:
            if states[j] == S_FACE:
                budget = soft
            elif budget > 0 and air(j):
                rows[j] = True
                budget -= 1
            else:
                budget = 0
    return rows


def rested(times: list[float], positions_mm: list[float], now: float) -> bool:
    """Has the view stayed within REST_MM along the stack for the last REST_SECONDS?
    `times` and `positions_mm` are the samples kept, oldest first."""
    if not times or now - times[0] < REST_SECONDS:
        return False
    lo = hi = None
    for t, p in zip(times, positions_mm):
        if now - t <= REST_SECONDS:
            lo = p if lo is None else min(lo, p)
            hi = p if hi is None else max(hi, p)
    return lo is not None and hi - lo < REST_MM


def run_lengths(kinds: list[int], floor: list[bool], limit: int = 900) -> str:
    """The rows as runs for the log, e.g. 'x620 s40 d95 s30 P40': a letter per kind (capital,
    or '=' for an unseen row, when the row is at floor level) and the number of rows."""
    out: list[str] = []
    size = 0
    r, n = 0, len(kinds)
    while r < n:
        e = r
        while e + 1 < n and kinds[e + 1] == kinds[r] and floor[e + 1] == floor[r]:
            e += 1
        ch = KIND_CHARS[kinds[r]]
        if floor[r]:
            ch = "=" if ch == "-" else ch.upper()
        piece = f"{ch}{e - r + 1}"
        if size + len(piece) + 1 > limit:
            out.append("...")
            break
        out.append(piece)
        size += len(piece) + 1
        r = e + 1
    return " ".join(out)


# ---------------------------------------------------------------------------------------------
# Checks (the same cases as StockSelfTest.sweepRowChecks in Swift)

def kinds_of(s: str) -> list[int]:
    return [KIND_CHARS.index(ch) for ch in s]


def states_of(s: str) -> list[int]:
    return [STATE_CHARS.index(ch) for ch in s]


def text(states: list[int]) -> str:
    return "".join(STATE_CHARS[s] for s in states)


def bits(rows: list[bool] | None) -> str:
    return "-" if rows is None else "".join("1" if v else "0" for v in rows)


def checks() -> list[str]:
    failures: list[str] = []

    def expect(name: str, got, want) -> None:
        if got != want:
            failures.append(f"{name}: got {got}, expected {want}")

    def res(kinds: str, floor: str | None = None) -> str:
        k = kinds_of(kinds)
        return text(resolve(k, [ch == "1" for ch in floor] if floor else [False] * len(k)))

    def rows(kinds: str, soft: int) -> str:
        k = kinds_of(kinds)
        return bits(counter_rows(resolve(k, [False] * len(k)), k, soft))

    # probes: 0.3 m away the tolerance is 8 mm
    expect("probe flush", probe_kind(0.005, 0.3), SURE)
    expect("probe a little back", probe_kind(0.02, 0.3), SURE)
    expect("probe proud", probe_kind(-0.03, 0.3), PROUD)
    expect("probe deep", probe_kind(0.04, 0.3), DEEP)
    expect("probe near", probe_kind(-0.2, 0.3), NEAR)
    expect("probe behind", probe_kind(0.2, 0.3), BEHIND)
    expect("probe tolerance grows with distance", probe_kind(-0.012, 1.0), SURE)
    # rows
    expect("row sure", row_kind(2, 1, 0, 0, 1), SURE)
    expect("row proud", row_kind(1, 2, 0, 0, 1), PROUD)
    expect("row deep", row_kind(0, 1, 2, 0, 1), DEEP)
    expect("row near", row_kind(0, 1, 0, 2, 1), NEAR)
    expect("row behind", row_kind(0, 0, 1, 0, 3), BEHIND)
    expect("row unseen", row_kind(0, 0, 0, 0, 0), UNSEEN)
    # a pile with sheets that sit back and sheets that stand proud, the wall above, air below
    expect("sheets out of line inside the pile", res("xxxssddssppssxxx"), "oooFFFFFFFFFFooo")
    # the top sheet proud under open air is stack; set back deep it has stack on one side only
    expect("top sheet proud", res("xxppssss"), "ooFFFFFF")
    expect("top sheet set back deep", res("xxddssss"), "ooooFFFF")
    # rows out of line at the end of what was swept wait for what comes next
    expect("proud rows at the end of the sweep", res("ssssppp"), "FFFFppp")
    expect("deep rows at the end of the sweep", res("ssssdd"), "FFFFpp")
    expect("unseen rows beside a proud run", res("sspp--ss"), "FFpp..FF")
    # the floor in front of the stack: proud rows that run on to rows nearer still
    expect("floor without a floor plane", res("xxssssppppnn"), "ooFFFFoooooo")
    # the floor plane names proud and near rows, never a row flush with the face
    expect("floor plane", res("xxsssssppn", "0000001111"), "ooFFFFFLLL")
    # ... and never a row where the LiDAR sees a surface behind the plane
    expect("floor plane against the LiDAR", res("ssddss", "111111"), "FFFFFF")
    # something proud of the plane away from the stack
    expect("proud away from the stack", res("xxppxx"), "oooooo")
    # a deep run beside a proud run that joined
    expect("deep beside proud", res("ssddppss"), "FFFFFFFF")

    # ends: 1 mm rows. A 25 mm gap inside the pile does not end it; 40 mm of air past each end does
    st = [S_OFF] * 40 + [S_FACE] * 60 + [S_OFF] * 25 + [S_FACE] * 80 + [S_OFF] * 40
    expect("ends of a pile with a gap", stack_ends(st, 1.0), (True, True, False, (40, 204)))
    # the sweep has not gone far enough past the bottom end
    expect("bottom end not passed yet", stack_ends(st[:215], 1.0), (True, False, False, (40, 204)))
    # a gap wider than the join: two piles, the longer one is taken
    st = [S_OFF] * 40 + [S_FACE] * 60 + [S_OFF] * 45 + [S_FACE] * 80 + [S_OFF] * 40
    expect("two piles", stack_ends(st, 1.0), (True, True, False, (145, 224)))
    # the floor ends a pile at once
    st = [S_OFF] * 40 + [S_FACE] * 100 + [S_FLOOR] * 5
    expect("floor at the bottom", stack_ends(st, 1.0), (True, True, True, (40, 139)))
    # rows that wait are no proof of an end
    st = [S_OFF] * 40 + [S_FACE] * 100 + [S_PENDING] * 40
    expect("pending rows past the bottom", stack_ends(st, 1.0), (True, False, False, (40, 139)))
    # too little face among the voted rows: the LiDAR is not trusted
    st = [S_OFF] * 400 + [S_FACE] * 60 + [S_OFF] * 40
    expect("LiDAR blind", stack_ends(st, 1.0), (False, False, False, None))

    # the counter's rows: three soft rows at each end that faces air, none into the floor
    expect("soft ends", rows("xxxxxssssssssssssssssxxxxx", 3), "00111111111111111111111100")
    expect("no soft end into the floor", rows("xxxxxsssssssssssssssspppnn", 3), "00111111111111111111100000")
    expect("unseen rows count as stack", rows("----ssssss--xxxxxxxx", 2), "11111111111100000000")
    expect("too few rows voted", rows("--------------ssssxx", 2), "-")
    expect("too little face", rows("xxxxxxxxxxxxxxxxssxx", 2), "-")
    expect("soft rows at 0.59 m", soft_rows(0.59, 0.35), 42)
    expect("soft rows at 0.2 m", soft_rows(0.2, 0.2), 40)

    # rest: five samples half a second apart
    t = [0.0, 0.5, 1.0, 1.5, 2.0]
    expect("still moving", rested(t, [0.0, 40.0, 80.0, 82.0, 85.0], 2.0), False)
    expect("at rest", rested(t, [0.0, 80.0, 82.0, 85.0, 84.0], 2.0), True)
    expect("too little history", rested(t[2:], [82.0, 85.0, 84.0], 2.0), False)
    expect("no samples", rested([], [], 2.0), False)

    k = kinds_of("xxxsspp--n")
    expect("run lengths", run_lengths(k, [False] * 5 + [True] * 5), "x3 s2 P2 =2 N1")
    return failures


# ---------------------------------------------------------------------------------------------
# Cases with their answers for the Swift parity test (tools/stockcount/swift/main.swift)

def write_fixtures(path: str, n: int = 400, seed: int = 11) -> int:
    """One case per line:
      C kinds floor sY soft states ends first last rows   a sweep (ends: top, bottom, floor as 0/1)
      P delta depth kind                                    one probe
      V sure proud deep near behind kind                    one row's votes
      T now times positions rested                          the rest test (comma separated)
    """
    rng = random.Random(seed)
    lines: list[str] = []

    def sweep_case(kinds: list[int], floor: list[bool], s_y: str, soft: int) -> None:
        states = resolve(kinds, floor)
        top, bottom, fl, run = stack_ends(states, float(s_y))
        a, b = run if run else (-1, -1)
        lines.append(" ".join([
            "C", "".join(KIND_CHARS[k] for k in kinds), "".join("1" if f else "0" for f in floor), s_y, str(soft),
            text(states), f"{int(top)}{int(bottom)}{int(fl)}", str(a), str(b), bits(counter_rows(states, kinds, soft))]))

    for i in range(n):
        s_y = rng.choice(["0.35", "1.0", "2.5", "0.14"])
        scale = max(1, int(round(1.0 / float(s_y))))
        kinds: list[int] = []
        if i % 4 == 0:
            # any kinds in short runs
            for _ in range(rng.randint(1, 30)):
                kinds += [rng.randrange(6)] * rng.randint(1, 12 * scale)
        else:
            # a pile: background, sheets with stretches out of line, an end
            kinds += [rng.choice([BEHIND, BEHIND, UNSEEN, DEEP])] * rng.randint(0, 60 * scale)
            for _ in range(rng.randint(1, 12)):
                kinds += [SURE] * rng.randint(1, 50 * scale)
                if rng.random() < 0.7:
                    kinds += [rng.choice([PROUD, DEEP, DEEP, BEHIND, UNSEEN, NEAR])] * rng.randint(1, 45 * scale)
            tail = rng.randrange(4)
            if tail == 0:
                kinds += [PROUD] * rng.randint(1, 40 * scale) + [NEAR] * rng.randint(0, 40 * scale)
            elif tail == 1:
                kinds += [BEHIND] * rng.randint(0, 60 * scale)
            elif tail == 2:
                kinds += [DEEP] * rng.randint(1, 30 * scale)
        m = len(kinds)
        floor = [False] * m
        if rng.random() < 0.5:
            cut = rng.randint(0, m)
            for j in range(cut, m):
                floor[j] = True
        sweep_case(kinds, floor, s_y, rng.choice([0, 1, 3, 8 * scale, 40 * scale]))

    for delta in ["-0.2", "-0.15", "-0.1499", "-0.02", "-0.008", "-0.0081", "0.0", "0.008", "0.0081", "0.03", "0.0301",
                  "0.1", "0.1001", "0.5", "-0.03", "0.02"]:
        for depth in ["0.2", "0.3", "0.55", "1.0", "2.5"]:
            lines.append(f"P {delta} {depth} {KIND_CHARS[probe_kind(float(delta), float(depth))]}")
    for _ in range(200):
        v = [rng.randint(0, 6) if rng.random() < 0.6 else 0 for _ in range(5)]
        lines.append("V " + " ".join(str(x) for x in v) + " " + KIND_CHARS[row_kind(*v)])
    for _ in range(100):
        count = rng.randint(0, 30)
        t, pos = 0.0, 100.0
        times: list[str] = []
        positions: list[str] = []
        for _ in range(count):
            t += rng.choice([0.07, 0.07, 0.14, 0.3])
            pos += rng.choice([0.0, 0.5, -0.5, 2.0, 6.0, -3.0]) if rng.random() < 0.8 else rng.choice([20.0, -25.0])
            times.append(f"{t:.2f}")
            positions.append(f"{pos:.1f}")
        now = f"{t + rng.choice([0.0, 0.07, 1.0]):.2f}"
        got = rested([float(x) for x in times], [float(x) for x in positions], float(now))
        lines.append(f"T {now} {','.join(times) or '-'} {','.join(positions) or '-'} {int(got)}")

    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    return len(lines)


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--fixtures":
        print(f"sweep rows: {write_fixtures(sys.argv[2])} cases in {sys.argv[2]}")
        raise SystemExit(0)
    found = checks()
    print("sweep rows:", "ALL OK" if not found else f"{len(found)} FAILED")
    for line in found:
        print("  ", line)
    raise SystemExit(1 if found else 0)

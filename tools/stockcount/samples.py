"""Report on test stacks from the phone: what the person counted, what the on-screen check
found, what every reading counted, and the same faces counted again here by the Python
reference. Flags the human side too: counts typed after the app showed a number, checks
stopped early, groups confirmed too fast to have been looked at, disagreements.

    python tools/stockcount/samples.py samples/2026-12-20        # a pulled folder, or one test
    python tools/stockcount/samples.py samples --labels          # also write labels.json per test
    python tools/stockcount/samples.py samples --no-replay       # skip the photo replays (faster)

labels.json holds the checked reading's slots with the counter's own flag and the person's final
flag: the training data for refitting the slot classifier on real sheets.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import samplefiles as sf  # noqa: E402
import stackcount as sc  # noqa: E402

FAST_GROUP_S = 1.0   # a group of ten confirmed faster than this was not really looked at


def recount(face: sf.Face, material: str, known: float | None, catalog: list[float] | None,
            kind: str = "photo") -> sc.FaceResult:
    """The phone's count again: a sweep chooses the sheet pitch on its LiDAR face rows (tight at
    close range), a photo on the whole picture (its LiDAR rows are widened by 15 mm)."""
    m = material if material in sc.MATERIALS else "other"
    chroma = (face.cb, face.cr) if face.cb is not None else None
    pitch_rows = face.on_face if kind == "sweep" else None
    return sc.analyze_face(face.luma, face.s_y, face.s_x, m, known, catalog, valid=face.on_face, chroma=chroma,
                           pitch_rows=pitch_rows)


def reading_report(folder: Path, sample: dict, r: dict, replay_photos: bool) -> dict:
    kind = r["kind"]
    d = folder / kind
    out: dict = dict(kind=kind, phone=r.get("count"), phone_auto=r.get("autoCount"), conf=r.get("confidence"),
                     thickness=r.get("thicknessMM"), known=r.get("knownThickness"))
    result = sf.read_json(d / "result.json") if (d / "result.json").exists() else {}
    material = result.get("material") or sample["material"]
    catalog = result.get("catalog")
    if (d / "face.bin").exists():
        face = sf.read_face_bin(d / "face.bin")
        out["face"] = f"{face.luma.shape[1]}x{face.luma.shape[0]}"
        out["s_y"] = round(face.s_y, 4)
        out["python"] = recount(face, material, r.get("knownThickness"), catalog, kind).count
        if r.get("knownThickness"):
            out["python_auto"] = recount(face, material, None, catalog, kind).count
    if kind == "photo" and replay_photos and (d / "photo.heic").exists():
        try:
            import replay
            row = replay.replay(d, r.get("knownThickness"), material=material, final=sample.get("finalCount"))
            if row and row.get("replay") is not None:
                out["replay"] = row["replay"]
            elif row:
                out["replay_note"] = row.get("note", "")
        except Exception as e:  # noqa: BLE001
            out["replay_note"] = f"replay failed: {e}"
    if kind == "sweep":
        frames = sf.read_frames(d)
        missing = sum(1 for f in frames if not f.get("image") or not (d / "frames" / f["image"]).exists())
        size = sum(p.stat().st_size for p in (d / "frames").glob("*")) if (d / "frames").exists() else 0
        out["frames"] = f"{len(frames)} kept, {missing} missing, {size / 1e6:.0f} MB"
    return out


def human_flags(s: dict) -> list[str]:
    flags = []
    final, hand, hand2 = s.get("finalCount"), s.get("handCount"), s.get("handCount2")
    if hand is not None and not s.get("handCountFirst", True):
        flags.append("own count typed after the app's numbers were seen")
    if hand is not None and final is not None and hand != final:
        flags.append(f"own count off by {hand - final:+d} ({s.get('handSource', 'hand')})")
    if hand2 is not None and final is not None and hand2 != final:
        flags.append(f"second count off by {hand2 - final:+d}")
    c = s.get("check")
    if c:
        if not c.get("complete"):
            flags.append("check stopped early")
        fast = [a for a in c.get("answers", []) if a["step"].startswith("group") and a["answer"] == "correct"
                and a["seconds"] < FAST_GROUP_S]
        if fast:
            flags.append(f"{len(fast)} groups confirmed in under {FAST_GROUP_S:g} s")
        backs = sum(1 for a in c.get("answers", []) if a["answer"] == "back")
        if backs:
            flags.append(f"{backs} answers taken back")
    if s.get("status") in ("disputed", "handTwice"):
        flags.append(f"status {s['status']}: final {final} was picked by the person" if final is not None
                     else f"status {s['status']}: no final count")
    if s.get("thicknessAnswer"):
        settled = f", settled on {s['settledMM']} mm" if s.get("settledMM") else ""
        flags.append(f"thickness: measured {s.get('measuredMM', 0):.2f} mm vs chosen {s.get('thicknessMM')}: "
                     f"person said {s['thicknessAnswer']}{settled}")
    return flags


def write_labels(folder: Path, s: dict) -> str:
    c = s.get("check")
    if not c:
        return "no check"
    d = folder / c["reading"]
    name = "result-auto.json" if c.get("variant") == "auto" and (d / "result-auto.json").exists() else "result.json"
    if not (d / name).exists():
        return f"no {name}"
    result = sf.read_json(d / name)
    slots = result["count"]["slots"]
    final = c.get("slotSheets", [])
    if len(final) != len(slots):
        return f"slot count differs ({len(final)} labels, {len(slots)} slots)"
    rows = [dict(start=sf.num(sl["start"]), end=sf.num(sl["end"]), score=sf.num(sl["score"]),
                 similarity=sf.num(sl["similarity"]), on_face=sl["onFace"], counter=sl["sheet"], person=bool(f))
            for sl, f in zip(slots, final)]
    out = dict(sample=folder.name, material=s["material"], reading=c["reading"], variant=c.get("variant"),
               s_y=sf.num(result["count"]["sY"]), complete=c.get("complete"), extra_above=c.get("extraAbove", 0),
               extra_below=c.get("extraBelow", 0), group_offset=c.get("groupOffset", 0), slots=rows)
    (folder / "labels.json").write_text(json.dumps(out, indent=1), encoding="utf-8")
    changed = sum(1 for r in rows if r["counter"] != r["person"])
    return f"labels.json: {len(rows)} slots, {changed} changed by the person"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder")
    ap.add_argument("--labels", action="store_true", help="write labels.json next to each checked test")
    ap.add_argument("--no-replay", action="store_true", help="do not redo photo readings from photo.heic")
    a = ap.parse_args()
    folders = sf.sample_folders(Path(a.folder))
    if not folders:
        sys.exit(f"no test stacks (sample.json) under {a.folder}")
    tally: dict[str, dict[str, list[int]]] = {}
    statuses: dict[str, int] = {}
    for folder in folders:
        s = sf.read_json(folder / "sample.json")
        final = s.get("finalCount")
        statuses[s.get("status", "?")] = statuses.get(s.get("status", "?"), 0) + 1
        t = s.get("thicknessMM")
        print(f"\n== {folder.name}")
        print(f"   {s['material']} {t if t else 'thickness not sure'} mm, final {final} ({s.get('status')}), "
              f"own {s.get('handCount')} ({s.get('handSource')}), second {s.get('handCount2')}, "
              f"checked {(s.get('check') or {}).get('checkedCount')}, app {s.get('appVersion')}")
        if s.get("heightSheets"):
            print(f"   LiDAR height about {s['heightSheets']:.1f} sheets, measured pitch {s.get('measuredMM') or math.nan:.2f} mm")
        for r in s.get("readings", []):
            try:
                rr = reading_report(folder, s, r, not a.no_replay)
            except Exception as e:  # noqa: BLE001
                rr = dict(kind=r.get("kind"), error=str(e))
            print("   " + ", ".join(f"{k} {v}" for k, v in rr.items()))
            if final is not None:
                for key in ("phone", "phone_auto", "python", "python_auto", "replay"):
                    v = rr.get(key)
                    if isinstance(v, int):
                        tally.setdefault(f"{rr['kind']} {key}", {}).setdefault("d", []).append(v - final)
        for f in human_flags(s):
            print(f"   ! {f}")
        if a.labels:
            print("   " + write_labels(folder, s))
    print(f"\n{len(folders)} tests: " + ", ".join(f"{k} {v}" for k, v in sorted(statuses.items())))
    if tally:
        print("\nagainst the final count            n  exact  within 1  mean error")
        for key in sorted(tally):
            d = tally[key]["d"]
            print(f"  {key:30s} {len(d):3d}  {sum(x == 0 for x in d):5d}  {sum(abs(x) <= 1 for x in d):8d}  "
                  f"{sum(d) / len(d):+10.2f}")


if __name__ == "__main__":
    main()

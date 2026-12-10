"""Copy the test stacks off the phone over the USB cable, then print the report.

    python tools/stockcount/pull_samples.py                 # into samples/<date-time>/ (gitignored)
    python tools/stockcount/pull_samples.py --no-report
    python tools/stockcount/pull_samples.py --labels        # report and write labels.json per test

The phone must be unlocked and trust this computer; the Mapper app must be installed (its files
are read through the app's own container, the same way tools/phone_log.py reads the logs).
"""
from __future__ import annotations

import argparse
import datetime as dt
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
import phone_log  # noqa: E402


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", help="destination folder (default samples/<date-time>)")
    ap.add_argument("--no-report", action="store_true")
    ap.add_argument("--labels", action="store_true")
    a = ap.parse_args()
    out = Path(a.out) if a.out else ROOT / "samples" / dt.datetime.now().strftime("%Y-%m-%d_%H%M")
    out.mkdir(parents=True, exist_ok=True)
    bundle = phone_log.find_bundle()
    print(f"pulling Documents/Stock/Samples from {bundle} into {out} ...", flush=True)
    res = phone_log.pmd3("apps", "pull", bundle, "/Documents/Stock/Samples", str(out))
    if res.returncode != 0:
        sys.exit(f"pull failed: {(res.stderr or '').strip()[-500:]}")
    found = sorted(p.parent for p in out.rglob("sample.json") if not p.parent.name.startswith("."))
    size = sum(p.stat().st_size for p in out.rglob("*") if p.is_file())
    print(f"{len(found)} test stacks, {size / 1e6:.0f} MB")
    if not found:
        sys.exit("no test stacks on the phone yet (Stock Count > Test a Stack)")
    if not a.no_report:
        cmd = [sys.executable, str(HERE / "samples.py"), str(out)] + (["--labels"] if a.labels else [])
        subprocess.run(cmd, check=False)


if __name__ == "__main__":
    main()

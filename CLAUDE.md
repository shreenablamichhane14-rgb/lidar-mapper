# Mapper (lidar-mapper)

## Overview
Local-first iPhone LiDAR 3D mapping app: scan a room, a whole house (room by room), or an object, and get a textured realistic model, the raw LiDAR mesh, a clean architectural model, a 2D floor plan, measurements and professional exports. No account, no cloud, no subscription. Full brief: `docs/SPEC.txt` (source of truth for scope).

This repository is PUBLIC. Never commit personal data: no names of people, emails, Apple IDs, device identifiers (UDID, serials), home paths, tokens or keys. Machine- and person-specific notes live in `CLAUDE.local.md`, which is gitignored and exists only on the maintainer's PC. `tools/privacy_check.py` runs as a git pre-push hook there and blocks pushes that contain personal data.

## Current State (2026-09-28)
- Stock Count (2026-12-10, branch `feat/stock-count`, version 0.9 build 9, CI green, NOT yet run on a phone): counts plywood, glass and mirror sheets in a stack. Home screen > Stock Count. Two modes: Photo Count (one photo with LiDAR depth from about 1 m; depth gives the face plane, the mm scale and the rows that are on the stack, the camera counts the sheet edges) and Close-Up Sweep (ARKit world tracking, move the phone along the stack at 15 to 55 cm; frames are resampled onto the stack plane, aligned on the sheet edges and averaged into one long face; LiDAR and the floor plane mark rows that are not stack; finishes by itself 2 s after both ends are seen). Review screen marks every slot (tap to fix), recount at a chosen thickness, sizes and square feet, stocktakes in `Documents/Stock/<id>/` with the photo and straightened face as evidence, CSV and text export. Diagnostics runs the stock self-test.
- Stock Count accuracy on synthetic stacks (`tools/stockcount/evaluate.py face`, 40 per material): thickness given: plywood 52.5% exact, glass 65%, mirror 85%; auto thickness: plywood 27.5% (it can lock on the plies: choose the thickness for plywood), glass 65%, mirror 85%. Edge direction (`edge_eval.py`, 120 camera cases): 110 within 3 degrees, 5 gross errors (mostly standing glass, where the stack outline wins). Real photos have not been tried yet.
- CI: `.github/workflows/ios-build.yml` builds an unsigned IPA on macos-latest (Xcode 26.6, iOS 26 SDK) with XcodeGen; artifacts `Mapper-ipa` and `build-log`. Triggers: push to `main` touching `ios/`, or `workflow_dispatch` on any branch (feature branches use this). One in-progress build per ref. On failure the "Compiler errors" step prints every Swift error as `file:line:col: message`.
- Build 1 = skeleton: capability probe screen (ARKit mesh, scene depth, RoomPlan, Object Capture, photogrammetry support), LogStore, DebugServer (port 8765), haptics/device state, app icon. Deployment target iOS 18.0, Swift 5.9 language mode. Proves ARKit + RoomPlan + RealityKit Object Capture link on Xcode 26.6 (build time about 45 s).
- Merged from cloud sessions: `docs/TEST_PLAN.md` (on-device acceptance tests), `docs/UX_COPY.md` + `ios/Sources/Support/Copy.swift` (all user-facing text), `ios/Sources/Units/` (feet-inches and metric formatting, parsing, 40+ case self-test run at launch).
- Test device: iPhone 13 Pro Max (A15, 6 GB, LiDAR) on iOS 18.3.2. A second device on iOS 26 later.
- Build 2 (0.2) installed and run on the test device 2026-09-28: LiDAR mesh, scene depth, RoomPlan, Object Capture and on-device photogrammetry all reported supported; units self-test passed on device. Install is fully automatic when Sideloadly has the Apple ID session cached (no password prompt).
- Research pass (multi-agent, adversarially verified) in progress; output goes to `docs/RESEARCH.md`. Architecture follows in `docs/ARCHITECTURE.md` and `docs/MODULES.md`.

## Architecture / Key Files
| Path | Purpose |
|---|---|
| `docs/SPEC.txt` | Product brief (source of truth for scope) |
| `docs/RESEARCH.md` | Verified Apple API facts, gotchas, risks (generated) |
| `docs/TEST_PLAN.md` | On-device acceptance tests, measurement accuracy protocol, smoke list |
| `docs/UX_COPY.md` | Every on-screen string with guidance message priorities and display rules |
| `ios/project.yml` | XcodeGen spec: bundle `com.shreehub.mapper`, iOS 18.0, camera permission, file sharing on |
| `ios/Sources/MapperApp.swift` | Entry point, starts log + optional debug server |
| `ios/Sources/ContentView.swift` | Build 1 capability probe (to be replaced by the real home screen) |
| `ios/Sources/Support/` | LogStore (Documents/Logs/mapper-YYYY-MM-DD.log, 7 days), DebugServer (Wi-Fi log viewer, token), DeviceFeatures (haptics, thermal), SettingsKey, Copy (UI strings) |
| `ios/Sources/Units/` | UnitSystem/UnitPreferences, LengthFormat/AreaFormat/VolumeFormat/AngleFormat/Tolerance, LengthParser, UnitsSelfTest |
| `tools/ci.py` | Watch the GitHub Actions run for HEAD, print compiler errors as file:line, download the IPA to ~/Desktop/Mapper.ipa |
| `tools/phone_log.py` | Pull/follow the app log: `usb`, `wifi <ip> <token>`, `syslog` |
| `tools/sideload.py` | Drive Sideloadly (Windows) to install ~/Desktop/Mapper.ipa over USB; stops at the Apple ID password/2FA prompt for the human; Apple ID comes from `SIDELOAD_APPLE_ID` in the environment or ~/.env; `--dry-run` prints the plan |
| `tools/privacy_check.py` | Scans files and commit metadata for personal data using patterns from a local, gitignored file; used as a pre-push hook |
| `ios/Sources/StockCount/` | Stock Count screens: home and stocktakes (`StockHomeView`), photo capture (`StockCaptureView`, `StockCamera`), review (`StockReviewView`), sweep (`StockSweep` engine, `StockSweepView`), storage (`StockStore`), image conversion (`StockImageIO`) |
| `ios/Sources/StockCount/Core/` | The counter, Foundation and simd only: `StackMath`, `StackAnalyzer` (strips, pitch, slot features, LLR, Viterbi), `StackGeometry` (plane, edge direction, rectification), `SweepMosaic`, `StockModel`, `StockCopy` (all stock UI text), `StockSelfTest`. CI's `core-test` job compiles it alone with `tools/stockcount/swift/main.swift` and checks it against the Python reference |
| `tools/stockcount/` | Python reference `stackcount.py` (the Swift core mirrors it line by line), synthetic renderer `synth.py`, `evaluate.py face|camera [--known] --n N --jobs J` (STOCK_TEX and STOCK_EXTEND switch the newest slot features for A/B runs), `make_fixtures.py` for the parity test, `selftest_proto.py`, `edge_eval.py` and `family_eval.py` (edge direction experiments), `inspect_*.py` and `diag_*.py` for single cases |

## Build and install loop
1. Edit under `ios/`, commit, push. Feature branches: `gh workflow run ios-build --ref <branch>`.
2. `python tools/ci.py` waits for the run, prints errors or downloads `Mapper.ipa`.
3. `python tools/sideload.py` installs it over USB (free Apple ID signature lasts 7 days; re-sideload weekly).
4. Logs: `python tools/phone_log.py usb`.

## Rules for contributors and agents
- Swift 5.9 language mode, iOS 18.0 deployment target, native Apple frameworks only, no Swift packages.
- There is no Swift compiler on the maintainer's PC; every compile is a CI round trip. Use exact API names from `docs/RESEARCH.md`.
- All user-facing text comes from `Copy.swift`; all length/area/volume text from `ios/Sources/Units/`.
- Commit author identity: a GitHub noreply address or `Claude <noreply@anthropic.com>`. Do not add session links or personal details to commit messages.
- Writing style for docs: plain English, no em-dashes, no emojis.

## Recent Changes
- 2026-12-10: Stock Count added on `feat/stock-count` (build 9). Counting: robust strip profiles, autocorrelation pitch candidates checked by boundary tracking, per-slot features into a fitted LLR, median over strips, two-state Viterbi, a second pass calibrated on the clearest half; sheet bodies leave out the seam rows and one guarded slot may join each end of a run (fixes the last sheet next to the floor). Edge direction: the strongest family in a capped gradient-direction histogram, exact angle by line energy on a full-resolution crop (decimating erased thin glass seams). Projection profiles are anti-aliased (nearest-bin binning made moire).
- 2026-09-28: Repository made public with a fresh, sanitized history (the earlier private history is archived privately). Tools read personal settings from the environment. Privacy pre-push guard added.
- 2026-09-28: `tools/sideload.py` added. Quirk: `sideloadlydaemon.exe` keeps logging into the cwd it was first started from, so the script tails every known log location and treats the phone's app list (Path/SequenceNumber change) as the success signal.
- 2026-09-28: Project created from the brief. CI, skeleton, tools, icon. Research workflow launched. First cloud sessions: test plan, UX copy, units module.

## Known Issues / Next Steps
0. Stock Count: (a) first on-device run: install build 9, Diagnostics self-test, then real stacks with the thickness known and auto, photo and sweep; pull the log (`category stock`). (b) Edge direction: when a second family is close in strength (stack outline, straps), count along both and keep the better reading (`family_eval.py` measures it). (c) Plywood with auto thickness can count plies: limit auto to the shop's catalog or default plywood to its last thickness. (d) Merge `feat/stock-count` into `main` after the phone test.
1. Finish research, then architecture design (3 proposals, judges, synthesis, adversarial review), then parallel module implementation by cloud sessions, each compiling via `workflow_dispatch` on its own branch.
2. No compiler locally or in cloud sandboxes (download.swift.org is blocked there); CI is the compiler.

## Credentials / Config
No API keys needed (fully local app). `SIDELOAD_APPLE_ID` for the sideload tool lives in ~/.env on the maintainer's PC, never in the repo.

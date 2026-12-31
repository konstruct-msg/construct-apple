# Testing — repo-local tooling

The **method** (extract the decision, name the test after the incident, pin what must not fire,
verify by mutation, state what is not covered) is a project decision and lives in the vault:
`~/Code/construct-docs/decisions/testing-by-pure-decision.md`. Read it before writing tests.

This file holds only what is specific to this repository's tools — the parts that would rot if
they lived anywhere but next to the scripts.

---

## Running one class (mutation verification)

```bash
scripts/test_run.sh ConstructMessengerTests/FooTests
```

Scoped, no simulator clones (~40s vs ~65s). Several ids are separate arguments. The last line is
always `VERDICT: …` and the exit code follows it — read the verdict, not xcodebuild's status (the
script kills xcodebuild after the result line, because xcodebuild can finish and not exit):

| exit | verdict | meaning |
|---|---|---|
| 0 | `PASS n` | every test passed and every id asked for ran at least one |
| 1 | `FAIL n` | a test failed, or the run said TEST FAILED (a crash with no failed case says so) |
| 2 | `STALL` | no result within `STALL_SECONDS`; a diagnosis file is written |
| 3 | `NO-BUILD` | the build did not complete — **not** a passing mutation |
| 4 | `NO-TESTS` | zero tests ran, or a named id ran none: a misspelt class runs 0 tests and xcodebuild says TEST SUCCEEDED |
| 5 | `USAGE` | an id with whitespace — a list that arrived as one word (zsh does not split `$TESTS`) |

`scripts/test_run.sh --from-log FILE [ids…]` judges an existing log without running anything.

The stall that motivated the script was found 2026-08-11 (see its header): xcodebuild finishes a
failing run and then does not exit. The stall capture stays for whatever comes next.

## Running a mutation battery

```bash
python3 -I scripts/mutation_battery.py SPEC [--expect-survivor NAME …]
```

The block-sync core wiring and its one-time JSON migration have a checked-in spec:
`python3 -I scripts/mutation_battery.py scripts/mutations/block_sync.txt`.
Set `DEVICE` to an available simulator when the default is not an Xcode test destination.

The rules below are implemented there; the script's header lists which check covers which rule.
A spec is one block per mutation:

```
name: deliveryReceipt routes as a call signal
file: ConstructMessenger/Services/Messaging/ContentTypeRouting.swift
tests: ConstructMessengerTests/ContentTypeConformanceTests
find: case 14: return .deliveryReceipt
replace: case 14: return .callSignal
```

It runs the baseline first, refuses a `find` that does not occur exactly once, restores each file
from the bytes it read at start and proves the hash, aborts if any other app or test Swift file
changes mid-run, counts a kill only with a named failing test, and ends with a run on the restored
tree. Exit 0 = every mutation killed (or an expected survivor), 1 = a survivor, an inconclusive
run or a mutation that did not compile, 2 = aborted. Commit the files you mutate first: a dirty
target is refused, so a restore can never lose work.

The rules, for the record and for a battery the script cannot express:

A scripted battery — apply mutation, build, run, restore, repeat — lied three different ways in one
session on 2026-08-28, every time in the direction of "all killed". None of the three resembled the
others, so the rules below are mechanical rather than a matter of care.

**The baseline run is part of the battery.** It goes first and must be completely green. Without it
"mutation killed" means nothing: a battery whose first run died mid-build left its mutation in
the tree, the next script snapshotted *that* as its restore copy, and five runs then went on top of
a sixth, invisible mutation. The tell was one test red in every run including the clean one.

**Prove the restore copy on the way in.** `grep -q` for the unmutated line before starting, and
fail loudly if it is missing. And restore from that copy, never `git checkout --` — a file dirty
with real uncommitted work loses it (that is how a fix vanished mid-battery and had to be
re-applied).

**Rebuild after the final restore.** `test-without-building` reuses the last built product, which
is the last *mutation's* product. Two tests "failed" on a restored tree because the binary still
held the mutation.

**An unapplied mutation must stop the battery.** A `python3 -c` whose `assert` on the anchor fails
still lets the wrapper print its "nothing went red" line — which reads exactly like a killed
mutation. Check the exit status, or make the failure fatal.

**One battery at a time per file.** Source-text assertions read the file at test time; two batteries
overlapping on one file produce a red that belongs to neither.

**A mutation the tests cannot reach is not killed.** `isOurOwnAccount` was mutated in the production
line `userId == AuthSessionManager.shared.currentUserId`, which no test reaches — the
`ownAccountOverrideForTesting` branch returns first. The report read as "killed by another test".
Mutate the branch the tests actually execute, and record that the shadowed line stays uncovered.

## Counting tests

`scripts/test_run.sh` counts for you (unique, case-insensitive) — prefer it. By hand, a retried
clone prints some lines twice, so count **unique**:

```bash
grep -oiE "^Test case '[^']+' passed" "$LOG" | sort -u | wc -l
```

**`-i` is not optional.** The two run modes print different text: parallel clones print
`Test case 'FooTests.testBar()' passed`, a `-parallel-testing-enabled NO` run (the default here,
AGENTS.md) prints `Test Case '-[ConstructMessengerTests.FooTests testBar]' passed`.
Case-sensitively this answers **0** for a run where everything passed — the same shape of lie as
a build failure reading like "no test failed".

## The scheme matters

`ConstructMessenger` (and `Construct Messenger Beta`) run `ConstructMessengerTests`; use
`ConstructMessenger`, as `scripts/test_run.sh` does. `Construct Desktop` runs only its own
`Construct DesktopTests`, and `Konstruct Notifications` has no tests. A scheme that builds the app
without the test target runs zero tests and reports success.

## What CI does and does not cover

Every textual check is listed once, in `scripts/check_all.sh` (`--list` prints them):
localization, UI tokens, App Store metadata, build versions, fork pins, AGENTS.md paths and
symbols, platform imports in shared files, Beta build conditions, the privacy manifest. The pre-push hook runs it — install it once per clone with
`scripts/install_hooks.sh` — and `.github/workflows/checks.yml` calls the same script (ubuntu), plus
`--only privacy-manifest` on macOS for `plutil`. CI is the backstop for a push that skipped the
hook; it never runs a check the hook does not. A new `scripts/check_*` file that `check_all.sh`
does not list fails `check_all.sh`.

There is **no build or test job**, because the app links `ConstructCore.xcframework` and
`ConstructTransport.xcframework`, which are not in git and come from cross-compiling sibling Rust
repositories. A green CI badge therefore says nothing about whether the app compiles or the suite
passes — those are local, via `test_run.sh` or a full `xcodebuild test`.

## Both targets build

```bash
scripts/build_all.sh                       # iOS (simulator) + Construct Desktop, signing off
scripts/build_all.sh --frameworks-from ../construct-messenger   # in a worktree
scripts/build_all.sh --configuration Beta  # what TestFlight and the Desktop DMG compile
```

Beta compiles without `DEBUG` (`scripts/check_build_conditions.py`), so code that reaches a
`#if DEBUG` test seam or screen builds in Debug and fails only in Beta — build it after touching
one.

`ConstructMessenger/` is compiled into Construct Desktop too, except the files its
`membershipExceptions` name. The script first checks that every xcframework slice `Info.plist`
names is on disk (exit 3 otherwise), then prints `BUILD ios: OK|FAILED` and
`BUILD desktop: OK|FAILED` with the first errors. The textual half of this —
`scripts/check_desktop_sources.py`, in `check_all.sh` — fails on an iOS-only import (UIKit, CallKit,
BackgroundTasks) in a file Desktop compiles, or AppKit in one iOS compiles, outside a platform guard.

## Localization

```bash
scripts/check_localization.sh
```

Enforces the AGENTS.md rule that a new key lands in every locale — `en` plus `OTHER_LOCALES`
(`ru`, `ja`, `fr`, `hy-AM`) — in the same commit. Five checks, listed in the script's header: the
same key set in every locale, no key declared twice in one file, every literal
`NSLocalizedString("…")` / `LocalizedStringKey("…")` key in `ConstructMessenger/` and
`Construct Desktop/` resolves (an unresolved key is displayed to the user verbatim),
`InfoPlist.strings` covers every `*UsageDescription` in every locale, and a translation carries the
same format specifiers as its English source (a wrong one crashes in the locale nobody runs).

The resolve check was a **ratchet**: the keys already unresolved when it was written sat in
`BASELINE` so it could be enabled the same day. It fails on a new one, and on a `BASELINE` entry
that starts resolving. `BASELINE` has been empty since 2026-09-24.

Both behaviours were verified by mutation: an injected `NSLocalizedString("mutation_probe_key")`
and a key deleted from `ru.lproj` each turned the script red, and it went green again on restore.

## Privacy manifest

```bash
scripts/check_privacy_manifest.sh
```

Derives which required-reason APIs the source actually calls and fails if `PrivacyInfo.xcprivacy`
does not declare them. **Run it before any archive**: Apple checks this on the binary at upload
(ITMS-91053), so a gap surfaces after the build, after the archive, at the worst moment.

The manifest is hand-audited and the code is not. On 2026-08-11 the header read
"audited 2026-07-24" and was accurate for that date, while `ProcessInfo.systemUptime` had arrived
in the diagnostics on 2026-08-08. A document re-derived by hand every time someone adds a line
will drift again; this derives it in a second.

## Network diagnostics (`tests/`)

Python probes for the server/VEIL path, run from a laptop against a live deployment — not part of
the Xcode suite and not run by CI:

| Script | Answers |
|---|---|
| `tests/server_connectivity/test_connectivity.py` | can this host reach the gRPC endpoints at all |
| `tests/server_connectivity/test_bidi_soak.py` | does a bidirectional stream survive a long run |
| `tests/server_connectivity/check_relay.py` | is a VEIL relay reachable and serving |
| `tests/server_connectivity/run_device_path.sh` | the path a device takes, end to end |
| `tests/dpi_probe.py` | what a DPI middlebox does to our traffic |
| `tests/msk_relay_diag.py` | relay diagnosis from inside a filtered network |

See `tests/server_connectivity/README.md`.

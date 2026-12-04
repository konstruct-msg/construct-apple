#!/usr/bin/env python3
"""check_core_pin.py — which construct-core this app is built against, and whether it should move.

The Swift bindings in ConstructMessenger/ and the ConstructCore.xcframework must come from cores
with the same exported API. When they do not, everything compiles and links, and the app dies at
launch on UniFFI's checksum check. Nothing in this repo used to record which core that was: the
xcframework is built from whatever the sibling clone has checked out, and while the core is being
refactored that changes several times a day.

So, as on Android (construct-android `construct-core.lock`), `construct-core.lock` names one
published core build, and the bindings are that release's own (`construct-core-ios-bindings.tar.gz`,
which construct-core's CI publishes with every build of main):

  check            the committed bindings are the locked release's, byte for byte (check_all.sh:
                   the pre-push hook and CI). Offline: the lock carries their SHA-256.
  slices           every xcframework slice is a build of the locked core's version (build_all.sh,
                   build_crypto_lib.sh). A core that changes its exported API changes its version
                   (construct-core AGENTS.md §5), so the version is what must agree; another commit
                   of the same version is only a warning.
  fetch [STAMP]    install the bindings and the libraries of STAMP (default: the lock's; `latest`: the
                   newest release) and rewrite the lock.
  libs [--if-needed]  install the locked release's libraries into ConstructCore.xcframework: the
                   core's CI builds them (`construct-core-apple.tar.gz`), so nobody needs Rust to build
                   the app. `--if-needed` does nothing when every slice already is the locked build
                   (build_all.sh, and the scheme's pre-action before every Xcode build).
  latest           is a newer core out, and does this repo have to move to it? Prints, never fails:
                   build_all.sh and build_crypto_lib.sh call it so whoever builds hears about it.
  issue [--dry-run]  scheduled (core-release.yml): one issue while the newest core's bindings differ
                   from ours, closed when they no longer do — so a team hears it once, not per build.
  self-test

"Move" means the newest release's bindings differ from ours. A newer commit of the core with the
same bindings (a refactor inside the core) asks nothing of this repo: an xcframework from either
links against these bindings.

`./build_crypto_lib.sh --all` still builds the slices from a core clone — for an unreleased core
(`CONSTRUCT_CORE_UNPINNED=1`). A release's slices are pinned by the SHA-256 of their archive in the
lock, as the bindings are by theirs.
"""

import hashlib
import io
import json
import mmap
import os
import re
import subprocess
import sys
import tarfile
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOCK = ROOT / "construct-core.lock"
BINDINGS_DIR = ROOT / "ConstructMessenger"
FILES = ("construct_core.swift", "construct_coreFFI.h", "construct_coreFFI.modulemap")
REPO = "konstruct-msg/construct-core"
ASSET = "construct-core-ios-bindings.tar.gz"
APPLE_ASSET = "construct-core-apple.tar.gz"
APPLE_KEY = f"SHA256_{APPLE_ASSET}"
XCFW = ROOT / "ConstructCore.xcframework"
SLICES = (
    "ios-arm64/libconstruct_core.a",
    "ios-arm64_x86_64-simulator/libconstruct_core_sim.a",
    "macos-arm64/libconstruct_core_mac.a",
)
STAMP_MARK = b"CONSTRUCT_CORE_VERSION="
LABEL = "construct-core"
ISSUE_PREFIX = "construct-core release: "
LOCK_HEADER = """\
# The construct-core build this app is built against: its published Swift bindings are the ones in
# ConstructMessenger/, and its published libraries are ConstructCore.xcframework's slices
# (`scripts/check_core_pin.py libs`). Written by `scripts/check_core_pin.py fetch`; checked by
# `scripts/check_core_pin.py check` and `slices`. Moving it is a reviewed change, like
# construct-android's construct-core.lock.
"""


class Failure(Exception):
    pass


# ── pure parts (self-test covers these) ──────────────────────────────────────────────────────────

def parse_stamp(stamp):
    """`0.86.0+678d69af0339` → ((0, 86, 0), "678d69af0339"), or None."""
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)\+([0-9a-f]{12})", stamp.strip())
    if not m:
        return None
    return (int(m[1]), int(m[2]), int(m[3])), m[4]


def version_of(stamp):
    parsed = parse_stamp(stamp)
    return ".".join(map(str, parsed[0])) if parsed else None


def parse_lock(text):
    values = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            raise Failure(f"construct-core.lock: not KEY=VALUE: {line!r}")
        values[key.strip()] = value.strip()
    stamp = values.get("CONSTRUCT_CORE_VERSION", "")
    if not parse_stamp(stamp):
        raise Failure(f"construct-core.lock: CONSTRUCT_CORE_VERSION {stamp!r} is not a core stamp (0.86.0+<12 hex>)")
    shas = {}
    for name in FILES:
        sha = values.get(f"SHA256_{name}", "")
        if not re.fullmatch(r"[0-9a-f]{64}", sha):
            raise Failure(f"construct-core.lock: SHA256_{name} missing or malformed")
        shas[name] = sha
    return stamp, shas


def format_lock(stamp, shas, apple_sha=None):
    lines = [LOCK_HEADER, f"CONSTRUCT_CORE_VERSION={stamp}"]
    lines += [f"SHA256_{name}={shas[name]}" for name in FILES]
    if apple_sha:
        lines.append(f"{APPLE_KEY}={apple_sha}")
    return "\n".join(lines) + "\n"


def lock_apple_sha(text):
    """The SHA-256 of the locked release's library archive; None in a lock from before releases
    published libraries (construct-core 0.87)."""
    for line in text.splitlines():
        key, sep, value = line.strip().partition("=")
        if sep and key.strip() == APPLE_KEY:
            value = value.strip()
            if not re.fullmatch(r"[0-9a-f]{64}", value):
                raise Failure(f"construct-core.lock: {APPLE_KEY} malformed")
            return value
    return None


def newest(releases):
    """The newest core build among release dicts (`tag_name`, `published_at`, `draft`): the highest
    version, and of builds of one version the latest published."""
    builds = []
    for r in releases:
        if r.get("draft"):
            continue
        parsed = parse_stamp(r.get("tag_name", ""))
        if parsed:
            builds.append((parsed[0], r.get("published_at") or "", r["tag_name"].lstrip("v")))
    return max(builds)[2] if builds else None


def verdict(locked_stamp, locked_shas, newest_stamp, newest_shas):
    """`current` (the newest is ours), `same-bindings` (newer, nothing to do), or `move`."""
    if newest_stamp is None or newest_stamp == locked_stamp:
        return "current"
    if parse_stamp(newest_stamp)[0] < parse_stamp(locked_stamp)[0]:
        return "current"  # the lock is ahead of what is published: nothing newer
    return "same-bindings" if newest_shas == locked_shas else "move"


def slice_problem(locked_stamp, slice_stamp):
    """None when a slice built from `slice_stamp` links against the locked bindings, else why not.
    Returns ("error"|"warning", text)."""
    if slice_stamp is None:
        return "error", "carries no core stamp (a core older than construct-core 847067f)"
    if version_of(slice_stamp) != version_of(locked_stamp):
        return "error", (f"is construct-core {slice_stamp}, the bindings are {locked_stamp}: the app would "
                         f"die at launch on UniFFI's checksum check")
    if slice_stamp != locked_stamp:
        return "warning", (f"is construct-core {slice_stamp}, the lock says {locked_stamp} — the same version, "
                           f"so the same exported API; rebuild from {parse_stamp(locked_stamp)[1]} to ship the locked core")
    return None


def bindings_from_archive(data):
    """The three files from a release's bindings archive, by name. Reads only those members."""
    out = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for name in FILES:
            member = tar.getmember(f"ios/{name}")
            if not member.isfile():
                raise Failure(f"{ASSET}: ios/{name} is not a file")
            out[name] = tar.extractfile(member).read()
    return out


def stamp_in(data):
    """The `CONSTRUCT_CORE_VERSION=` stamp a core build carries, or None."""
    at = data.find(STAMP_MARK)
    if at < 0:
        return None
    end = at + len(STAMP_MARK)
    stop = end
    while stop < len(data) and stop - end < 64 and data[stop:stop + 1] not in (b"\0", b"\n", b" "):
        stop += 1
    return data[end:stop].decode("ascii", "replace")


def slices_from_archive(data, stamp):
    """The three slices from a release's library archive (`apple/<slice>`), each checked to be a
    build of `stamp`: the archive is that release's, so anything else is a wrong asset."""
    out = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        for name in SLICES:
            try:
                member = tar.getmember(f"apple/{name}")
            except KeyError:
                raise Failure(f"{APPLE_ASSET}: apple/{name} is missing")
            if not member.isfile():
                raise Failure(f"{APPLE_ASSET}: apple/{name} is not a file")
            out[name] = tar.extractfile(member).read()
            found = stamp_in(out[name])
            if found != stamp:
                raise Failure(f"{APPLE_ASSET}: apple/{name} is construct-core {found}, not {stamp}")
    return out


def libs_due(locked_stamp, found):
    """Whether the slices on disk (`found`: slice → its stamp, None when absent or unstamped) must be
    replaced by the locked release's."""
    return any(found.get(name) != locked_stamp for name in SLICES)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


# ── I/O ──────────────────────────────────────────────────────────────────────────────────────────

def http_get(url, timeout, accept=None):
    req = urllib.request.Request(url, headers={"User-Agent": "construct-apple-core-pin"})
    if accept:
        req.add_header("Accept", accept)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def download_bindings(stamp, timeout=30):
    url = f"https://github.com/{REPO}/releases/download/v{stamp}/{ASSET}"
    try:
        return bindings_from_archive(http_get(url, timeout))
    except urllib.error.HTTPError as e:
        raise Failure(f"no published bindings for construct-core {stamp} ({e.code} at {url})")


def newest_release(timeout):
    """Through `gh` when it is signed in (a developer's machine, CI): GitHub allows an anonymous
    address 60 API calls an hour, shared by everyone behind it. Anonymous otherwise."""
    path = f"repos/{REPO}/releases?per_page=50"
    try:
        out = subprocess.run(["gh", "api", path], capture_output=True, text=True, timeout=timeout)
        if out.returncode == 0:
            return newest(json.loads(out.stdout))
    except (OSError, subprocess.TimeoutExpired):
        pass
    try:
        data = http_get(f"https://api.github.com/{path}", timeout, accept="application/vnd.github+json")
    except urllib.error.HTTPError as e:
        raise Failure(f"GitHub refused the release list ({e.code} {e.reason})")
    return newest(json.loads(data))


def read_lock():
    if not LOCK.exists():
        raise Failure("construct-core.lock is missing: `scripts/check_core_pin.py fetch <stamp>` writes it")
    return parse_lock(LOCK.read_text())


def slice_stamp(path):
    if not path.is_file() or path.stat().st_size == 0:
        return None
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
        return stamp_in(m)


def download_libs(stamp, want_sha=None, timeout=120):
    """The locked release's slices, after checking the archive against the lock's SHA-256."""
    url = f"https://github.com/{REPO}/releases/download/v{stamp}/{APPLE_ASSET}"
    try:
        data = http_get(url, timeout)
    except urllib.error.HTTPError as e:
        raise Failure(f"construct-core {stamp} published no libraries ({e.code} at {url}); "
                      f"releases carry them from 0.87")
    if want_sha and sha256(data) != want_sha:
        raise Failure(f"{APPLE_ASSET} of construct-core {stamp} is not the archive construct-core.lock pins "
                      f"(SHA-256 {sha256(data)[:12]}…, lock {want_sha[:12]}…)")
    return sha256(data), slices_from_archive(data, stamp)


def install_slices(slices):
    for name, data in slices.items():
        dest = XCFW / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        tmp = dest.with_name(dest.name + ".part")
        tmp.write_bytes(data)
        os.replace(tmp, dest)


def core_clone():
    for p in (os.environ.get("CONSTRUCT_CORE_PATH"), str(Path.home() / "Code/construct-core"),
              str(ROOT.parent / "construct-core")):
        if p and (Path(p) / "Cargo.toml").exists():
            return Path(p)
    return None


def next_steps(stamp):
    sha = parse_stamp(stamp)[1]
    where = core_clone() or Path("~/Code/construct-core")
    lines = ["  then install that release's libraries:",
             "    scripts/check_core_pin.py libs",
             f"  (or build them from a core clone at {sha}: git -C {where} switch --detach {sha} && "
             f"./build_crypto_lib.sh --all)"]
    return "\n".join(lines)


# ── commands ─────────────────────────────────────────────────────────────────────────────────────

def cmd_check():
    stamp, shas = read_lock()
    wrong = [n for n in FILES if sha256((BINDINGS_DIR / n).read_bytes()) != shas[n]]
    if wrong:
        print(f"error: {', '.join('ConstructMessenger/' + n for n in wrong)} "
              f"{'is' if len(wrong) == 1 else 'are'} not the bindings of construct-core {stamp} (construct-core.lock).")
        print("  Bindings come from a published core: scripts/check_core_pin.py fetch <stamp>.")
        print("  Generated from an unreleased core (generate_swift_bindings.sh), they wait for its release.")
        return 1
    print(f"core-pin: bindings are construct-core {stamp}'s")
    return 0


def cmd_slices():
    stamp, _ = read_lock()
    present = [s for s in SLICES if (XCFW / s).is_file() and (XCFW / s).stat().st_size > 0]
    if not present:
        print(f"error: ConstructCore.xcframework has no libraries: scripts/check_core_pin.py libs installs "
              f"construct-core {stamp}'s")
        return 1
    errors = 0
    for s in present:
        found = slice_stamp(XCFW / s)
        problem = slice_problem(stamp, found)
        if problem is None:
            print(f"core-pin: {s.split('/')[0]} is construct-core {found}")
            continue
        level, text = problem
        print(f"{level}: ConstructCore {s.split('/')[0]} {text}")
        errors += level == "error"
    if errors:
        print(f"  Build it from construct-core {stamp}:")
        print(next_steps(stamp).split("\n", 1)[1])
        return 1
    return 0


def cmd_fetch(arg):
    if arg in (None, ""):
        stamp, _ = read_lock()
    elif arg == "latest":
        stamp = newest_release(timeout=15)
        if stamp is None:
            raise Failure(f"{REPO} has no published builds")
    else:
        if not parse_stamp(arg):
            raise Failure(f"{arg!r} is not a core stamp (0.86.0+<12 hex>)")
        stamp = arg.lstrip("v")
    files = download_bindings(stamp)
    apple_sha, slices = download_libs(stamp)
    install_slices(slices)
    for name, data in files.items():
        (BINDINGS_DIR / name).write_bytes(data)
    LOCK.write_text(format_lock(stamp, {n: sha256(d) for n, d in files.items()}, apple_sha))
    print(f"installed the bindings and the libraries of construct-core {stamp} and wrote construct-core.lock")
    return 0


def cmd_libs(if_needed):
    stamp, _ = read_lock()
    want = lock_apple_sha(LOCK.read_text())
    if want is None and if_needed:
        print(f"core-pin: construct-core.lock ({stamp}) pins no libraries (releases publish them from 0.87): "
              f"the slices on disk are checked, not replaced")
        return 0
    if want is None:
        raise Failure(f"construct-core.lock ({stamp}) pins no libraries: releases publish them from 0.87 — "
                      f"move the lock (scripts/check_core_pin.py fetch <stamp>) or ./build_crypto_lib.sh --all")
    if if_needed and not libs_due(stamp, {s: slice_stamp(XCFW / s) for s in SLICES}):
        print(f"core-pin: ConstructCore.xcframework is construct-core {stamp}")
        return 0
    _, slices = download_libs(stamp, want)
    install_slices(slices)
    print(f"core-pin: installed construct-core {stamp}'s libraries into ConstructCore.xcframework")
    return 0


def cmd_latest():
    try:
        stamp, shas = read_lock()
    except Failure as e:
        print(f"core-pin: {e}")
        return 0
    try:
        top = newest_release(timeout=5)
        verdict_ = verdict(stamp, shas, top, None if top in (None, stamp) else
                           {n: sha256(d) for n, d in download_bindings(top, timeout=10).items()})
    except (OSError, Failure, ValueError) as e:
        print(f"core-pin: could not ask {REPO} for its newest build ({e}) — not checked")
        return 0
    if verdict_ == "current":
        print(f"core-pin: construct-core {stamp} is the newest build")
    elif verdict_ == "same-bindings":
        print(f"core-pin: construct-core {top} is out; its bindings are the same as {stamp}'s — nothing to move")
    else:
        bar = "━" * 78
        print(bar)
        print(f"  construct-core {top} is out, and its API differs from {stamp}, which this repo is on.")
        print(f"  Work against it: scripts/check_core_pin.py fetch {top}")
        print(next_steps(top))
        print("  and commit the bindings with construct-core.lock in their own PR.")
        print(bar)
    return 0


def gh(*args, check=True):
    return subprocess.run(["gh", *args], check=check, capture_output=True, text=True).stdout


def cmd_issue(dry_run):
    stamp, shas = read_lock()
    top = newest_release(timeout=30)
    top_shas = None if top in (None, stamp) else {n: sha256(d) for n, d in download_bindings(top).items()}
    v = verdict(stamp, shas, top, top_shas)
    print(f"core-pin: lock {stamp}, newest {top}: {v}")
    if dry_run:
        return 0
    gh("label", "create", LABEL, "--color", "BFD4F2",
       "--description", "construct-core published an API this app is not on yet", check=False)
    open_issues = json.loads(gh("issue", "list", "--label", LABEL, "--state", "open",
                                "--json", "number,title", "--limit", "50"))
    mine = [i for i in open_issues if i["title"].startswith(ISSUE_PREFIX)]
    if v != "move":
        for i in mine:
            gh("issue", "close", str(i["number"]), "--comment",
               f"construct-core.lock is on {stamp}; the newest build ({top}) asks nothing more.")
        return 0
    title = f"{ISSUE_PREFIX}{top} changes the API (app on {stamp})"
    body = (
        f"construct-core published **{top}**, and its Swift bindings differ from those of **{stamp}**, "
        f"which `construct-core.lock` pins. Work that needs the new API waits for the move; work that "
        f"does not is unaffected until then.\n\n"
        f"- Release: https://github.com/{REPO}/releases/tag/v{top}\n"
        f"- Changes: https://github.com/{REPO}/compare/{parse_stamp(stamp)[1]}...{parse_stamp(top)[1]}\n"
        f"- To move, in one PR: `scripts/check_core_pin.py fetch {top}` (bindings and libraries), "
        f"fix what the new API breaks, `scripts/build_all.sh` and the full test run.\n\n"
        f"This issue is kept current by `.github/workflows/core-release.yml` and closes itself when "
        f"the lock catches up."
    )
    if any(i["title"] == title for i in mine):
        return 0
    if mine:
        n = str(mine[0]["number"])
        gh("issue", "edit", n, "--title", title, "--body", body)
        gh("issue", "comment", n, "--body", f"construct-core moved on to {top}.")
    else:
        gh("issue", "create", "--title", title, "--body", body, "--label", LABEL)
    return 0


def self_test():
    a, b = "0.86.0+678d69af0339", "0.86.0+2935e6c37b3b"
    assert parse_stamp(a) == ((0, 86, 0), "678d69af0339")
    assert parse_stamp("v" + a) == parse_stamp(a)
    assert parse_stamp("0.86.0") is None and parse_stamp("0.86.0+XYZ") is None
    assert version_of(b) == "0.86.0"

    shas = {n: f"{i}" * 64 for i, n in enumerate(FILES)}
    text = format_lock(a, shas)
    assert parse_lock(text) == (a, shas)
    for broken in (text.replace(a, "0.86"), text.replace(f"SHA256_{FILES[0]}", "SHA_X")):
        try:
            parse_lock(broken)
            raise AssertionError("a broken lock parsed")
        except Failure:
            pass

    rel = lambda tag, at, draft=False: {"tag_name": "v" + tag, "published_at": at, "draft": draft}
    assert newest([rel(a, "2026-12-03T14"), rel(b, "2026-12-03T16"), rel("0.85.0+3480f65f1e67", "2026-12-03T18")]) == b
    assert newest([rel("0.87.0+aaaaaaaaaaaa", "2026-12-04", draft=True), rel(a, "2026-12-03")]) == a
    assert newest([rel("0.9.0+bbbbbbbbbbbb", "x"), rel("0.10.0+cccccccccccc", "a")]) == "0.10.0+cccccccccccc"
    assert newest([{"tag_name": "nightly"}]) is None

    other = dict(shas, **{FILES[0]: "f" * 64})
    assert verdict(a, shas, a, None) == "current"
    assert verdict(a, shas, None, None) == "current"
    assert verdict(a, shas, b, shas) == "same-bindings"
    assert verdict(a, shas, "0.87.0+dddddddddddd", other) == "move"
    assert verdict("0.87.0+dddddddddddd", shas, a, other) == "current"

    assert slice_problem(a, a) is None
    assert slice_problem(a, b)[0] == "warning"
    assert slice_problem(a, "0.85.0+3480f65f1e67")[0] == "error"
    assert slice_problem(a, None)[0] == "error"

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for name in FILES:
            data = name.encode()
            info = tarfile.TarInfo(f"ios/{name}")
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    assert bindings_from_archive(buf.getvalue()) == {n: n.encode() for n in FILES}

    apple = "c" * 64
    with_libs = format_lock(a, shas, apple)
    assert parse_lock(with_libs) == (a, shas) and lock_apple_sha(with_libs) == apple
    assert lock_apple_sha(text) is None
    try:
        lock_apple_sha(with_libs.replace(apple, "c" * 63))
        raise AssertionError("a malformed library pin parsed")
    except Failure:
        pass

    assert stamp_in(b"..\0" + STAMP_MARK + a.encode() + b"\0rest") == a
    assert stamp_in(b"no stamp here") is None

    def archive(stamps, skip=None):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            for name, st in zip(SLICES, stamps):
                if name == skip:
                    continue
                data = b"lib\0" + STAMP_MARK + st.encode() + b"\0"
                info = tarfile.TarInfo(f"apple/{name}")
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        return buf.getvalue()
    got = slices_from_archive(archive([a] * 3), a)
    assert set(got) == set(SLICES) and all(stamp_in(d) == a for d in got.values())
    for broken in (archive([a, b, a]), archive([a] * 3, skip=SLICES[2])):
        try:
            slices_from_archive(broken, a)
            raise AssertionError("an archive with a wrong or missing slice was taken")
        except Failure:
            pass

    assert not libs_due(a, {s: a for s in SLICES})
    assert libs_due(a, {s: a for s in SLICES[:2]})
    assert libs_due(a, dict({s: a for s in SLICES}, **{SLICES[1]: b}))
    assert libs_due(a, {s: None for s in SLICES})
    print("check_core_pin self-test: ok")
    return 0


def main(argv):
    cmd = argv[1] if len(argv) > 1 else "check"
    try:
        if cmd == "check":
            return cmd_check()
        if cmd == "slices":
            return cmd_slices()
        if cmd == "fetch":
            return cmd_fetch(argv[2] if len(argv) > 2 else None)
        if cmd == "libs":
            return cmd_libs(if_needed="--if-needed" in argv)
        if cmd == "latest":
            return cmd_latest()
        if cmd == "issue":
            return cmd_issue(dry_run="--dry-run" in argv)
        if cmd == "self-test":
            return self_test()
    except Failure as e:
        print(f"error: {e}")
        return 1
    print(f"usage: {argv[0]} check | slices | fetch [STAMP|latest] | libs [--if-needed] | latest | "
          f"issue [--dry-run] | self-test")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))

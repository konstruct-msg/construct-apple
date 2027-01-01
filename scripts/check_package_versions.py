#!/usr/bin/env python3
"""An archive is built with the package versions of the commit, not with what Xcode picked.

  check_package_versions.py archive [DIR]  the packages checked out for a build are the committed pins
  check_package_versions.py self-test      the comparison

Xcode rewrites Package.resolved when it likes. On 2027-01-01 the owner's folder went to a local
`main` of July and back; Xcode took some pins from there, moved the rest to the newest releases
(swift-crypto 4.5.1 -> 5.4.0, swift-protobuf 1.38.1 -> 1.35.0) and the TestFlight build 842 went
out with libraries no test had run with. Nothing said so: the archive was green.

`archive` reads what is checked out (SourcePackages/workspace-state.json), not the file in the
working copy: the file can be put back while the build still has the other packages. Xcode runs it
in the app target's "Check build number" phase, on Archive only; scripts/build_desktop_dmg.sh runs
it for the Mac app. DIR is any folder inside the build's DerivedData, $BUILD_DIR by default.
"""
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOLVED = "ConstructMessenger.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"


def label(state):
    return state.get("version") or state.get("branch") or state["revision"][:12]


def pinned(text):
    """identity -> (revision, what to call it), from Package.resolved."""
    return {p["identity"]: (p["state"]["revision"], label(p["state"])) for p in json.loads(text)["pins"]}


def built(text):
    """The same from workspace-state.json. A package with no checkout is local and has no pin."""
    out = {}
    for d in json.loads(text)["object"]["dependencies"]:
        state = d["state"].get("checkoutState")
        if state:
            out[d["packageRef"]["identity"]] = (state["revision"], label(state))
    return out


def differences(want, got):
    """A line for each package that is not the committed one. By revision: a tag can be moved."""
    none = ("", "none")
    return [
        f"{name}: committed {want.get(name, none)[1]}, this build has {got.get(name, none)[1]}"
        for name in sorted(set(want) | set(got))
        if want.get(name, none)[0] != got.get(name, none)[0]
    ]


def state_file(start):
    for folder in [start, *start.parents]:
        candidate = folder / "SourcePackages" / "workspace-state.json"
        if candidate.is_file():
            return candidate
    return None


def archive(start):
    state = state_file(Path(start).resolve())
    if state is None:
        print(f"error: no SourcePackages/workspace-state.json above {start}: cannot tell which packages this build has")
        return 1
    committed = subprocess.run(["git", "-C", str(ROOT), "show", f"HEAD:{RESOLVED}"], capture_output=True, text=True)
    if committed.returncode != 0:
        print(f"error: cannot read the committed Package.resolved: {committed.stderr.strip()}")
        return 1
    wrong = differences(pinned(committed.stdout), built(state.read_text()))
    for line in wrong:
        print(f"error: {line}")
    if wrong:
        print(f"error: packages are not the committed ones. Run: git restore -- {RESOLVED}, then in Xcode "
              "File > Packages > Resolve Package Versions. If the change is meant, commit it first.")
        return 1
    print("✓ packages: the build has the committed versions")
    return 0


def self_test():
    def pin(name, rev, version):
        return {"identity": name, "state": {"revision": rev, "version": version}}

    def dep(name, rev, version):
        return {"packageRef": {"identity": name}, "state": {"checkoutState": {"revision": rev, "version": version}}}

    def run(pins, deps):
        return differences(pinned(json.dumps({"pins": pins})), built(json.dumps({"object": {"dependencies": deps}})))

    local = {"packageRef": {"identity": "webrtc"}, "state": {"name": "fileSystem", "path": "/x"}}
    a, b = pin("a", "1" * 40, "1.0.0"), pin("b", "2" * 40, "2.0.0")
    same = [dep("a", "1" * 40, "1.0.0"), dep("b", "2" * 40, "2.0.0")]
    cases = [
        ("same, with a local package", run([a, b], [*same, local]), []),
        ("newer", run([a, b], [same[0], dep("b", "3" * 40, "2.1.0")]), ["b: committed 2.0.0, this build has 2.1.0"]),
        ("moved tag", run([a], [dep("a", "4" * 40, "1.0.0")]), ["a: committed 1.0.0, this build has 1.0.0"]),
        ("extra", run([a], same), ["b: committed none, this build has 2.0.0"]),
        ("missing", run([a, b], same[:1]), ["b: committed 2.0.0, this build has none"]),
    ]
    bad = [f"✗ {name}: {got}, expected {want}" for name, got, want in cases if got != want]
    # A check the archive does not run is no check.
    for path, call in (("ConstructMessenger.xcodeproj/project.pbxproj", "check_package_versions.py\\\" archive"),
                       ("scripts/build_desktop_dmg.sh", "check_package_versions.py archive")):
        if call not in (ROOT / path).read_text(encoding="utf-8"):
            bad.append(f"✗ {path} does not run this check")
    print("\n".join(bad) or "✓ package versions: comparison, and both archives run it")
    return 1 if bad else 0


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "archive":
        sys.exit(archive(sys.argv[2] if len(sys.argv) > 2 else os.environ["BUILD_DIR"]))
    if mode == "self-test":
        sys.exit(self_test())
    sys.exit(__doc__)

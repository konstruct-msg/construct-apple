#!/usr/bin/env python3
"""third_party_licenses.py: the licence texts the app shows for the code it ships.

BSD, MIT, Apache-2.0 and the OFL ask that their text goes with the binary. The app links Swift
packages, WebRTC, a font and two Rust libraries with some three hundred crates, so the list is
collected, not written by hand: ConstructMessenger/Licenses/third_party_licenses.json, read by
LicensesView. JSON and not CFE: it is a build input that ships read-only, not state.

  generate --packages <DerivedData/…/SourcePackages> [--core DIR] [--transport DIR]
      Rewrites the file. The core is read at the commit construct-core.lock names, Swift packages
      at their pinned revisions (a checkout of another revision is refused).
  check
      What CI can see without those checkouts: every pin in Package.resolved, WebRTC and the font
      are listed, and every entry has a text. A new Rust crate is not seen here: run generate when
      the core's or the transport's dependencies change.
  self-test
"""
import argparse, json, os, re, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "ConstructMessenger/Licenses/third_party_licenses.json"
RESOLVED = ROOT / "ConstructMessenger.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
LOCK = ROOT / "construct-core.lock"
TARGETS = {"aarch64-apple-ios": "ios,post-quantum", "aarch64-apple-darwin": "mac,post-quantum"}
# The libraries inside the WebRTC binary, which carries only WebRTC's own licence. Which ones: the
# `third_party/` paths in the binary and LIB_TO_LICENSES_DICT in WebRTC's generate_licenses.py;
# the texts are from their repositories, 2026-12-27.
WEBRTC = ROOT / "scripts/licenses/webrtc"
NOT_PACKAGES = ["WebRTC", "Open Mono", *sorted(f.stem for f in WEBRTC.glob("*.txt"))]
LICENSE_FILE = re.compile(r"(licen[sc]e|copying|notices?|unlicense|copyright)([-._].*)?$", re.I)
SOURCE_SUFFIXES = {".sh", ".py", ".rs", ".swift", ".c", ".h", ".json", ".yml", ".toml"}
SKIP_DIRS = {"tests", "test", "benches", "examples", "dev", "docs", ".git", ".github", ".build", "fuzz"}


def fail(msg):
    sys.exit(f"✗ {msg}")


def run(*cmd, cwd=None):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode:
        fail(f"{' '.join(map(str, cmd))}: {r.stderr.strip()[-400:]}")
    return r.stdout


def license_files(root):
    """Licence and notice files of a package, those of the code it vendors included."""
    found = []
    for base, dirs, files in os.walk(root):
        depth = len(Path(base).relative_to(root).parts)
        dirs[:] = sorted(d for d in dirs if d.lower() not in SKIP_DIRS) if depth < 4 else []
        found += [Path(base) / f for f in sorted(files)
                  if LICENSE_FILE.match(f) and Path(f).suffix.lower() not in SOURCE_SUFFIXES]
    return found


def chosen(expression, files):
    """Where a crate offers MIT among others, MIT alone; otherwise everything it carries."""
    if expression and " AND " not in expression and re.search(r"\bMIT\b", expression):
        mit = [f for f in files if re.search(r"mit", f.name, re.I)]
        if mit:
            return mit
    return files


def pinned():
    return json.loads(RESOLVED.read_text())["pins"]


def swift_packages(packages):
    for pin in pinned():
        name = pin["location"].rstrip("/").removesuffix(".git").rsplit("/", 1)[1]
        checkout = packages / "checkouts" / name
        if not checkout.is_dir():
            fail(f"no checkout of {name} in {packages}: resolve packages first")
        if run("git", "rev-parse", "HEAD", cwd=checkout).strip() != pin["state"]["revision"]:
            fail(f"{name} is checked out at another revision than Package.resolved pins")
        yield pin["identity"], license_files(checkout)
    webrtc = packages / "artifacts/webrtc/WebRTC/WebRTC.xcframework/LICENSE"
    if not webrtc.is_file():
        fail(f"no {webrtc}")
    for text in sorted(WEBRTC.glob("*.txt")):
        yield text.stem, [text]
    yield "WebRTC", [webrtc]
    yield "Open Mono", [ROOT / "ConstructMessenger/Fonts/OFL.txt"]


def linked_crates(manifest_dir, target, features):
    args = ["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", target]
    meta = json.loads(run(*args, *(["--features", features] if features else []), cwd=manifest_dir))
    packages = {p["id"]: p for p in meta["packages"]}
    nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
    seen, stack = set(), [meta["resolve"]["root"]]
    while stack:
        i = stack.pop()
        # A proc macro runs in the compiler; neither it nor what only it needs is in the binary.
        if i in seen or any("proc-macro" in t["kind"] for t in packages[i]["targets"]):
            continue
        seen.add(i)
        stack += [d["pkg"] for d in nodes[i]["deps"] if any(k["kind"] is None for k in d["dep_kinds"])]
    return [packages[i] for i in seen if not packages[i]["name"].startswith("construct-")]


def standard_text(crate, apache):
    """For a crate published without a licence file: its licence's own text, under its authors."""
    names = ", ".join(re.sub(r"\s*<[^>]*>", "", a) for a in crate["authors"]) or f"the {crate['name']} authors"
    head = f"{crate['name']}\nCopyright (c) {names}\n{crate['repository'] or ''}\n\n"
    kind = crate["license"] or ""
    if re.search(r"\bMIT\b", kind):
        return head + MIT
    if "Apache-2.0" in kind:
        return head + apache
    if "MPL-2.0" in kind:
        return head + (ROOT / "LICENSE").read_text()
    if "CC0-1.0" in kind:
        return head + "Dedicated to the public domain under CC0 1.0:\nhttps://creativecommons.org/publicdomain/zero/1.0/"
    fail(f"{crate['name']}: no licence file and no standard text for {kind!r}")


def generate(packages, core, transport):
    entries = {}  # name -> texts

    def add(name, texts):
        texts = [re.sub(r"[ \t]+\n", "\n", t.replace("\r\n", "\n")).strip("\n") for t in texts]
        texts = [t for t in texts if t.strip()]
        if not texts:
            fail(f"{name}: no licence text")
        old = entries.setdefault(name, [])
        old.extend(t for t in texts if t not in old)

    for name, files in swift_packages(packages):
        add(name, [f.read_text(errors="replace") for f in files])

    apache = (packages / "checkouts/swift-numerics/LICENSE.txt").read_text().split("## Runtime Library")[0]
    commit = re.search(r"^CONSTRUCT_CORE_VERSION=.*\+([0-9a-f]+)$", LOCK.read_text(), re.M).group(1)
    with tempfile.TemporaryDirectory() as tmp:
        archive = subprocess.run(["git", "archive", commit], cwd=core, capture_output=True)
        if archive.returncode:
            fail(f"construct-core {commit} is not in {core}: fetch it")
        subprocess.run(["tar", "-x", "-C", tmp], input=archive.stdout, check=True)
        crates = [c for target, features in TARGETS.items() for c in linked_crates(tmp, target, features)]
        crates += [c for target in TARGETS for c in linked_crates(transport, target, None)]
    for crate in {(c["name"], c["version"]): c for c in crates}.values():
        files = chosen(crate["license"], license_files(Path(crate["manifest_path"]).parent))
        add(crate["name"],
            [f.read_text(errors="replace") for f in files] or [standard_text(crate, apache)])

    texts, index, components = [], {}, []
    for name in sorted(entries, key=str.lower):
        own = entries[name]
        for t in own:
            if t not in index:
                index[t] = len(texts)
                texts.append(t)
        components.append({"name": name, "texts": [index[t] for t in own]})
    OUT.parent.mkdir(exist_ok=True)
    OUT.write_text(json.dumps({"components": components, "texts": texts}, ensure_ascii=False, indent=1) + "\n")
    print(f"✓ {len(components)} components, {len(texts)} texts, {OUT.stat().st_size // 1024} KB")


def problems(data, identities):
    names = {c["name"] for c in data["components"]}
    out = [f"{n} is linked and has no licence in the list" for n in [*identities, *NOT_PACKAGES] if n not in names]
    for c in data["components"]:
        if not c["texts"] or any(not 0 <= i < len(data["texts"]) or not data["texts"][i].strip() for i in c["texts"]):
            out.append(f"{c['name']} has no licence text")
    return out


def check():
    if not OUT.is_file():
        fail(f"no {OUT.relative_to(ROOT)}")
    found = problems(json.loads(OUT.read_text()), [p["identity"] for p in pinned()])
    if found:
        fail("\n✗ ".join(found) + "\n  run scripts/third_party_licenses.py generate")
    print("✓ every linked package has its licence in the app")


def self_test():
    def data(names, texts=("t",), idx=(0,)):
        return {"components": [{"name": n, "texts": list(idx)} for n in names], "texts": list(texts)}
    full = ["a", *NOT_PACKAGES]
    assert problems(data(full), ["a"]) == []
    assert len(problems(data(full), ["a", "b"])) == 1, "a new package is not noticed"
    assert len(problems(data(["a"]), ["a"])) == len(NOT_PACKAGES)
    assert len(problems(data(full, idx=()), ["a"])) == len(full), "an entry without a text passes"
    assert len(problems(data(full, texts=(" ",)), ["a"])) == len(full), "a blank text passes"
    assert len(problems(data(full, idx=(1,)), ["a"])) == len(full), "an index past the end passes"
    both = [Path("LICENSE-APACHE"), Path("LICENSE-MIT")]
    assert chosen("MIT OR Apache-2.0", both) == both[1:]
    assert chosen("Apache-2.0 AND MIT", both) == both
    assert chosen("MIT OR Apache-2.0", [Path("LICENSE")]) == [Path("LICENSE")]
    print("✓ self-test")


MIT = """Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    g = sub.add_parser("generate")
    g.add_argument("--packages", type=Path, required=True)
    g.add_argument("--core", type=Path, default=ROOT.parent / "construct-core")
    g.add_argument("--transport", type=Path, default=ROOT.parent / "construct-transport")
    sub.add_parser("check")
    sub.add_parser("self-test")
    a = parser.parse_args()
    if a.command == "generate":
        generate(a.packages, a.core, a.transport)
    elif a.command == "check":
        check()
    else:
        self_test()

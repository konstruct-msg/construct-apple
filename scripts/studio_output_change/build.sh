#!/bin/bash
# build.sh [--without-watch] — builds ./build/studio-output with the app's own Studio playout
# compiled in. --without-watch builds ./build/studio-output-red: nothing restarts the output, as in
# Desktop 0.3.42, so the stand can be seen to fail (vault todo 457).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
mkdir -p "$here/build"
playout="$repo/Construct Desktop/Studio/StudioPlayoutOutput.swift"
out="$here/build/studio-output"
if [ "${1:-}" = "--without-watch" ]; then
    out="$here/build/studio-output-red"
    line='if watch.shouldRestart(count: playout.renders, dt: dt) { return restart() }'
    grep -qF "$line" "$playout" || { echo "the line that restarts the output is not in $playout" >&2; exit 2; }
    grep -vF "$line" "$playout" > "$here/build/StudioPlayoutOutput.swift"
    playout="$here/build/StudioPlayoutOutput.swift"
fi
studio="$repo/ConstructMessenger/Services/Studio"
swiftc -O -swift-version 5 "$here/main.swift" "$here/Stubs.swift" "$playout" \
    "$studio/StudioPlayout.swift" "$studio/StudioDriftRegulator.swift" "$studio/StudioStallWatch.swift" -o "$out"
echo "built $out"

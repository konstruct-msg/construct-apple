#!/bin/bash
# build.sh [DERIVED_DATA] — builds `churn` into ./build against the WebRTC framework a Desktop build
# fetched, with the app's own CallAudioRouting.swift compiled in. Then: build/churn devices, and
# ./trials.sh K run 90 router (see main.swift).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
dd="${1:-$HOME/Library/Developer/Xcode/DerivedData}"
fw=$(find "$dd" -path '*artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-arm64_x86_64/WebRTC.framework' -maxdepth 8 -print -quit 2>/dev/null)
[ -n "$fw" ] || { echo "no WebRTC.framework under $dd: build Construct Desktop once" >&2; exit 2; }
mkdir -p "$here/build/fw"
rm -rf "$here/build/fw/WebRTC.framework" && cp -R "$fw" "$here/build/fw/"
swiftc -O -swift-version 5 -F "$here/build/fw" -framework WebRTC \
    -Xlinker -rpath -Xlinker @executable_path/fw \
    "$here/main.swift" "$here/LogStub.swift" "$repo/ConstructMessenger/Services/Calls/CallAudioRouting.swift" \
    -o "$here/build/churn"
echo "built $here/build/churn"

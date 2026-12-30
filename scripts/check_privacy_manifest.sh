#!/bin/bash
#
# check_privacy_manifest.sh — does PrivacyInfo.xcprivacy still describe the code?
#
# Apple rejects a submission (ITMS-91053, "Missing API declaration") when the app calls a
# required-reason API that the privacy manifest does not declare. The check is on the binary, so it
# fires at upload — after the build, after the archive, at the worst possible moment.
#
# The manifest is a hand-audited document and the code is not. On 2026-08-11 the header said
# "audited 2026-07-24" and was accurate for that date; `ProcessInfo.systemUptime` had arrived in
# RuntimeDiagnostics on 2026-08-08 and in ChatScrollManager before that, and nothing connected the
# two. That is not a mistake anyone makes once — a document that must be re-derived by hand every
# time someone adds a line of code will drift again.
#
# So: derive it. Grep for the API families, compare against what the manifest declares, and fail on
# a gap. Runs in ~1s and needs no build.
#
# Usage: scripts/check_privacy_manifest.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/ConstructMessenger/PrivacyInfo.xcprivacy"
SRC="$ROOT/ConstructMessenger"
STATUS=0

[ -f "$MANIFEST" ] || { echo "✗ no privacy manifest at $MANIFEST"; exit 1; }
plutil -lint "$MANIFEST" >/dev/null || { echo "✗ manifest is not valid plist"; exit 1; }

declared() { plutil -p "$MANIFEST" | grep -q "NSPrivacyAccessedAPICategory$1"; }

# Symbols that put an app in each required-reason category. Deliberately a little broad: a false
# alarm costs one line of thought, a miss costs a rejected upload.
check() {
    local category="$1" pattern="$2"
    local hits
    hits=$(grep -rEn "$pattern" "$SRC" --include='*.swift' 2>/dev/null | grep -v "^Binary" || true)
    if [ -n "$hits" ]; then
        if declared "$category"; then
            echo "✓ $category — used and declared"
        else
            echo "✗ $category — USED BUT NOT DECLARED (ITMS-91053 on upload):"
            echo "$hits" | sed "s|$ROOT/||" | head -5 | sed 's/^/    /'
            STATUS=1
        fi
    elif declared "$category" && [ "$category" != DiskSpace ]; then
        echo "· $category — declared but no call site found (stale, or the pattern missed it)"
    fi
}

check UserDefaults   'UserDefaults\.standard|UserDefaults\('
check FileTimestamp  '\.contentModificationDate|\.creationDate|attributesOfItem|\.modificationDate'
check SystemBootTime 'systemUptime'
check DiskSpace      'volumeAvailableCapacity|systemFreeSize|NSFileSystemFreeSize|volumeTotalCapacity'
check ActiveKeyboard 'activeInputModes'

# The notification extension is a bundle of its own and Apple reads a manifest of its own for it.
# Its sources are what its target compiles: its folder and the files it shares with the app, taken
# from the project, so a file added to the target is read without anyone listing it here.
EXT_MANIFEST="$ROOT/ConstructNotifications/PrivacyInfo.xcprivacy"
PROJECT="$ROOT/ConstructMessenger.xcodeproj/project.pbxproj"
EXT_PHASE="36E36DE4B561ACFB44D6BCEE"
if ! plutil -lint "$EXT_MANIFEST" >/dev/null 2>&1; then
    echo "✗ extension — no valid manifest at ConstructNotifications/PrivacyInfo.xcprivacy"
    STATUS=1
elif ! awk '/2C801ABFD8186349AB3E314C \/\* Resources \*\/ = \{/,/};/' "$PROJECT" | grep -q 'PrivacyInfo.xcprivacy in Resources'; then
    echo "✗ extension — the manifest exists but its target does not copy it into the bundle"
    STATUS=1
else
    ext_files=$(awk "/$EXT_PHASE \\/\\* Sources \\*\\/ = \\{/,/};/" "$PROJECT" \
        | sed -nE 's|.*/\* (.*\.swift) in Sources \*/.*|\1|p' \
        | while read -r f; do find "$ROOT/ConstructNotifications" "$SRC" -name "$f" -type f; done)
    [ "$(echo "$ext_files" | grep -c .)" -ge 10 ] || { echo "✗ extension — its source list was not found in the project"; STATUS=1; }
    ext_check() {
        # A comment that names the API does not put the symbol in the binary.
        local hits
        hits=$(echo "$ext_files" | tr '\n' '\0' | xargs -0 grep -En "$2" | grep -vE ':[0-9]+:[[:space:]]*//' || true)
        if [ -n "$hits" ] && ! plutil -p "$EXT_MANIFEST" | grep -q "NSPrivacyAccessedAPICategory$1"; then
            echo "✗ extension $1 — USED BUT NOT DECLARED (ITMS-91053 on upload):"
            echo "$hits" | sed "s|$ROOT/||" | head -5 | sed 's/^/    /'
            STATUS=1
        elif [ -n "$hits" ]; then
            echo "✓ extension $1 — used and declared"
        fi
    }
    ext_check UserDefaults   'UserDefaults'
    ext_check FileTimestamp  '\.contentModificationDate|\.creationDate|attributesOfItem|\.modificationDate'
    ext_check SystemBootTime 'systemUptime|mach_absolute_time'
    ext_check DiskSpace      'volumeAvailableCapacity|systemFreeSize|NSFileSystemFreeSize|volumeTotalCapacity'
    ext_check ActiveKeyboard 'activeInputModes'
fi

# The core library carries SQLCipher and the Rust standard library, and a static library brings no
# manifest of its own. Their stat and statfs calls are in every binary that links the core and in no
# Swift source, so the grep above cannot see them. SQLCipher declares these two for itself.
for bundle in ConstructMessenger ConstructNotifications; do
    for category in FileTimestamp DiskSpace; do
        if plutil -p "$ROOT/$bundle/PrivacyInfo.xcprivacy" 2>/dev/null | grep -q "NSPrivacyAccessedAPICategory$category"; then
            echo "✓ $bundle $category — declared for the core library (SQLCipher)"
        else
            echo "✗ $bundle $category — the core library calls it (SQLCipher: stat, statfs) and the manifest does not declare it"
            STATUS=1
        fi
    done
done

# NSPrivacyTracking=false and a non-empty domain list is a contradiction Apple enforces by blocking
# the connections at runtime rather than by failing the upload — a far worse way to find out.
TRACKING=$(plutil -extract NSPrivacyTracking raw "$MANIFEST" 2>/dev/null || echo "missing")
DOMAINS=$(plutil -extract NSPrivacyTrackingDomains raw "$MANIFEST" 2>/dev/null | head -1)
if [ "$TRACKING" = "false" ] && [ -n "${DOMAINS// /}" ] && [ "$DOMAINS" != "0" ]; then
    echo "✗ NSPrivacyTracking=false but NSPrivacyTrackingDomains is non-empty — those domains get blocked at runtime"
    STATUS=1
else
    echo "✓ NSPrivacyTracking=$TRACKING with a consistent domain list"
fi

# Collected data types. An empty array is not a blank — it is the claim "Data Not Collected", so
# it is checked the same way as the required-reason APIs: derive what the code sends off-device.
collects() { plutil -p "$MANIFEST" | grep -q "NSPrivacyCollectedDataType$1"; }

PUSH=$(grep -rEn 'registerDeviceToken|registerVoipToken' "$SRC" --include='*.swift' 2>/dev/null \
       | grep -v '/Generated/' || true)
if [ -n "$PUSH" ]; then
    if collects DeviceID; then
        echo "✓ DeviceID — push tokens registered and declared"
    else
        echo "✗ DeviceID — the app registers a push token against the account but declares no"
        echo "  DeviceID collection; that contradicts the manifest's own claim:"
        echo "$PUSH" | sed "s|$ROOT/||" | head -3 | sed 's/^/    /'
        STATUS=1
    fi
fi

# Who added or blocked whom goes to the server and stays there: a social graph, which Apple counts
# as Contacts even though the address book is never read.
GRAPH=$(grep -rEn '\.(blockUser|acceptInvite|sendContactRequest)\(' "$SRC" --include='*.swift' 2>/dev/null \
        | grep -v '/Generated/' || true)
if [ -n "$GRAPH" ]; then
    if collects 'Contacts"'; then
        echo "✓ Contacts — contact links and blocks sent and declared"
    else
        echo "✗ Contacts — the app sends contact links or blocks but declares no Contacts collection:"
        echo "$GRAPH" | sed "s|$ROOT/||" | head -3 | sed 's/^/    /'
        STATUS=1
    fi
fi

# A type flagged as used for tracking while NSPrivacyTracking=false is a contradiction inside one
# file. Apple resolves it against us, and the nutrition labels would disagree with the binary.
if plutil -p "$MANIFEST" | grep -A1 'NSPrivacyCollectedDataTypeTracking' | grep -q '=> 1'; then
    if [ "$TRACKING" = "false" ]; then
        echo "✗ a collected type is marked Tracking=true while NSPrivacyTracking=false"
        STATUS=1
    fi
fi

# The App Store Connect questionnaire is the binding form; this file only has to agree with it.
# Print what to carry across rather than asking anyone to re-read the plist by hand.
echo "· declare these in App Store Connect (A2.4) — App Functionality, linked, not tracking:"
plutil -p "$MANIFEST" \
    | grep -oE '"NSPrivacyCollectedDataType[A-Za-z]+"' \
    | grep -vE 'Linked|Tracking|Purpose|DataTypes"' \
    | tr -d '"' | sed 's/NSPrivacyCollectedDataType//' | sort -u | sed 's/^/    /'

exit $STATUS

# Shared helpers for TruongRoom scripts. Source from a script that already ran
# `set -euo pipefail`. Works from any working directory and with the space in the
# project path (always quote "$TR_ROOT").

TR_ROOT="${${(%):-%x}:A:h:h:h}"
TR_PROJECT="$TR_ROOT/TruongRoom.xcodeproj"
TR_SCHEME="TruongRoom"
# Release-only scheme whose only testable is AppUITests (building the hosted integration
# tests needs a testable Debug app, which the Release qualification build must not be).
TR_UI_SCHEME="TruongRoomRealUI"
# ADR-087: every build and test product (Xcode DerivedData with the app, the test bundles and the module caches;
# the SwiftPM scratch folders of the package tests, the fuzz targets and the DurabilityHost; the kernel library;
# the oracle binaries; the scripts' own logs and default result bundles) lives OUTSIDE the checkout, under
#   ~/Library/Caches/app.truongroom.TruongRoom.build/<checkout folder name>/DerivedData
# The checkout is under ~/Desktop, a folder macOS protects: a hosted test whose assertion failed made XCTest read
# its own debug-map object files there, and that open() waited behind a system dialog only the user can answer
# (the 8.4 h stall of 2026-10-11; Evidence/2026-10-12-B1C/INDEX.txt). Nothing about permissions is changed or
# granted; the products are simply not in a protected folder. TR_BUILD_ROOT overrides the place (it must not be
# under ~/Desktop, ~/Documents or ~/Downloads). The folder is a cache: safe to delete, rebuilt on demand.
# BUILD-PRODUCTS-LOCATION.txt in the checkout (Git-ignored) names it, so paths in old evidence stay findable.
TR_BUILD_ROOT="${TR_BUILD_ROOT:-$HOME/Library/Caches/app.truongroom.TruongRoom.build/${TR_ROOT:t}}"
case "${TR_BUILD_ROOT:A}/" in
  "$HOME/Desktop/"*|"$HOME/Documents/"*|"$HOME/Downloads/"*)
    print -r -- "ERROR: TR_BUILD_ROOT ($TR_BUILD_ROOT) is inside a folder macOS protects; build products must live elsewhere (ADR-087)" >&2
    exit 1 ;;
esac
TR_DERIVED_DATA="$TR_BUILD_ROOT/DerivedData"
export TR_BUILD_ROOT TR_DERIVED_DATA
mkdir -p -- "$TR_DERIVED_DATA"
if [[ ! -f "$TR_ROOT/BUILD-PRODUCTS-LOCATION.txt" ]] || [[ "$(sed -n 1p "$TR_ROOT/BUILD-PRODUCTS-LOCATION.txt" 2>/dev/null)" != "$TR_DERIVED_DATA" ]]; then
  print -r -- "$TR_DERIVED_DATA
Build and test products of this checkout (ADR-087): the path above replaces ./DerivedData.
Older evidence that names <checkout>/DerivedData/... means the same folders there." > "$TR_ROOT/BUILD-PRODUCTS-LOCATION.txt" 2>/dev/null || true
fi
TR_DESTINATION="platform=macOS,arch=arm64"
TR_REQUIRED_XCODE_MAJOR=27
TR_REQUIRED_SDK_MAJOR=27
# Xcode must use exactly the committed resolver file (identical to the package's own
# Package.resolved; checked by verify-dependencies.sh) and never re-resolve silently.
TR_PACKAGE_RESOLUTION_FLAGS=(-onlyUsePackageVersionsFromResolvedFile)
TR_PACKAGE_RESOLVED="$TR_ROOT/Packages/PhotoCore/Package.resolved"
TR_XCODE_RESOLVED="$TR_ROOT/TruongRoom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
# Pinned external packages (documents 25/26; EXP-002/003): identity, version, revision.
TR_PINS=(
  "grdb.swift 7.11.1 b83108d10f42680d78f23fe4d4d80fc88dab3212"
  "zipfoundation 0.9.20 22787ffb59de99e5dc1fbfe80b19c97a904ad48d"
)

# Python helpers (verifier, probes, hooks) never write bytecode into the repository.
export PYTHONDONTWRITEBYTECODE=1

# S21a: the state of the optional codecs (Scripts/build-codecs.sh). Package.swift adds the CJXL
# binary target only when Packages/PhotoCore/Binaries/CJXL.xcframework exists, and SwiftPM caches
# evaluated manifests by content and environment; exporting the state makes every build after a
# change in ThirdParty/ re-evaluate the manifest instead of reusing a stale one.
TR_CODECS_MANIFEST="$TR_ROOT/ThirdParty/codecs-manifest.json"
TR_CJXL_BINARY="$TR_ROOT/Packages/PhotoCore/Binaries/CJXL.xcframework"
if [[ -f "$TR_CODECS_MANIFEST" && -f "$TR_CJXL_BINARY/Info.plist" ]]; then
  export TR_CODECS_STATE="$(/usr/bin/shasum -a 256 "$TR_CODECS_MANIFEST" | /usr/bin/awk '{print $1}')"
else
  export TR_CODECS_STATE=absent
fi

# Reports the codec state before a build or test (never downloads; `absent` is allowed: the app
# then shows JPEG XL as "encoder not installed in this build"). A stale build is rebuilt from the
# cached verified sources, or fails with the command to run.
tr_verify_codecs() {
  local state
  state="$("$TR_ROOT/Scripts/build-codecs.sh" --verify)" || tr_fail "codecs are stale and could not be rebuilt offline; run Scripts/build-codecs.sh"
  if [[ "$state" == current ]]; then
    export TR_CODECS_STATE="$(/usr/bin/shasum -a 256 "$TR_CODECS_MANIFEST" | /usr/bin/awk '{print $1}')"
    export TR_EXPECT_LIBJXL=1
  else
    export TR_CODECS_STATE=absent
    unset TR_EXPECT_LIBJXL
  fi
  tr_log "Codecs: $state (JPEG XL encoder $([[ "$state" == current ]] && print -r -- linked || print -r -- 'not installed in this build'))"
}

tr_log() { print -r -- "[$(date -u +%H:%M:%SZ)] $*" >&2 }
tr_fail() { print -r -- "ERROR: $*" >&2; exit 1 }

# Fails fast unless the selected Xcode is 27.x with a macOS SDK >= 27 (ADR-036).
# Honors DEVELOPER_DIR like xcrun/xcodebuild do; never changes the system selection.
tr_require_toolchain() {
  local developer_dir version_output xcode_version xcode_build sdk_version
  developer_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || print -r -- unknown)}"
  if ! version_output="$(xcodebuild -version 2>&1)"; then
    tr_fail "xcodebuild is unusable at developer dir '$developer_dir':
$version_output
Select Xcode 27 (for example: sudo xcode-select -s /Applications/Xcode.app) and retry."
  fi
  xcode_version="$(print -r -- "$version_output" | awk 'NR==1 && $1=="Xcode" {print $2}')"
  xcode_build="$(print -r -- "$version_output" | awk '/^Build version/ {print $3}')"
  sdk_version="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || print -r -- unknown)"
  TR_XCODE_VERSION="${xcode_version:-unknown}"
  TR_XCODE_BUILD="${xcode_build:-unknown}"
  TR_SDK_VERSION="$sdk_version"
  TR_DEVELOPER_DIR="$developer_dir"
  tr_log "Developer dir: $developer_dir"
  tr_log "Xcode: $TR_XCODE_VERSION ($TR_XCODE_BUILD); macOS SDK: $TR_SDK_VERSION; Swift: $(xcrun swift --version 2>/dev/null | head -1 || print -r -- unknown)"
  [[ "${TR_XCODE_VERSION%%.*}" == "$TR_REQUIRED_XCODE_MAJOR" ]] ||
    tr_fail "Xcode $TR_REQUIRED_XCODE_MAJOR.x is required; found '$TR_XCODE_VERSION' at '$developer_dir'."
  [[ "${TR_SDK_VERSION%%.*}" == <-> ]] && (( ${TR_SDK_VERSION%%.*} >= TR_REQUIRED_SDK_MAJOR )) ||
    tr_fail "macOS SDK $TR_REQUIRED_SDK_MAJOR or newer is required; found '$TR_SDK_VERSION'."
}

# Build inputs: "dirty" means these differ from the commit (documentation edits do not).
TR_BUILD_INPUTS=(AppMac Packages Tests TruongRoom.xcodeproj Scripts)

# Git identity baked into the app's Info.plist (TRGitCommit / TRGitTreeState).
tr_git_settings() {
  local commit state
  commit="$(git -C "$TR_ROOT" rev-parse HEAD 2>/dev/null || print -r -- unknown)"
  if [[ "$commit" == unknown ]]; then
    state=unknown
  elif [[ -n "$(git -C "$TR_ROOT" status --porcelain -- "${TR_BUILD_INPUTS[@]}" 2>/dev/null)" ]]; then
    state=dirty
  else
    state=clean
  fi
  TR_GIT_COMMIT="$commit"
  TR_GIT_TREE_STATE="$state"
}

tr_timestamp() { date -u +%Y%m%dT%H%M%SZ }

# S17a: the app bundles the pinned Lensfun database, committed under Resources/LensDatabase/
# (a folder reference in the Xcode project; orchestrator decision on S17a phase 1: a fresh clone
# builds without the lab or a download). Every script that builds the app calls this first. It
# only VERIFIES the committed copy against Resources/ProfileManifests/lens-profiles.json: it
# never installs, copies or downloads anything, so a build never depends on a fetch (a copy that
# does not verify stops the script; `Scripts/fetch-lens-database.sh` is the maintainer's
# verify-and-update tool). Sets TR_LENS_DATABASE to the folder.
tr_ensure_lens_database() {
  "$TR_ROOT/Scripts/fetch-lens-database.sh" --verify --quiet ||
    tr_fail "the committed lens database does not match its manifest (Resources/LensDatabase; see Scripts/fetch-lens-database.sh --help)"
  export TR_LENS_DATABASE="$TR_ROOT/Resources/LensDatabase/lensfun-bbd4332a"
}

# Unattended runs (B1-A lease pass: a hosted test stalled for 8.4 h on an idle, unattended Mac and
# ended at the first key press). Two measures, neither of which changes a system setting:
# 1. tr_keep_awake: a process-level assertion that keeps the display and the system awake for as
#    long as the calling script lives (`caffeinate -d -i -w <pid>` ends by itself with the script).
# 2. Per-test time limits for XCTest (hosted and UI tests): a test that exceeds its allowance FAILS
#    by name (with XCTest's spindump) and the run goes on, so a hang is never a stall.
#    Hosted integration tests: 5 min each (the longest takes about 10 s; XCTest counts in minutes),
#    at most 10 min for a test that asks for more. Real-use UI scenarios: 45 min each (the longest
#    recorded so far, the S07 relaunch loop, is about 21 min for five tests), at most 90 min.
tr_keep_awake() {
  /usr/bin/caffeinate -d -i -w $$ > /dev/null 2>&1 &
  tr_log "Display and idle sleep are held off while this script runs (caffeinate -d -i, pid $!)"
}
TR_HOSTED_TEST_TIME_LIMITS=(-test-timeouts-enabled YES -default-test-execution-time-allowance 300 -maximum-test-execution-time-allowance 600)
TR_UI_TEST_TIME_LIMITS=(-test-timeouts-enabled YES -default-test-execution-time-allowance 2700 -maximum-test-execution-time-allowance 5400)

# ---- Host load (ADR-081 items 2 and 4, and the ADR-081 addendum) ----------------------------
# This Mac is shared with other projects' builds. A run records the host's load at its start
# and end and about every 10 s in between (load average, swap in use, the swap-out counter, the
# memory pressure level and the compilers of other projects and of other TruongRoom worktrees),
# as JSON lines beside its evidence. Tests/IndependentVerifier/host_load.py holds the record's
# format and THE RULE by which the hooks label timing rows "measured under shared load"
# (neither PASS nor FAIL).
#
# The rule's memory criterion compares the FIRST TWO samples, which must both precede anything
# the run itself does. tr_host_load_start therefore returns only when the sampler has taken both
# (one sampling interval, about 10 s), and then marks the launch (<file>.launched). If the
# sampler does not deliver them in time the run goes on, the later samples are marked as taken
# after the launch, and the rule does not evaluate that criterion (timing rows stay judged).
TR_HOST_LOAD_TOOL="$TR_ROOT/Tests/IndependentVerifier/host_load.py"
TR_HOST_LOAD_FILE=""
TR_HOST_LOAD_PID=""
TR_HOST_LOAD_PRELAUNCH_WAIT_SECONDS=45

# tr_host_load_start <file.jsonl>: starts the sampler (it ends by itself if this script dies),
# waits for its two pre-launch samples and exports TR_HOST_LOAD_RECORD=<file.jsonl>: the hooks
# read exactly that record, never "the newest one in the evidence folder" (review F7).
tr_host_load_start() {
  TR_HOST_LOAD_FILE="$1"
  mkdir -p -- "${1:h}"
  rm -f -- "$1.stop" "$1.prelaunch-done" "$1.launched"
  export TR_HOST_LOAD_RECORD="$1"
  /usr/bin/python3 "$TR_HOST_LOAD_TOOL" sample --out "$1" --own "$TR_ROOT" --owner-pid $$ > /dev/null 2>&1 &
  TR_HOST_LOAD_PID=$!
  tr_log "Host load at start: $(/usr/bin/python3 "$TR_HOST_LOAD_TOOL" once --own "$TR_ROOT" --owner-pid $$ 2>/dev/null || print -r -- unreadable)"
  tr_log "Host load record: $1 (waiting for the two pre-launch samples)"
  local waited=0
  while [[ ! -e "$1.prelaunch-done" ]] && (( waited < TR_HOST_LOAD_PRELAUNCH_WAIT_SECONDS * 2 )) &&
        kill -0 "$TR_HOST_LOAD_PID" 2>/dev/null; do
    sleep 0.5
    waited=$(( waited + 1 ))
  done
  if [[ ! -e "$1.prelaunch-done" ]]; then
    tr_log "Host load: the second pre-launch sample did not arrive; the swap-out criterion will not be evaluated (timing rows stay judged on the other criteria)"
  fi
  : > "$1.launched"
}

# tr_host_load_stop: the end snapshot, then the summary (<file>.json beside the record) with
# the rule's verdict. Safe to call twice and from an EXIT trap.
tr_host_load_stop() {
  [[ -n "$TR_HOST_LOAD_PID" ]] || return 0
  : > "$TR_HOST_LOAD_FILE.stop"
  wait "$TR_HOST_LOAD_PID" 2>/dev/null || true
  rm -f -- "$TR_HOST_LOAD_FILE.stop" "$TR_HOST_LOAD_FILE.prelaunch-done" "$TR_HOST_LOAD_FILE.launched"
  TR_HOST_LOAD_PID=""
  tr_log "$(/usr/bin/python3 "$TR_HOST_LOAD_TOOL" summary --in "$TR_HOST_LOAD_FILE" --out "${TR_HOST_LOAD_FILE%.jsonl}.json" 2>/dev/null || print -r -- 'host load: summary failed')"
}

#!/bin/zsh
# Builds the Release TruongRoom.app with the selected Xcode 27 into the build-products folder
# (ADR-087: ~/Library/Caches/app.truongroom.TruongRoom.build/<checkout>/DerivedData, not the checkout).
# Usage: Scripts/build.sh [--clean] [--configuration Release|Debug] [--marketing-version X.Y.Z] [--build-number N]
# (ADR-157: the two version options override MARKETING_VERSION and CURRENT_PROJECT_VERSION for this build only, as
# xcodebuild settings; App.xcconfig is never edited. The release workflow passes 0.1.<run number> and <run number>.)
# Prints the built .app path on stdout (last line). Full xcodebuild log goes to
# <build products>/TRLogs/.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

configuration=Release
clean=0
version_settings=()
while (( $# )); do
  case "$1" in
    --clean) clean=1 ;;
    --configuration) configuration="${2:?missing configuration}"; shift ;;
    --marketing-version)
      [[ "${2:-}" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || tr_fail "--marketing-version needs major.minor.number"
      version_settings+=("MARKETING_VERSION=$2"); shift ;;
    --build-number)
      [[ "${2:-}" =~ '^[0-9]+$' ]] || tr_fail "--build-number needs a whole number"
      version_settings+=("CURRENT_PROJECT_VERSION=$2"); shift ;;
    -h|--help) sed -n '2,5p' "$0"; exit 0 ;;
    *) tr_fail "unknown argument: $1" ;;
  esac
  shift
done

tr_require_toolchain
tr_git_settings
tr_ensure_lens_database

if (( clean )); then
  [[ "$TR_DERIVED_DATA" == "$TR_BUILD_ROOT/DerivedData" && "$TR_BUILD_ROOT" == */app.truongroom.TruongRoom.build/* ]] ||
    tr_fail "refusing to delete unexpected path $TR_DERIVED_DATA"
  tr_log "Removing $TR_DERIVED_DATA"
  rm -rf -- "$TR_DERIVED_DATA"
fi

# S21a: report the optional codecs (never downloads; absent is allowed).
tr_verify_codecs
mkdir -p "$TR_DERIVED_DATA/TRLogs"
log="$TR_DERIVED_DATA/TRLogs/build-$configuration-$(tr_timestamp).log"
tr_log "Building $TR_SCHEME ($configuration) at commit $TR_GIT_COMMIT ($TR_GIT_TREE_STATE); log: $log"

set +e
xcodebuild build \
  -project "$TR_PROJECT" \
  -scheme "$TR_SCHEME" \
  -configuration "$configuration" \
  -destination "$TR_DESTINATION" \
  -derivedDataPath "$TR_DERIVED_DATA" \
  "${TR_PACKAGE_RESOLUTION_FLAGS[@]}" \
  TR_GIT_COMMIT="$TR_GIT_COMMIT" \
  TR_GIT_TREE_STATE="$TR_GIT_TREE_STATE" \
  "${version_settings[@]}" \
  > "$log" 2>&1
build_status=$?
set -e

grep -E '^(/[^ ].*: )?(error|warning): ' "$log" | sort -u >&2 || true
if (( build_status != 0 )); then
  tail -40 "$log" >&2
  tr_fail "xcodebuild failed with exit $build_status (log: $log)"
fi

app="$TR_DERIVED_DATA/Build/Products/$configuration/TruongRoom.app"
[[ -d "$app" ]] || tr_fail "build succeeded but $app is missing"
tr_log "BUILD SUCCEEDED"
print -r -- "$app"

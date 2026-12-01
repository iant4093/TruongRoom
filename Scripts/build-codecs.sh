#!/bin/zsh
# Builds the pinned third-party codecs into ThirdParty/ (Git-ignored), clang only (ADR-038 item 2,
# document 25). Today that is libjxl 0.12.0 for JPEG XL export (ADR-038 item 3, S21a):
#
#   ThirdParty/libjxl.xcframework          one static macos-arm64 slice: libjxl + its thread runner +
#                                          highway + brotli + skcms, the public headers, module CJXL
#   Packages/PhotoCore/Binaries/CJXL.xcframework   an APFS clone of it (SwiftPM needs a binary target
#                                          inside the package; Git-ignored)
#   ThirdParty/bin/djxl                    test-only second decoder (never bundled)
#   ThirdParty/codecs-manifest.json        pins, source and artifact hashes, flags, toolchain
#   Resources/Licenses/…                   the license files of the verified sources (committed; this
#                                          script checks them and, with --update-licenses, rewrites them)
#
# Usage: Scripts/build-codecs.sh [--verify] [--force] [--record-hashes] [--update-licenses]
#                                [--jobs N] [--no-tools] [--sources-from <dir>]
#
#   (no option)        fetch what is missing (hash-pinned), verify, build if the manifest is not
#                      current, then check the license files.
#   --verify           never downloads. Reports `absent`, `current` or `stale` on stdout. `absent` is not an
#                      error: the app builds and runs without the framework, and JPEG XL is then shown as
#                      "encoder not installed in this build". `stale` rebuilds from the cached verified
#                      sources when they are all present, and fails otherwise.
#   --force            rebuild even when the manifest is current.
#   --record-hashes    first fetch only: a dependency whose archive hash is still UNRECORDED in
#                      Scripts/codecs-archives.lock is accepted when its build inputs match the pinned
#                      content digest, and its archive SHA-256 is written to the lock file. Without this
#                      option an UNRECORDED entry is refused. A recorded hash that differs is always refused.
#   --update-licenses  copy the license files from the verified sources into Resources/Licenses.
#   --sources-from     take the archives from <dir> instead of the network (same hash checks).
#
# Sources (document 25; Q17 lab, 2026-09-30). Every archive is checked twice: its SHA-256 against
# Scripts/codecs-archives.lock, and the SHA-256 content digest of the build's own inputs (sources,
# headers, licenses; Scripts/lib/tree_digest.py) against the value pinned below, which was computed
# from git checkouts of exactly these commits (the trees Q17 built and measured).
#
# The build itself is Scripts/lib/build_libjxl.py (xcrun clang/clang++/libtool; no CMake, no Homebrew).
# Downloading needs the network and was approved by the user for this script (U21-12, ADR-052).
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

# name | version | commit | archive URL | content-digest scope
typeset -A PIN_VERSION PIN_COMMIT PIN_URL PIN_TREE PIN_SCOPE PIN_SUFFIXES
PIN_ORDER=(libjxl highway brotli skcms)
PIN_VERSION=(libjxl 0.12.0 highway 1.2.0 brotli 1.2.0 skcms 2025_09_16)
PIN_COMMIT=(
  libjxl  a7a9c787341cf703dede03c2009fa460cae5e5df
  highway 457c891775a7397bdb0376bb1031e6e027af1c48
  brotli  028fb5a23661f123017c060daa546b55cf4bde29
  skcms   96d9171c94b937a1b5f0293de7309ac16311b722
)
PIN_URL=(
  libjxl  "https://github.com/libjxl/libjxl/archive/refs/tags/v0.12.0.tar.gz"
  highway "https://github.com/google/highway/archive/457c891775a7397bdb0376bb1031e6e027af1c48.tar.gz"
  brotli  "https://github.com/google/brotli/archive/028fb5a23661f123017c060daa546b55cf4bde29.tar.gz"
  skcms   "https://github.com/google/skcms/archive/96d9171c94b937a1b5f0293de7309ac16311b722.tar.gz"
)
# SHA-256 content digests of the build inputs (tree_digest.py over PIN_SCOPE with PIN_SUFFIXES),
# computed 2026-10-02 from clean git checkouts at PIN_COMMIT.
PIN_TREE=(
  libjxl  e373e57bc07e05a6fcc0c8eaaa0162bb62d92d873398777d90302733435af9b4
  highway 84992d82312536ddf299cca6a2ff7f2d312e8895112c325f4a074296b7ce7767
  brotli  79029b26bdce5950167d339bad0fbfad9d8d6c6e76fb0cb0ccdc90fedff8f8c5
  skcms   c9d8b24d4d7f434e3e59be1ce42df586ea8e0d1d85b10db0b8c52765221ac5fd
)
PIN_SCOPE=(
  libjxl  "lib tools LICENSE PATENTS"
  highway "hwy LICENSE LICENSE-BSD3"
  brotli  "c/common c/dec c/enc c/include LICENSE"
  skcms   "skcms.cc skcms.h src LICENSE"
)
PIN_SUFFIXES=(
  libjxl  ".c .cc .h .inc .cmake .in"
  highway ".c .cc .h .inc"
  brotli  ".c .cc .h .inc"
  skcms   ".c .cc .h .inc"
)
# License files shipped in the app bundle: bundled name = source path (document 25).
LICENSE_FILES=(
  "libjxl-LICENSE=libjxl/LICENSE"
  "libjxl-PATENTS=libjxl/PATENTS"
  "highway-LICENSE=highway/LICENSE"
  "highway-LICENSE-BSD3=highway/LICENSE-BSD3"
  "brotli-LICENSE=brotli/LICENSE"
  "skcms-LICENSE=skcms/LICENSE"
)

script_path="${0:A}"
verify_only=0
force=0
record=0
update_licenses=0
tools=1
jobs=""
sources_from=""
while (( $# )); do
  case "$1" in
    --verify) verify_only=1 ;;
    --force) force=1 ;;
    --record-hashes) record=1 ;;
    --update-licenses) update_licenses=1 ;;
    --no-tools) tools=0 ;;
    --jobs) jobs="${2:?missing job count}"; shift ;;
    --sources-from) sources_from="${2:?missing folder}"; shift ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) tr_fail "unknown argument: $1" ;;
  esac
  shift
done

third_party="$TR_ROOT/ThirdParty"
archives="$third_party/sources"
# ADR-087: the build tree (extracted sources, generated headers, objects, compile log) lives under the
# build-products root outside ~/Desktop, like every other build product. The prefix map replaces it in the
# objects, so its place changes no byte of the library. The archives, the framework and the manifest stay in
# ThirdParty/ (the package's binary target must be inside the package).
work="$TR_BUILD_ROOT/codecs/libjxl-${PIN_VERSION[libjxl]}"
extracted="$work/sources"
manifest="$third_party/codecs-manifest.json"
framework="$third_party/libjxl.xcframework"
package_binary="$TR_ROOT/Packages/PhotoCore/Binaries/CJXL.xcframework"
lock="$TR_ROOT/Scripts/codecs-archives.lock"
licenses="$TR_ROOT/Resources/Licenses"
helper="$TR_ROOT/Scripts/lib/build_libjxl.py"
digest_tool="$TR_ROOT/Scripts/lib/tree_digest.py"
python=/usr/bin/python3

sha256_of() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}' }
locked_hash() { /usr/bin/awk -v n="$1" '$1 == n {print $2}' "$lock" }
archive_path() { print -r -- "$archives/$1-${PIN_COMMIT[$1]}.tar.gz" }

# Everything that decides the build's bytes: this script, the helper, the digest tool, the lock,
# the flag sets and the toolchain. A manifest whose inputs hash differs is stale.
inputs_hash() {
  {
    /bin/cat "$script_path" "$helper" "$digest_tool" "$lock"
    "$python" "$helper" --sources "$extracted" --work "$work" --out "$third_party" --print-flags
    xcrun clang --version | /usr/bin/head -1
    xcrun --sdk macosx --show-sdk-version
    print -r -- "tools=$tools"
  } | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'
}

# `current`, `stale` or `absent`.
state() {
  [[ -f "$manifest" && -d "$framework" && -d "$package_binary" ]] || { print -r -- absent; return }
  local recorded_inputs recorded_library
  recorded_inputs="$(/usr/bin/jq -r '.inputsHash // ""' "$manifest")"
  recorded_library="$(/usr/bin/jq -r '.artifacts.librarySHA256 // ""' "$manifest")"
  if [[ "$recorded_inputs" == "$(inputs_hash)" && -f "$framework/macos-arm64/libjxl.a" &&
        "$recorded_library" == "$(sha256_of "$framework/macos-arm64/libjxl.a")" &&
        "$recorded_library" == "$(sha256_of "$package_binary/macos-arm64/libjxl.a")" ]]; then
    print -r -- current
  else
    print -r -- stale
  fi
}

# Fetches (unless present) and checks one archive against the lock; returns 1 when it is unavailable
# and downloads are not allowed.
obtain() {
  local name="$1" allow_download="$2" target expected actual
  target="$(archive_path "$name")"
  expected="$(locked_hash "$name")"
  [[ -n "$expected" ]] || tr_fail "$name has no entry in ${lock#$TR_ROOT/}"
  if [[ ! -f "$target" ]]; then
    if [[ -n "$sources_from" ]]; then
      [[ -f "$sources_from/${target:t}" ]] || tr_fail "--sources-from has no ${target:t}"
      /bin/cp -- "$sources_from/${target:t}" "$target.download"
    elif (( allow_download )); then
      tr_log "Downloading $name ${PIN_VERSION[$name]} (${PIN_COMMIT[$name]})"
      /usr/bin/curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 --max-filesize 104857600 \
        --output "$target.download" "${PIN_URL[$name]}" || { /bin/rm -f -- "$target.download"; tr_fail "download of $name failed" }
    else
      return 1
    fi
    /bin/mv -- "$target.download" "$target"
  fi
  actual="$(sha256_of "$target")"
  if [[ "$expected" == UNRECORDED ]]; then
    (( record )) || tr_fail "$name's archive hash is UNRECORDED; run once with --record-hashes (it is accepted only if its build inputs match the pinned content digest)"
    PENDING_RECORD[$name]="$actual"
  elif [[ "$expected" != "$actual" ]]; then
    /bin/mv -- "$target" "$target.rejected"
    tr_fail "$name archive SHA-256 is $actual, the lock says $expected (kept as ${target:t}.rejected, not used)"
  fi
  return 0
}

# Extracts one verified archive and checks the content digest of its build inputs.
extract() {
  local name="$1" folder="$extracted/$1" digest
  /bin/rm -rf -- "$folder"
  /bin/mkdir -p "$folder"
  /usr/bin/tar -xzf "$(archive_path "$name")" -C "$folder" --strip-components 1
  local suffix_arguments=()
  for suffix in ${=PIN_SUFFIXES[$name]}; do suffix_arguments+=(--suffix "$suffix"); done
  digest="$("$python" "$digest_tool" "${suffix_arguments[@]}" "$folder" ${=PIN_SCOPE[$name]} 2>/dev/null)" ||
    tr_fail "$name: the build inputs could not be digested (a file in scope is missing or is a link)"
  [[ "$digest" == "${PIN_TREE[$name]}" ]] ||
    tr_fail "$name: content digest $digest differs from the pinned ${PIN_TREE[$name]}; the sources are not the pinned commit"
}

check_licenses() {
  local entry bundled source problems=0
  /bin/mkdir -p "$licenses"
  for entry in "${LICENSE_FILES[@]}"; do
    bundled="$licenses/${entry%%=*}"; source="$extracted/${entry#*=}"
    [[ -f "$source" ]] || tr_fail "license file missing in the verified sources: ${entry#*=}"
    if (( update_licenses )); then
      /bin/cp -- "$source" "$bundled"
    elif [[ ! -f "$bundled" ]] || ! /usr/bin/cmp -s -- "$source" "$bundled"; then
      tr_log "license file differs from the verified source: Resources/Licenses/${entry%%=*}"
      problems=$((problems + 1))
    fi
  done
  (( problems == 0 )) || tr_fail "$problems license file(s) are missing or differ; run Scripts/build-codecs.sh --update-licenses and commit them"
}

tr_require_toolchain
[[ -f "$lock" ]] || tr_fail "missing ${lock#$TR_ROOT/}"
[[ -x "$python" ]] || tr_fail "$python is required"
/bin/mkdir -p "$archives" "$work"
typeset -A PENDING_RECORD

if (( verify_only )); then
  current="$(state)"
  if [[ "$current" == absent ]]; then
    tr_log "Codecs: absent. The app builds without them; JPEG XL export is shown as not installed in this build."
    print -r -- absent
    exit 0
  fi
  if [[ "$current" == current ]]; then
    tr_log "Codecs: current (${manifest#$TR_ROOT/})"
    print -r -- current
    exit 0
  fi
  tr_log "Codecs: stale; rebuilding from the cached verified sources (no download in --verify)"
  for name in "${PIN_ORDER[@]}"; do
    obtain "$name" 0 || tr_fail "codecs are stale and $name's archive is not cached; run Scripts/build-codecs.sh (it downloads the pinned sources)"
  done
else
  if (( ! force )) && [[ "$(state)" == current ]]; then
    tr_log "Codecs: current; nothing to do (use --force to rebuild)"
    for name in "${PIN_ORDER[@]}"; do [[ -d "$extracted/$name" ]] || { force=1; break }; done
    if (( ! force )); then
      check_licenses
      print -r -- current
      exit 0
    fi
  fi
  for name in "${PIN_ORDER[@]}"; do obtain "$name" 1; done
fi

for name in "${PIN_ORDER[@]}"; do extract "$name"; done

# First fetch: the archives whose inputs matched the pinned digests get their SHA-256 recorded.
if (( ${#PENDING_RECORD} )); then
  for name in "${(@k)PENDING_RECORD}"; do
    /usr/bin/sed -i '' -E "s|^${name}[[:space:]]+UNRECORDED\$|${name} ${PENDING_RECORD[$name]}|" "$lock"
    tr_log "Recorded $name archive SHA-256 ${PENDING_RECORD[$name]} in ${lock#$TR_ROOT/}: commit this file"
  done
fi

tool_flag=()
(( tools )) && tool_flag=(--tools)
job_flag=()
[[ -n "$jobs" ]] && job_flag=(--jobs "$jobs")
tr_log "Building libjxl ${PIN_VERSION[libjxl]} (clang only)"
"$python" "$helper" --sources "$extracted" --work "$work" --out "$third_party" "${tool_flag[@]}" "${job_flag[@]}" ||
  tr_fail "the libjxl build failed (log: $work/compile.log)"

# SwiftPM binary targets must live inside the package: an APFS clone costs no space.
/bin/rm -rf -- "$package_binary"
/bin/mkdir -p "${package_binary:h}"
/bin/cp -c -R -- "$framework" "$package_binary" 2>/dev/null || /bin/cp -R -- "$framework" "$package_binary"

sources_json='{}'
for name in "${PIN_ORDER[@]}"; do
  sources_json="$(print -r -- "$sources_json" | /usr/bin/jq -c --arg n "$name" --arg v "${PIN_VERSION[$name]}" --arg c "${PIN_COMMIT[$name]}" \
    --arg u "${PIN_URL[$name]}" --arg a "$(sha256_of "$(archive_path "$name")")" --arg t "${PIN_TREE[$name]}" \
    '. + {($n): {version: $v, commit: $c, url: $u, archiveSHA256: $a, contentDigest: $t}}')"
done
# The manifest has no time stamp and no absolute path, so two builds of the same inputs give the
# same manifest bytes (A6). Wall time is in build/…/build-timing.json.
/usr/bin/jq -n -S --arg inputs "$(inputs_hash)" --argjson sources "$sources_json" \
  --arg clang "$(xcrun clang --version | /usr/bin/head -1)" --arg sdk "$(xcrun --sdk macosx --show-sdk-version)" \
  --arg xcode "$TR_XCODE_VERSION ($TR_XCODE_BUILD)" --slurpfile facts "$work/build-facts.json" \
  --argjson flags "$("$python" "$helper" --sources "$extracted" --work "$work" --out "$third_party" --print-flags)" \
  '{schemaVersion: 1, tool: "Scripts/build-codecs.sh", inputsHash: $inputs, sources: $sources,
    toolchain: {clang: $clang, macOSSDK: $sdk, xcode: $xcode}, build: $flags,
    artifacts: {librarySHA256: $facts[0].librarySHA256, libraryBytes: $facts[0].libraryBytes, djxlSHA256: $facts[0].djxlSHA256,
                xcframework: $facts[0].xcframework, libraryUnits: $facts[0].libraryUnits, warnings: $facts[0].warnings},
    licenses: "Resources/Licenses"}' > "$manifest.new"
/bin/mv -- "$manifest.new" "$manifest"

check_licenses
tr_log "CODECS BUILT: ${framework#$TR_ROOT/} ($(/usr/bin/jq -r '.artifacts.libraryBytes' "$manifest") bytes); manifest sha256 $(sha256_of "$manifest")"
print -r -- current

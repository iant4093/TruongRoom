#!/bin/zsh
# The verify-and-update tool of the pinned Lensfun lens database (CC BY-SA 3.0 data; S17a).
# The database is COMMITTED under Resources/LensDatabase/lensfun-bbd4332a/ (57 files, 5.2 MB,
# unmodified data/db files of the pinned Lensfun commit): exactly the files and SHA-256 hashes
# listed in Resources/ProfileManifests/lens-profiles.json. The app target copies that folder into
# Contents/Resources/LensDatabase/ (a folder reference in the Xcode project), and the app
# verifies the same hashes again at launch. Builds and tests only verify it (`--verify`, through
# `tr_ensure_lens_database`); they never fetch. Installing is the maintainer's step when the
# manifest pins another commit: the new files are copied from a pinned local source, verified,
# and then committed together with the manifest.
#
# Usage: Scripts/fetch-lens-database.sh [--verify] [--from <dir>] [--download] [--quiet]
#   (no option)  verify the committed copy; if it is missing or wrong, install it from the first
#                local source that verifies: --from, $TR_LENSFUN_DB_SOURCE, another checkout's
#                copy ($TR_DATA_ROOT or the main worktree), then the lab's pinned Lensfun
#                checkout. No network access.
#   --verify     only verify; exit 1 if the committed copy is missing or differs.
#   --from <dir> a folder holding the pinned data/db files (for example a Lensfun checkout's data/db).
#   --download   also allowed to download the files over HTTPS from
#                raw.githubusercontent.com/lensfun/lensfun/<pinned commit>/data/db/ (explicit only;
#                the build scripts never pass it).
#   --quiet      print nothing when the committed copy already verifies.
# Exit status: 0 present and verified; 1 missing or verification failed; 2 usage error.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

manifest="$TR_ROOT/Resources/ProfileManifests/lens-profiles.json"
source_id="lensfun-bbd4332a"
verify_only=0
download=0
quiet=0
from=""
while (( $# )); do
  case "$1" in
    --verify) verify_only=1 ;;
    --download) download=1 ;;
    --quiet) quiet=1 ;;
    --from) from="${2:?missing source folder}"; shift ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) print -r -- "ERROR: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

[[ -f "$manifest" ]] || tr_fail "manifest missing: ${manifest#$TR_ROOT/}"
commit="$(/usr/bin/jq -r --arg id "$source_id" '.sources[] | select(.id == $id) | .version' "$manifest")"
directory="$(/usr/bin/jq -r --arg id "$source_id" '.sources[] | select(.id == $id) | .directory' "$manifest")"
[[ "$commit" =~ '^[0-9a-f]{40}$' ]] || tr_fail "manifest source $source_id has no pinned commit"
[[ "$directory" == LensDatabase/* && "$directory" != *..* ]] || tr_fail "unexpected source directory in the manifest: $directory"
# "<sha256> <bytes> <file name>" per line.
entries=("${(@f)$(/usr/bin/jq -r --arg id "$source_id" '.sources[] | select(.id == $id) | .files[] | "\(.sha256) \(.bytes) \(.path)"' "$manifest")}")
(( ${#entries} > 0 )) || tr_fail "manifest source $source_id lists no files"
destination="$TR_ROOT/Resources/$directory"
parent="${destination:h}"

# Verifies that folder $1 holds exactly the manifest's files with matching sizes and hashes.
# Prints the first differences on stderr when $2 is 1.
verify_folder() {
  local folder="$1" report="${2:-0}" entry hash bytes name actual problems=0
  if [[ ! -d "$folder" ]]; then
    if (( report )); then print -r -- "  missing folder: $folder" >&2; fi
    return 1
  fi
  for entry in "${entries[@]}"; do
    hash="${entry%% *}"; bytes="${${entry#* }%% *}"; name="${entry#* * }"
    if [[ ! -f "$folder/$name" || -L "$folder/$name" ]]; then
      if (( report && problems < 5 )); then print -r -- "  missing: $name" >&2; fi
      problems=$((problems + 1)); continue
    fi
    if [[ "$(/usr/bin/stat -f %z "$folder/$name")" != "$bytes" ]]; then
      if (( report && problems < 5 )); then print -r -- "  size differs: $name" >&2; fi
      problems=$((problems + 1)); continue
    fi
    actual="$(/usr/bin/shasum -a 256 "$folder/$name" | /usr/bin/awk '{print $1}')"
    if [[ "$actual" != "$hash" ]]; then
      if (( report && problems < 5 )); then print -r -- "  SHA-256 differs: $name" >&2; fi
      problems=$((problems + 1))
    fi
  done
  (( problems == 0 )) || return 1
  return 0
}

# The installed folder must also hold nothing else (the app bundle copies the whole folder).
verify_installed() {
  verify_folder "$destination" "${1:-0}" || return 1
  local count
  count="$(/usr/bin/find "$destination" -mindepth 1 | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
  if (( count != ${#entries} )); then
    if (( ${1:-0} )); then print -r -- "  unexpected extra entries in ${destination#$TR_ROOT/}" >&2; fi
    return 1
  fi
  return 0
}

if verify_installed 0; then
  (( quiet )) || tr_log "Lens database verified: ${destination#$TR_ROOT/} (${#entries} files, Lensfun $commit)"
  exit 0
fi
if (( verify_only )); then
  verify_installed 1 || true
  print -r -- "ERROR: the committed lens database is missing or differs from the manifest (${destination#$TR_ROOT/})." >&2
  print -r -- "  Restore it from Git; after a manifest update run Scripts/fetch-lens-database.sh and commit the result." >&2
  exit 1
fi

# Local sources, in order. A source is used only if every file verifies.
candidates=()
[[ -n "$from" ]] && candidates+=("${from:A}")
[[ -n "${TR_LENSFUN_DB_SOURCE:-}" ]] && candidates+=("${TR_LENSFUN_DB_SOURCE:A}")
data_roots=()
[[ -n "${TR_DATA_ROOT:-}" ]] && data_roots+=("${TR_DATA_ROOT:A}")
common_dir="$(git -C "$TR_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
[[ -n "$common_dir" && "${common_dir:t}" == ".git" ]] && data_roots+=("${common_dir:h}")
data_roots+=("$TR_ROOT")
for data_root in "${data_roots[@]}"; do
  [[ "$data_root/Resources/$directory" != "$destination" ]] && candidates+=("$data_root/Resources/$directory")
  # Where the copy lived before it was committed (a Git-ignored folder of an older checkout).
  candidates+=("$data_root/ThirdParty/$directory")
  candidates+=("$data_root/Photo Editor Feasibility Tests/2026-09-27/references/lensfun/data/db")
done

mkdir -p -- "$parent"
staging="$parent/.staging-$$"
cleanup() {
  if [[ -d "$staging" && "$staging" == "$TR_ROOT/Resources/LensDatabase/.staging-"* ]]; then rm -rf -- "$staging"; fi
  return 0
}
trap cleanup EXIT
# Stale staging folders of interrupted runs (only this script creates them).
for stale in "$parent"/.staging-*(N/); do
  if [[ "$stale" == "$TR_ROOT/Resources/LensDatabase/.staging-"* ]]; then rm -rf -- "$stale"; fi
done

install_from_staging() {
  verify_folder "$staging" 1 || return 1
  if [[ -e "$destination" ]]; then
    [[ "$destination" == "$TR_ROOT/Resources/LensDatabase/"* ]] || tr_fail "refusing to replace unexpected path $destination"
    rm -rf -- "$destination"
  fi
  mv -- "$staging" "$destination"
}

for candidate in "${candidates[@]}"; do
  [[ -d "$candidate" ]] || continue
  verify_folder "$candidate" 0 || continue
  mkdir -p -- "$staging"
  for entry in "${entries[@]}"; do
    name="${entry#* * }"
    # An APFS clone when possible (no extra blocks), else a plain copy.
    /bin/cp -c -- "$candidate/$name" "$staging/$name" 2>/dev/null || /bin/cp -- "$candidate/$name" "$staging/$name"
  done
  install_from_staging || tr_fail "copy from $candidate did not verify"
  verify_installed 1 || tr_fail "the installed lens database does not verify"
  tr_log "Lens database installed from a local source and verified: ${destination#$TR_ROOT/} (${#entries} files, Lensfun $commit)"
  exit 0
done

if (( ! download )); then
  print -r -- "ERROR: no local copy of the pinned Lensfun database verified." >&2
  print -r -- "  Give one with --from <lensfun checkout>/data/db (commit $commit), or allow the HTTPS download with --download." >&2
  exit 1
fi

mkdir -p -- "$staging"
base="https://raw.githubusercontent.com/lensfun/lensfun/$commit/data/db"
tr_log "Downloading ${#entries} files from $base"
for entry in "${entries[@]}"; do
  name="${entry#* * }"
  /usr/bin/curl --fail --silent --show-error --location --proto '=https' --max-filesize 8388608 --max-time 120 \
    --output "$staging/$name" "$base/$name" || tr_fail "download failed: $name"
done
install_from_staging || tr_fail "the downloaded files do not match the manifest hashes"
verify_installed 1 || tr_fail "the installed lens database does not verify"
tr_log "Lens database downloaded and verified: ${destination#$TR_ROOT/} (${#entries} files, Lensfun $commit)"

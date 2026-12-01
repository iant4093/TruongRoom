#!/bin/zsh
# Enforces the document 25 dependency rules for Packages/PhotoCore and the app/test targets.
#
#  1. `swift package describe` must succeed (SwiftPM rejects dependency cycles) and every
#     package target must be a planned document 25 target.
#  2. Each target's declared target/product dependencies must be in its allowlist. Every
#     allowed edge points to a strictly lower layer, so the allowed graph is acyclic.
#  3. Each target's Swift `import`s must be in its allowlist (e.g. PhotoDomain imports
#     Foundation only; only PhotoCatalog imports GRDB; only PhotoInterchange imports
#     ZIPFoundation; PhotoImaging and PhotoIntelligence never import each other).
#  4. AppMac never imports GRDB/ZIPFoundation/SQLite3; only its composition root imports the
#     concrete PhotoFiles/PhotoCatalog targets; Tests/AppUITests stays black-box.
#  5. No SQL outside PhotoCatalog: SQL keywords in string literals are rejected in AppMac,
#     the app test targets and every package target except PhotoCatalog (and its tests).
#  6. External pins: Packages/PhotoCore/Package.resolved and the Xcode workspace resolver
#     file both exist, record identical pins, and match TR_PINS (scripts/lib/common.zsh).
#  7. Import never deletes (S03): no unlink/rmdir/removeItem/trashItem/truncate call in the
#     import owner paths, except lines marked `import-removal-allowlist` (the app's own
#     `.partial` cleanup). ImageIO is imported only by PhotoImaging (AppMac and the app
#     tests go through PhotoImaging via the composition root).
#  7c. S19b: the Library organization paths (folder rename/move/new subfolder, Locate Missing
#     Folder, collections, Remove from Catalog) contain no removal call at all.
#  7e. S23a (numbered 7c at dispatch): the Lightroom import never writes to its source: the staging code removes only
#     its own staged files (lines marked `lightroom-staging-removal-allowlist`) and its only
#     write-open is the staged copy's exclusive create; the reader and scanner remove nothing.
#     Batch B1-I (S23b, S23c): the same for every Lightroom path of the import commit, relink, Remove
#     Imported Photos, previews and Smart Previews, the adapters and parsers and their UI; in all of
#     them there is also no move, rename, copy-into-place or file creation, and the only
#     `write(to:)` is the user's own Save Report (lines marked `lightroom-report-save-allowlist`).
#     Pre-build review (batch B1-I): nor a folder creation (only the staging code's own, lines marked
#     `lightroom-staging-create-allowlist`), a creating or truncating open, an attribute, time or
#     extended-attribute change, `write(toFile:)` or a stream writer.
#     Follow-up round 2 (batch B1-I): the PhotoContracts and PhotoDomain Lightroom files are in the set, and so are
#     the composition root's Lightroom hunks (AppMac/Application/CompositionRoot.swift, between the lines
#     `rule-7e-lightroom-begin` and `rule-7e-lightroom-end`; every line of that file naming Lightroom must lie in one).
#  9. S05: PhotoParsers depends on nothing but the CZlib system library and imports only
#     Foundation/FoundationXML/CZlib, plus CryptoKit only inside `#if canImport(CryptoKit)`
#     (ADR-042: SHA-256 with a portable fallback for Linux; stricter than document 25's
#     "Domain at most", so the sources build on Linux for the libFuzzer job); only
#     PhotoParsers imports CZlib.
# 11. S21c (C21-19): PhotoImaging may import CoreText (watermark text with system fonts; nothing
#     bundled). AppMac reaches it only through the composition root's closures.
# 10. S21a: the pinned libjxl binary target `CJXL` (present only after Scripts/build-codecs.sh) is
#     a dependency of PhotoImaging alone, and `import CJXL` appears only in
#     PhotoImaging/Output/LibJXL*.swift, always inside `#if canImport(CJXL)`, so a build
#     without the framework compiles the same sources (ADR-038 item 3, document 25).
#  9b. ADR-057: the SQLite C API (the system SQLite3 module and the CSQLiteHardening shim) is
#     imported only in PhotoCatalog/LightroomSource and PhotoCatalog/Backup, the two places that
#     open untrusted SQLite files; only PhotoCatalog depends on the shim. `--self-test` checks
#     that path rule on fixed paths and exits (it also runs at the start of every run).
#  8. S04 imaging boundaries: AppMac never imports Core Image; Metal/MetalKit only in
#     AppMac/Features/Develop; CIRAWFilter used in code only by PhotoImaging/RAW; Metal
#     sources only in PhotoImaging/Shaders (built by Scripts/compile-metal.sh); no runtime
#     shader compilation (makeLibrary(source:) / newLibraryWithSource) in product code.
# 12. S17a lens data (numbered 10 at dispatch; S21a also took 10): Resources/ProfileManifests/lens-profiles.json is valid and pins the
#     Lensfun commit; the licence and attribution file exists; the COMMITTED
#     Resources/LensDatabase copy matches the manifest's SHA-256 hashes
#     (Scripts/fetch-lens-database.sh --verify) and Git tracks exactly the manifest's files
#     there (nothing under ThirdParty/ is ever committed); every committed
#     `.lcp` file is a project-made synthetic fixture (a real Adobe LCP is never committed,
#     ADR-031 item 5); no Lensfun program code is referenced (the reader is the project's own).
# 14. S18a camera looks: the look manifest is valid; every listed look file exists with its hash and is
#     in the append-only shipped list; no look file is in the bundle resources without a manifest row (none
#     is bundled until S18d ships one deliberately); synthetic test looks and Adobe/vendor profiles never are.
# 13. S22a (numbered 10 at dispatch): untrusted XML is parsed only in PhotoParsers (the bounded, DTD-refusing XMP reader):
#     `XMLParser(` and `XMLDocument(` appear nowhere else in product code. ZIP archives are
#     opened only in PhotoInterchange/Packs (`Archive(`), behind SafeZipIngress.
#
# Planned targets that do not exist yet are skipped. Extending an allowlist is an
# architecture change: update document 25 (and an ADR where required) in the same change.
# Exit status is non-zero on any violation.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

# ---- 9b path rule (ADR-057), defined first so `--self-test` needs no toolchain ----------------
# Where a Swift file may import SQLite3 or CSQLiteHardening (a path relative to the repository).
sqlite_shim_allowed() {
  case "$1" in
    Packages/PhotoCore/Sources/PhotoCatalog/LightroomSource/*.swift) return 0 ;;
    # S05b: a backup being restored is untrusted bytes too (restore uses DEFENSIVE mode).
    Packages/PhotoCore/Sources/PhotoCatalog/Backup/*.swift) return 0 ;;
    *) return 1 ;;
  esac
}
sqlite_import_pattern='^[[:space:]]*(@[A-Za-z_]+([(][^)]*[)])?[[:space:]]+)*((public|package|internal|private|fileprivate)[[:space:]]+)?import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?(SQLite3|CSQLiteHardening)([[:space:]]|[.]|$)'

# Fixed cases: the admitted folders, near-miss names, other targets, tests and the app.
sqlite_shim_self_test() {
  local failures=0 file want actual line
  local -a cases=(
    Packages/PhotoCore/Sources/PhotoCatalog/LightroomSource/UntrustedSQLiteHardening.swift allowed
    Packages/PhotoCore/Sources/PhotoCatalog/LightroomSource/LightroomCatalogReader.swift allowed
    Packages/PhotoCore/Sources/PhotoCatalog/Backup/BackupSchemaGuard.swift allowed
    Packages/PhotoCore/Sources/PhotoCatalog/Backup/Restore/RestoreDefensive.swift allowed
    Packages/PhotoCore/Sources/PhotoCatalog/Store/CatalogStore.swift refused
    Packages/PhotoCore/Sources/PhotoCatalog/BackupTools/Other.swift refused
    Packages/PhotoCore/Sources/PhotoCatalog/LightroomSourceExtra.swift refused
    Packages/PhotoCore/Sources/PhotoCatalog/Backup/notes.txt refused
    Packages/PhotoCore/Sources/PhotoInterchange/Lightroom/Reader.swift refused
    Packages/PhotoCore/Sources/PhotoApplication/Backup/BackupScheduler.swift refused
    Packages/PhotoCore/Tests/PhotoCatalogTests/S23aLightroomReaderTests.swift refused
    AppMac/Application/CompositionRoot.swift refused
  )
  for file want in "${cases[@]}"; do
    if sqlite_shim_allowed "$file"; then actual=allowed; else actual=refused; fi
    if [[ "$actual" != "$want" ]]; then
      print -r -- "SELF-TEST FAILED (9b path): $file is $actual, expected $want" >&2
      failures=$((failures + 1))
    fi
  done
  # The import pattern: every spelling of the import matches; other modules do not.
  for line want in \
    'import SQLite3' match \
    'internal import CSQLiteHardening' match \
    '@preconcurrency import SQLite3' match \
    '  import func CSQLiteHardening.trsqlite_length_limit' match \
    'import CSQLiteHardeningExtra' none \
    'import GRDB' none \
    '// import SQLite3' none; do
    if print -r -- "$line" | grep -qE "$sqlite_import_pattern"; then actual=match; else actual=none; fi
    if [[ "$actual" != "$want" ]]; then
      print -r -- "SELF-TEST FAILED (9b pattern): '$line' gives $actual, expected $want" >&2
      failures=$((failures + 1))
    fi
  done
  return $(( failures > 0 ))
}
if ! sqlite_shim_self_test; then
  tr_fail "the 9b path rule's self-test failed"
fi
if [[ "${1:-}" == "--self-test" ]]; then
  tr_log "9b self-test passed"
  exit 0
fi

tr_require_toolchain

package_dir="$TR_ROOT/Packages/PhotoCore"
violations=0
violation() { print -r -- "VIOLATION: $*" >&2; violations=$((violations + 1)) }

# ---- Allowlists (document 25, "Dependency rules") ---------------------------------------
typeset -A layer allowed_deps allowed_imports
# Layer numbers: an allowed dependency must have a strictly lower layer.
layer=(
  CZlib 0  CJXL 0  CSQLiteHardening 0  PhotoDomain 0
  PhotoParsers 1  PhotoContracts 1
  PhotoFiles 2  PhotoCatalog 2  PhotoImaging 2  PhotoIntelligence 2  PhotoInterchange 2  PhotoApplication 2
)
allowed_deps=(
  CZlib             ""
  CJXL              ""
  CSQLiteHardening  ""
  PhotoDomain       ""
  PhotoParsers      "CZlib"
  PhotoContracts    "PhotoDomain"
  PhotoFiles        "PhotoDomain PhotoContracts"
  PhotoCatalog      "PhotoDomain PhotoContracts PhotoParsers CSQLiteHardening GRDB"
  PhotoImaging      "PhotoDomain PhotoContracts PhotoParsers CJXL"
  PhotoIntelligence "PhotoDomain PhotoContracts"
  PhotoInterchange  "PhotoDomain PhotoContracts PhotoParsers ZIPFoundation"
  PhotoApplication  "PhotoDomain PhotoContracts"
)
# External product -> the only target allowed to depend on it.
typeset -A product_owner
product_owner=(GRDB PhotoCatalog ZIPFoundation PhotoInterchange CJXL PhotoImaging)

allowed_imports=(
  CZlib             ""
  CJXL              ""
  CSQLiteHardening  ""
  PhotoDomain       "Foundation"
  PhotoParsers      "Foundation FoundationXML CZlib CryptoKit"
  PhotoContracts    "Foundation PhotoDomain Metal CoreVideo"
  PhotoFiles        "Foundation PhotoDomain PhotoContracts CryptoKit Darwin System os UniformTypeIdentifiers"
  PhotoCatalog      "Foundation PhotoDomain PhotoContracts PhotoParsers GRDB os SQLite3 CSQLiteHardening"
  PhotoImaging      "Foundation PhotoDomain PhotoContracts PhotoParsers CoreImage CoreGraphics CoreText CoreVideo ImageIO Metal Accelerate IOSurface UniformTypeIdentifiers os simd CJXL"
  PhotoIntelligence "Foundation PhotoDomain PhotoContracts CoreML Vision CoreImage CoreGraphics CoreVideo Accelerate os"
  PhotoInterchange  "Foundation FoundationXML PhotoDomain PhotoContracts PhotoParsers ZIPFoundation os"
  PhotoApplication  "Foundation PhotoDomain PhotoContracts os Observation Synchronization"
)
test_frameworks="Testing XCTest Foundation"

# ---- 1. Package description and planned targets ---------------------------------------
tr_log "Describing package $package_dir"
if ! description="$(xcrun swift package --package-path "$package_dir" \
      --scratch-path "$TR_DERIVED_DATA/PhotoCoreSwiftPM" describe --type json 2>&1)"; then
  print -r -- "$description" >&2
  tr_fail "swift package describe failed (dependency cycle or invalid manifest)"
fi

targets=("${(@f)$(print -r -- "$description" | /usr/bin/jq -r '.targets[].name' | sort)}")
tr_log "Package targets: ${targets[*]}"

base_of() { print -r -- "${1%Tests}" }

for target in "${targets[@]}"; do
  base="$(base_of "$target")"
  if [[ -z "${allowed_deps[$base]+x}" ]]; then
    violation "$target is not a planned document 25 target"
    continue
  fi
  target_json="$(print -r -- "$description" | /usr/bin/jq -c --arg t "$target" '.targets[] | select(.name == $t)')"
  deps=("${(@f)$(print -r -- "$target_json" | /usr/bin/jq -r '((.target_dependencies // []) + (.product_dependencies // []))[]')}")
  deps=("${(@)deps:#}")
  is_test=0; [[ "$target" == *Tests ]] && is_test=1

  # ---- 2. Declared dependencies ----
  allowed=" ${allowed_deps[$base]} "
  (( is_test )) && allowed="$allowed$base "
  for dep in "${deps[@]}"; do
    if [[ "$allowed" != *" $dep "* ]]; then
      violation "$target depends on $dep (allowed: ${${allowed## }%% })"
      continue
    fi
    if [[ -n "${layer[$dep]+x}" ]] && (( ! is_test )) && (( layer[$dep] >= layer[$base] )); then
      violation "$target -> $dep does not point to a lower layer"
    fi
    if [[ -n "${product_owner[$dep]+x}" && "${product_owner[$dep]}" != "$base" ]]; then
      violation "$target depends on $dep; only ${product_owner[$dep]} may"
    fi
  done

  # ---- 3. Imports ----
  source_dir="$package_dir/$(print -r -- "$target_json" | /usr/bin/jq -r '.path')"
  allowed_import_list=" ${allowed_imports[$base]} "
  if (( is_test )); then
    allowed_import_list="$allowed_import_list$test_frameworks $base ${allowed_deps[$base]} "
  fi
  for file in "$source_dir"/**/*.swift(N); do
    while IFS= read -r line; do
      module="$(print -r -- "$line" | sed -E 's/^[[:space:]]*(@[A-Za-z_]+([(][^)]*[)])?[[:space:]]+)*((public|package|internal|private|fileprivate)[[:space:]]+)?import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*).*/\7/')"
      if [[ "$allowed_import_list" != *" $module "* ]]; then
        violation "${file#$TR_ROOT/}: $target imports $module (allowed: ${${allowed_import_list## }%% })"
      fi
    done < <(grep -E '^[[:space:]]*(@[A-Za-z_]+([(][^)]*[)])?[[:space:]]+)*((public|package|internal|private|fileprivate)[[:space:]]+)?import[[:space:]]+' "$file" || true)
  done
done

# ---- 4. App and app-test targets --------------------------------------------------------
forbid_imports() {
  local dir="$1" pattern="$2" reason="$3" file hit
  for file in "$TR_ROOT/$dir"/**/*.swift(N); do
    hit="$(grep -nE "^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+($pattern)\b" "$file" || true)"
    [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: $reason: $hit"
  done
}
forbid_imports AppMac "GRDB|ZIPFoundation|SQLite3|CSQLite" "only PhotoCatalog/PhotoInterchange may import GRDB/SQLite/ZIPFoundation"
forbid_imports Tests/AppIntegrationTests "GRDB|ZIPFoundation|SQLite3|CSQLite" "only PhotoCatalog/PhotoInterchange may import GRDB/SQLite/ZIPFoundation"
forbid_imports AppMac "ImageIO" "only PhotoImaging may import ImageIO (S03)"
forbid_imports AppMac "CZlib" "only PhotoParsers may import CZlib (S05)"
forbid_imports Tests/AppIntegrationTests "CZlib" "only PhotoParsers may import CZlib (S05)"
# PhotoParsers may import CryptoKit (and Foundation alongside it) only behind
# `#if canImport(CryptoKit)`, so the Linux fuzz build compiles the portable SHA-256 (ADR-042).
for file in "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoParsers/**/*.swift(N); do
  grep -q -E '^[[:space:]]*import[[:space:]]+CryptoKit' "$file" || continue
  /usr/bin/awk '
    /^[[:space:]]*#if[[:space:]]+canImport\(CryptoKit\)/ { guarded = 1; next }
    /^[[:space:]]*#(else|endif)/ { guarded = 0; next }
    /^[[:space:]]*import[[:space:]]+CryptoKit/ && !guarded { bad = 1 }
    END { exit bad }
  ' "$file" || violation "${file#$TR_ROOT/}: CryptoKit must be imported only inside #if canImport(CryptoKit) (ADR-042)"
done
forbid_imports Tests/AppIntegrationTests "ImageIO" "only PhotoImaging may import ImageIO (S03)"
# Only the composition root wires concrete services (document 25).
for file in "$TR_ROOT"/AppMac/**/*.swift(N); do
  [[ "$file" == "$TR_ROOT/AppMac/Application/CompositionRoot.swift" ]] && continue
  hit="$(grep -nE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+(PhotoCatalog|PhotoFiles|PhotoImaging|PhotoIntelligence|PhotoInterchange)\b' "$file" || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: only AppMac/Application/CompositionRoot.swift may import concrete service targets: $hit"
done
# Real-UI tests are black-box: no app or package modules, so no hook can bypass the UI.
for file in "$TR_ROOT"/Tests/AppUITests/**/*.swift(N); do
  grep -nE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+' "$file" |
    grep -vE 'import[[:space:]]+(XCTest|Foundation|AppKit|CoreGraphics)([[:space:]]|$)' |
    while IFS= read -r hit; do violation "${file#$TR_ROOT/}: AppUITests must stay black-box: $hit"; done
done

# ---- 10. S21a: libjxl is reached only through PhotoImaging/Output/LibJXL*.swift ---------------
forbid_imports AppMac "CJXL" "only PhotoImaging/Output/LibJXL*.swift may import CJXL (S21a)"
forbid_imports Tests/AppIntegrationTests "CJXL" "only PhotoImaging/Output/LibJXL*.swift may import CJXL (S21a)"
for file in "$TR_ROOT"/Packages/PhotoCore/{Sources,Tests}/**/*.swift(N); do
  grep -q -E '^[[:space:]]*import[[:space:]]+CJXL' "$file" || continue
  if [[ "$file" != "$TR_ROOT/Packages/PhotoCore/Sources/PhotoImaging/Output/LibJXL"*.swift ]]; then
    violation "${file#$TR_ROOT/}: only PhotoImaging/Output/LibJXL*.swift may import CJXL (S21a)"
    continue
  fi
  # The import must be guarded, so the same file compiles in a build without the framework.
  /usr/bin/awk '
    /^[[:space:]]*#if[[:space:]]+canImport\(CJXL\)/ { guarded = 1; next }
    /^[[:space:]]*#(else|endif)/ { guarded = 0; next }
    /^[[:space:]]*import[[:space:]]+CJXL/ && !guarded { bad = 1 }
    END { exit bad }
  ' "$file" || violation "${file#$TR_ROOT/}: CJXL must be imported only inside #if canImport(CJXL) (S21a)"
done
# The binary target may exist only as the Git-ignored clone build-codecs.sh makes.
if [[ -e "$package_dir/Binaries" ]] && ! git -C "$TR_ROOT" check-ignore -q "$package_dir/Binaries"; then
  violation "Packages/PhotoCore/Binaries must stay Git-ignored (built third-party binaries are never committed)"
fi

# ---- 5. No SQL outside PhotoCatalog ------------------------------------------------------
# A string literal containing SQL statement keywords (uppercase, as SQL is written here).
sql_pattern='"[^"]*\b(SELECT[[:space:]].*FROM|INSERT[[:space:]]+INTO|UPDATE[[:space:]]+[A-Za-z_]+[[:space:]]+SET|DELETE[[:space:]]+FROM|PRAGMA[[:space:]]|CREATE[[:space:]]+(TABLE|INDEX|TRIGGER|VIEW)|DROP[[:space:]]+(TABLE|INDEX)|ALTER[[:space:]]+TABLE|BEGIN[[:space:]]+(IMMEDIATE|EXCLUSIVE|TRANSACTION))'
sql_dirs=(AppMac Tests/AppIntegrationTests Tests/AppUITests)
for target in "${targets[@]}"; do
  [[ "$(base_of "$target")" == PhotoCatalog ]] && continue
  target_path="$(print -r -- "$description" | /usr/bin/jq -r --arg t "$target" '.targets[] | select(.name == $t) | .path')"
  sql_dirs+=("Packages/PhotoCore/$target_path")
done
for dir in "${sql_dirs[@]}"; do
  for file in "$TR_ROOT/$dir"/**/*.swift(N); do
    hit="$(grep -nE "$sql_pattern" "$file" | head -3 || true)"
    [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: SQL outside PhotoCatalog: $hit"
  done
done

# ---- 7. Import never deletes sources (S03 brief section 2.3) -----------------------------
removal_pattern='\b(unlink|unlinkat|rmdir|removeItem|trashItem|ftruncate|truncate|removefile)[[:space:]]*\('
for dir in Packages/PhotoCore/Sources/PhotoFiles/Import Packages/PhotoCore/Sources/PhotoFiles/Transfer \
           Packages/PhotoCore/Sources/PhotoApplication/Import Packages/PhotoCore/Sources/PhotoCatalog/Import \
           AppMac/Features/Import AppMac/Features/Library; do
  for file in "$TR_ROOT/$dir"/**/*.swift(N); do
    grep -nE "$removal_pattern" "$file" | grep -v 'import-removal-allowlist' | while IFS= read -r hit; do
      violation "${file#$TR_ROOT/}: removal call in an import owner path (only the own .partial cleanup is allowlisted): $hit"
    done
  done
done

# ---- 7b. Export removes only its own temporaries (S06 brief 4.1) ----------------------------
# The only removal in export code is unlinkat of the job's own `.truongroom-export-<token>-a<n>.partial`
# files; every such call is marked `export-removal-allowlist`. Nothing else may delete.
for dir in Packages/PhotoCore/Sources/PhotoFiles/Output Packages/PhotoCore/Sources/PhotoApplication/Export \
           Packages/PhotoCore/Sources/PhotoImaging/Output Packages/PhotoCore/Sources/PhotoCatalog/Export AppMac/Features/Export; do
  for file in "$TR_ROOT/$dir"/**/*.swift(N); do
    grep -nE "$removal_pattern" "$file" | grep -v 'export-removal-allowlist' | while IFS= read -r hit; do
      violation "${file#$TR_ROOT/}: removal call in an export owner path (only the own temporary cleanup is allowlisted): $hit"
    done
  done
done

# ---- 7c. Folder operations never delete (S19b; S19 brief section 5.1; ADR-048 item 2) ---------
# Rename, move, new subfolder, Locate Missing Folder and Remove from Catalog remove no file and no
# folder: the only file-system calls are openat/fstatat, renameatx_np(RENAME_EXCL), mkdirat and the
# folder flush. (AppMac/Features/Library is already covered by rule 7.)
for file in "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoFiles/Location/FolderRename.swift(N) \
            "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoApplication/Library/**/*.swift(N); do
  grep -nE "$removal_pattern" "$file" | while IFS= read -r hit; do
    violation "${file#$TR_ROOT/}: removal call in a Library organization path (nothing here deletes): $hit"
  done
done

# ---- 7d. S21d (numbered 7c at dispatch; S19b also took 7c): the export preset folder removes only what the user deleted --------------------
# PhotoFiles/Export unlinks exactly two things: a preset file the user deleted (compare-and-swap
# on the bytes it read) and the store's own `.preset.<uuid>.tmp` temporaries. Every such call is
# marked `preset-removal-allowlist`; subfolder creation never removes anything. Scoped to S21d's
# own files: S21c's watermark and asset stores share PhotoFiles/Export and carry their own rule.
for file in "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoFiles/Export/{ExportPresetStore,OutputRootAccess}.swift(N); do
  grep -nE "$removal_pattern" "$file" | grep -v 'preset-removal-allowlist' | while IFS= read -r hit; do
    violation "${file#$TR_ROOT/}: removal call in the export preset store (only the user's Delete and own temporaries are allowlisted): $hit"
  done
done

# ---- 7f. (S22b) Sidecars are read, never written (R2; S22 brief section 9 item 2) -------------------
# The sidecar reader opens O_RDONLY | O_NOFOLLOW and only reads and fstat()s; the sidecar step and the
# adapter never touch the file system otherwise. No write, create, truncate, rename, attribute or time call.
sidecar_write_pattern='\bO_(WRONLY|RDWR|CREAT|TRUNC|APPEND)\b|\b(pwrite|write|writev|rename|renameat|renamex_np|renameatx_np|setxattr|fsetxattr|removexattr|fremovexattr|utimes|futimes|futimens|utimensat|fchmod|chmod|fchown|ftruncate|truncate|flock|unlink|unlinkat)[[:space:]]*\(|\.write\(to:|createFile\('
for file in "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoFiles/Import/SidecarFileRead.swift(N) \
            "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoApplication/Import/SidecarStep.swift(N) \
            "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoInterchange/Presets/{SidecarInterchangeAdapter,StateDocumentAdapter}.swift(N); do
  grep -nE "$sidecar_write_pattern" "$file" | grep -vE '^[0-9]+:[[:space:]]*///?' | while IFS= read -r hit; do
    violation "${file#$TR_ROOT/}: a write-side file call in the sidecar read path (sidecars are never written): $hit"
  done
done

# ---- 7e. (S23a; numbered 7c at dispatch) The Lightroom import never writes to its source (S23a; ADR-032) -------------------
# The staging code removes only its own staged files (every such line is marked
# `lightroom-staging-removal-allowlist`); the reader and the preview scanner remove nothing (the
# preview UI in AppMac/Features/Import is already covered by rule 7). The only write-open is the
# staged copy's exclusive create.
# Batch B1-I (S23b import commit, S23c relink / Remove Imported Photos / previews / Smart Previews): the rule covers
# every Lightroom path, and in all of them nothing is moved, renamed, copied into place or created either. The staged
# copy is written by the staging code's own exclusive-create open (no copyItem); "Remove Imported Photos" and relink
# are catalog writes of OUR catalog (SQL in PhotoCatalog), never a file operation; the only `write(to:)` is the
# user's own Save Report… to a place they pick (lines marked `lightroom-report-save-allowlist`).
lightroom_paths=(
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoFiles/Interchange/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoCatalog/LightroomSource/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoApplication/LightroomImport/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoCatalog/Transactions/Lightroom*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoCatalog/Transactions/RetainedInterchange.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoCatalog/Queries/Lightroom*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoCatalog/Store/GRDBCatalogStore+Lightroom*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoInterchange/Lightroom/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoParsers/Lightroom/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoParsers/Lua/**/*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoImaging/**/*Lightroom*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoImaging/**/SmartPreview*.swift(N)
  "$TR_ROOT"/AppMac/Features/Import/Lightroom*.swift(N)
  "$TR_ROOT"/AppMac/Features/Library/LocateOriginal*.swift(N)
  "$TR_ROOT"/AppMac/Features/Develop/Lightroom*.swift(N)
  # Follow-up round 2 (batch B1-I): the contracts and domain types of the same paths.
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoContracts/Lightroom*.swift(N)
  "$TR_ROOT"/Packages/PhotoCore/Sources/PhotoDomain/**/Lightroom*.swift(N)
)
(( ${#lightroom_paths} >= 29 )) || violation "rule 7e found only ${#lightroom_paths} Lightroom source files: its path list no longer matches the tree"
lightroom_other_write_pattern='\b(createDirectory|mkdir|mkdirat|setAttributes|setResourceValues|utimes|futimes|futimens|utimensat|chmod|fchmod|chown|fchown|setxattr|fsetxattr|removexattr|fremovexattr|fopen|freopen)[[:space:]]*\(|\bO_(CREAT|TRUNC|APPEND)\b|\.write\(toFile:|\b(OutputStream|NSFileCoordinator|FileWrapper)[[:space:]]*\('
lightroom_write_pattern='\b(moveItem|copyItem|replaceItem|replaceItemAt|linkItem|createSymbolicLink|createFile|rename|renamex_np|renameat|renameatx_np|clonefile|copyfile|fcopyfile|mkstemp|FileHandle\(for(Writing|Updating))[[:space:]]*[\(A-Za-z]'
# One Lightroom source text: `$1` names it in a violation, `$2` is its text (line numbers as in the file).
lightroom_check_text() {
  local name="$1" text="$2"
  print -r -- "$text" | grep -nE "$removal_pattern" | grep -v 'lightroom-staging-removal-allowlist' | while IFS= read -r hit; do
    violation "$name: removal call in a Lightroom import path (only the own staged copy is allowlisted): $hit"
  done
  print -r -- "$text" | grep -nE '\bO_(WRONLY|RDWR)\b' | grep -vE '^[0-9]+:[[:space:]]*//' | grep -v 'O_CREAT \| O_EXCL' | while IFS= read -r hit; do
    violation "$name: a write-open other than the staged copy's exclusive create: $hit"
  done
  print -r -- "$text" | grep -nE "$lightroom_write_pattern" | grep -vE '^[0-9]+:[[:space:]]*//' | while IFS= read -r hit; do
    violation "$name: a move, rename, copy or file creation in a Lightroom path (nothing is written next to a Lightroom catalog): $hit"
  done
  print -r -- "$text" | grep -nE '\.write\(to:' | grep -vE '^[0-9]+:[[:space:]]*//' | grep -v 'lightroom-report-save-allowlist' | while IFS= read -r hit; do
    violation "$name: a file write in a Lightroom path (only the user's own Save Report is allowlisted): $hit"
  done
  # Pre-build review (batch B1-I): the calls the patterns above do not name. A folder made next to a catalog, a
  # creating or truncating open without a write flag (`O_RDONLY | O_CREAT` creates a file), a changed attribute,
  # time or extended attribute, `write(toFile:)` and stream or stdio writers. The only folders made are the
  # staging code's own (lines marked `lightroom-staging-create-allowlist`).
  print -r -- "$text" | grep -nE "$lightroom_other_write_pattern" | grep -vE '^[0-9]+:[[:space:]]*//' | grep -v 'lightroom-staging-create-allowlist' \
    | grep -v 'O_CREAT \| O_EXCL' | while IFS= read -r hit; do
    violation "$name: a folder creation, creating open, attribute change or stream write in a Lightroom path: $hit"
  done
}
for file in "${lightroom_paths[@]}"; do
  lightroom_check_text "${file#$TR_ROOT/}" "$(<"$file")"
done
# Follow-up round 2 (batch B1-I): the composition root's Lightroom hunks, with the same patterns. Lines outside the
# hunks are blanked (line numbers stay the file's). The hunks must be well formed, there must be at least as many as
# when the rule was written, and no line naming Lightroom may lie outside them (a new Lightroom hunk is checked too).
composition_root="$TR_ROOT/AppMac/Application/CompositionRoot.swift"
if [[ -f "$composition_root" ]]; then
  composition_hunks="$(awk '/rule-7e-lightroom-begin/ { on = 1; print ""; next } /rule-7e-lightroom-end/ { on = 0; print ""; next }
                           { print (on ? $0 : "") }' "$composition_root")"
  composition_marks="$(awk '/rule-7e-lightroom-begin/ { if (on) printf "nested at %d; ", NR; on = 1; count++; next }
                            /rule-7e-lightroom-end/ { if (!on) printf "end without begin at %d; ", NR; on = 0 }
                            END { if (on) printf "begin without end; "; printf "%d", count }' "$composition_root")"
  composition_count="${composition_marks##*; }"
  [[ "$composition_marks" != *";"* ]] ||
    violation "AppMac/Application/CompositionRoot.swift: rule 7e hunk markers are not balanced: $composition_marks"
  (( ${composition_count:-0} >= 12 )) ||
    violation "AppMac/Application/CompositionRoot.swift: rule 7e found only ${composition_count:-0} Lightroom hunks (expected at least 12)"
  awk '/rule-7e-lightroom-begin/ { on = 1; next } /rule-7e-lightroom-end/ { on = 0; next }
       !on && tolower($0) ~ /lightroom|smartpreview/ { print NR ": " $0 }' "$composition_root" | while IFS= read -r hit; do
    violation "AppMac/Application/CompositionRoot.swift: a line naming Lightroom outside the rule 7e hunks (add it to one): $hit"
  done
  lightroom_check_text "AppMac/Application/CompositionRoot.swift (Lightroom hunks)" "$composition_hunks"
else
  violation "rule 7e: AppMac/Application/CompositionRoot.swift is missing"
fi

# ---- 9b. ADR-057: the SQLite C API only where untrusted SQLite files are opened ---------------
# Rules 2 and 3 already keep the CSQLiteHardening dependency and the SQLite3/CSQLiteHardening
# imports out of every target but PhotoCatalog; inside PhotoCatalog (and anywhere else in the app,
# its tests and the test hosts, which rule 4's `CSQLite\b` does not catch) a Swift file may import
# them only in the folders sqlite_shim_allowed admits: LightroomSource (the Lightroom reader) and
# Backup (S05b restore). PhotoCatalogTests reach the shim through UntrustedSQLiteHardening.
for file in "$TR_ROOT"/{AppMac,Tests,Packages/PhotoCore/Sources,Packages/PhotoCore/Tests}/**/*.swift(N); do
  relative="${file#$TR_ROOT/}"
  hit="$(grep -nE "$sqlite_import_pattern" "$file" | head -3 || true)"
  if [[ -n "$hit" ]] && ! sqlite_shim_allowed "$relative"; then
    violation "$relative: the SQLite C API (SQLite3/CSQLiteHardening) is imported only in PhotoCatalog/LightroomSource and PhotoCatalog/Backup (ADR-057): $hit"
  fi
done

# ---- 8. S04 imaging boundaries -------------------------------------------------------------
# The main actor never touches Core Image or CIRAWFilter (S04 brief 4.3): AppMac never imports
# Core Image; CIRAWFilter is used in code only by PhotoImaging/RAW; Metal/MetalKit appear in
# AppMac only in Features/Develop (the canvas blits presentation textures); Metal shader
# sources live only in PhotoImaging/Shaders and are built only by Scripts/compile-metal.sh.
forbid_imports AppMac "CoreImage" "AppMac never touches Core Image (S04: the canvas only blits)"
forbid_imports Tests/AppIntegrationTests "CoreImage" "app tests never touch Core Image directly"
for file in "$TR_ROOT"/AppMac/**/*.swift(N); do
  [[ "$file" == "$TR_ROOT/AppMac/Features/Develop/"* ]] && continue
  hit="$(grep -nE '^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+(Metal|MetalKit)\b' "$file" || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: only AppMac/Features/Develop may import Metal/MetalKit: $hit"
done
for file in "$TR_ROOT"/AppMac/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N); do
  [[ "$file" == "$TR_ROOT/Packages/PhotoCore/Sources/PhotoImaging/RAW/"* ]] && continue
  hit="$(grep -nE '\bCIRAWFilter[[:space:]]*[(.]' "$file" | head -3 || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: CIRAWFilter is used only in PhotoImaging/RAW: $hit"
done
# ADR-157: the user-clicked updater's network code lives in ONE file; nothing else in the product or its tests may use
# URLSession (the unit tests use a fake `UpdateTransport`; no test touches the network).
for file in "$TR_ROOT"/AppMac/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N) "$TR_ROOT"/Tests/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Tests/**/*.swift(N); do
  [[ "$file" == "$TR_ROOT/AppMac/Features/Updates/UpdateTransport.swift" ]] && continue
  hit="$(grep -nE '\bURLSession\b|\bNWConnection\b|\bCFNetwork\b|import[[:space:]]+Network\b' "$file" | head -3 || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: network code belongs only in AppMac/Features/Updates/UpdateTransport.swift (ADR-157): $hit"
done
# Shaders are built ahead of time, never compiled from source at runtime (document 25).
for file in "$TR_ROOT"/AppMac/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N) "$TR_ROOT"/AppMac/**/*.m(N); do
  hit="$(grep -nE 'makeLibrary\(source:|newLibraryWithSource' "$file" | head -3 || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: runtime shader compilation is forbidden; build it with Scripts/compile-metal.sh: $hit"
done
for file in "$TR_ROOT"/{AppMac,Packages,Tests,Scripts}/**/*.metal(N); do
  [[ "$file" == "$TR_ROOT/Packages/PhotoCore/Sources/PhotoImaging/Shaders/"* ]] && continue
  violation "${file#$TR_ROOT/}: Metal sources belong in Packages/PhotoCore/Sources/PhotoImaging/Shaders (document 25)"
done

# ---- 12. S17a lens data (numbered 10 at dispatch; S21a also took 10) --------------------------
lens_manifest="$TR_ROOT/Resources/ProfileManifests/lens-profiles.json"
lens_license="$TR_ROOT/Resources/Licenses/Lensfun-database.txt"
if [[ ! -f "$lens_manifest" ]]; then
  violation "missing Resources/ProfileManifests/lens-profiles.json"
else
  lens_commit="$(/usr/bin/jq -r '.sources[] | select(.kind == "lensfun") | .version' "$lens_manifest" 2>/dev/null || true)"
  [[ "$lens_commit" =~ '^[0-9a-f]{40}$' ]] || violation "the lens manifest does not pin a Lensfun commit"
  lens_license_id="$(/usr/bin/jq -r '.sources[] | select(.kind == "lensfun") | .license' "$lens_manifest" 2>/dev/null || true)"
  [[ "$lens_license_id" == "CC-BY-SA-3.0" ]] || violation "the lens manifest's Lensfun source is not marked CC-BY-SA-3.0"
  qualified_rows="$(/usr/bin/jq '[.qualification[] | select(.status == "qualified" and (.evidenceRow | length) == 0)] | length' "$lens_manifest" 2>/dev/null || print -r -- 1)"
  (( qualified_rows == 0 )) || violation "the lens manifest has a qualified row without an evidence row"
  auto_aliases="$(/usr/bin/jq '[.aliases[] | select(.requiresConfirmation != true)] | length' "$lens_manifest" 2>/dev/null || print -r -- 1)"
  (( auto_aliases == 0 )) || violation "the lens manifest has an other-mount alias that does not require confirmation"
  if [[ ! -f "$lens_license" ]]; then
    violation "missing Resources/Licenses/Lensfun-database.txt"
  else
    grep -q "$lens_commit" "$lens_license" || violation "Resources/Licenses/Lensfun-database.txt does not name the pinned commit"
    grep -q "Attribution-ShareAlike 3.0 Unported" "$lens_license" || violation "Resources/Licenses/Lensfun-database.txt lacks the CC BY-SA 3.0 licence text"
  fi
  "$TR_ROOT/Scripts/fetch-lens-database.sh" --verify --quiet >&2 ||
    violation "Resources/LensDatabase does not match the manifest hashes (Scripts/fetch-lens-database.sh --verify)"
  # The committed copy is exactly the manifest's file list: a fresh clone builds without the lab
  # or a download (orchestrator decision on S17a phase 1), and nothing else rides along.
  lens_directory="$(/usr/bin/jq -r '.sources[] | select(.kind == "lensfun") | .directory' "$lens_manifest" 2>/dev/null || true)"
  lens_listed="$(/usr/bin/jq -r '.sources[] | select(.kind == "lensfun") | .files[].path' "$lens_manifest" 2>/dev/null | LC_ALL=C sort || true)"
  lens_tracked="$(git -C "$TR_ROOT" ls-files -- "Resources/$lens_directory" | /usr/bin/sed "s|^Resources/$lens_directory/||" | LC_ALL=C sort)"
  [[ -n "$lens_listed" && "$lens_listed" == "$lens_tracked" ]] ||
    violation "Git does not track exactly the manifest's lens database files under Resources/$lens_directory"
  lens_other="$(git -C "$TR_ROOT" ls-files -- 'Resources/LensDatabase' | grep -v "^Resources/$lens_directory/" | head -3 || true)"
  [[ -z "$lens_other" ]] || violation "files outside the manifest's source directory are committed under Resources/LensDatabase: $lens_other"
fi
committed_third_party="$(git -C "$TR_ROOT" ls-files -- 'ThirdParty' | head -3)"
[[ -z "$committed_third_party" ]] || violation "ThirdParty files are committed: $committed_third_party"
while IFS= read -r profile; do
  [[ -n "$profile" ]] || continue
  grep -q "Synthetic, project-made" "$TR_ROOT/$profile" || violation "$profile: a committed .lcp must be a project-made synthetic fixture (never a real Adobe LCP)"
done < <(git -C "$TR_ROOT" ls-files -- '*.lcp' '*.LCP')
for file in "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N) "$TR_ROOT"/AppMac/**/*.swift(N); do
  hit="$(grep -nE '^[[:space:]]*import[[:space:]]+(Lensfun|CLensfun)\b|lf_db_|lfDatabase|lfModifier' "$file" | head -3 || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: Lensfun program code (LGPL) is not used; the reader is the project's own: $hit"
done

# ---- 14. S18a camera looks (numbered at integration) ---------------------------------------------
# Resources/ProfileManifests/camera-looks.json is valid schema 1; every row's file exists under
# Resources/CameraLooks/ with the row's SHA-256; a "qualified" row names its evidence; every line of
# the append-only shipped list still has its row (C18-5). Until S18d ships a look deliberately (a
# manifest row AND a line in the shipped list), NO look file may be in the app's bundle resources:
# a `*.trlook.json` anywhere under Resources/ that the manifest does not list is a violation, and the
# synthetic test looks (Tests/Fixtures/camera-looks, id `test.*`) may never be listed or copied
# (ADR-083 item 2: a test look reaches the app only through `-TRCameraLookTestDirectory` under the
# UI-test guard). No Adobe profile is ever a look (ADR-031 item 5): `.dcp` and `.icc` files are refused
# under Resources/CameraLooks.
look_manifest="$TR_ROOT/Resources/ProfileManifests/camera-looks.json"
look_shipped="$TR_ROOT/Resources/ProfileManifests/camera-looks-shipped.txt"
look_root="$TR_ROOT/Resources/CameraLooks"
if [[ ! -f "$look_manifest" ]]; then
  violation "missing Resources/ProfileManifests/camera-looks.json"
else
  look_schema="$(/usr/bin/jq -r '.schemaVersion' "$look_manifest" 2>/dev/null || true)"
  [[ "$look_schema" == "1" ]] || violation "the camera-look manifest is not schema 1"
  look_keys="$(/usr/bin/jq -r 'keys | join(",")' "$look_manifest" 2>/dev/null || true)"
  [[ "$look_keys" == "looks,schemaVersion" ]] || violation "the camera-look manifest has other top-level keys than looks and schemaVersion"
  look_rows_type="$(/usr/bin/jq -r '.looks | type' "$look_manifest" 2>/dev/null || true)"
  [[ "$look_rows_type" == "array" ]] || violation "the camera-look manifest's looks is not an array"
  unqualified_claims="$(/usr/bin/jq '[.looks[] | select(.qualification.status == "qualified" and ((.qualification.evidence // "") | length) == 0)] | length' "$look_manifest" 2>/dev/null || print -r -- 1)"
  (( unqualified_claims == 0 )) || violation "the camera-look manifest has a qualified look without evidence"
  test_rows="$(/usr/bin/jq '[.looks[] | select((.id | startswith("test.")) or (.displayName | test("synthetic"; "i")))] | length' "$look_manifest" 2>/dev/null || print -r -- 1)"
  (( test_rows == 0 )) || violation "the camera-look manifest lists a synthetic test look (test looks are never bundled; ADR-083 item 2)"
  adobe_rows="$(/usr/bin/jq '[.looks[] | select((.displayName + " " + .style + " " + .source + " " + .id) | test("adobe"; "i"))] | length' "$look_manifest" 2>/dev/null || print -r -- 1)"
  (( adobe_rows == 0 )) || violation "the camera-look manifest names Adobe in a look (never a source or a name of our own rendering; ADR-031 item 5)"
  typeset -A look_listed
  while IFS=$'\t' read -r look_id look_version look_path look_hash; do
    [[ -n "$look_id" ]] || continue
    look_listed[$look_path]=1
    [[ "$look_path" == "$look_id/$look_version.trlook.json" ]] || violation "camera look $look_id v$look_version is not at <id>/<version>.trlook.json"
    if [[ ! -f "$look_root/$look_path" ]]; then
      violation "camera look $look_id v$look_version is listed but Resources/CameraLooks/$look_path is missing"
    else
      actual_hash="$(/usr/bin/shasum -a 256 "$look_root/$look_path" | /usr/bin/awk '{print $1}')"
      [[ "$actual_hash" == "$look_hash" ]] || violation "camera look $look_id v$look_version does not match its manifest hash"
    fi
    grep -qE "^$look_id $look_version $look_hash\$" "$look_shipped" 2>/dev/null ||
      violation "camera look $look_id v$look_version is bundled but not in camera-looks-shipped.txt (shipping a look is deliberate: S18d)"
  done < <(/usr/bin/jq -r '.looks[] | [.id, (.version | tostring), .path, .sha256] | @tsv' "$look_manifest" 2>/dev/null)
  if [[ -f "$look_shipped" ]]; then
    while read -r shipped_id shipped_version shipped_hash; do
      [[ -n "$shipped_id" && "$shipped_id" != \#* ]] || continue
      present="$(/usr/bin/jq --arg id "$shipped_id" --arg v "$shipped_version" --arg h "$shipped_hash" '[.looks[] | select(.id == $id and (.version | tostring) == $v and .sha256 == $h)] | length' "$look_manifest" 2>/dev/null || print -r -- 0)"
      (( present == 1 )) || violation "a shipped camera look is gone from the manifest (append-only): $shipped_id v$shipped_version"
    done < "$look_shipped"
  else
    violation "missing Resources/ProfileManifests/camera-looks-shipped.txt"
  fi
  for file in "$TR_ROOT"/Resources/**/*.trlook.json(N); do
    relative="${file#$look_root/}"
    [[ "$file" == "$look_root/"* && -n "${look_listed[$relative]:-}" ]] ||
      violation "${file#$TR_ROOT/}: a look file is inside the app bundle resources without a manifest row (no look is bundled until S18d ships one deliberately)"
  done
fi
for file in "$TR_ROOT"/Resources/CameraLooks/**/*.(dcp|DCP|icc|ICC|icm|ICM|lcp|LCP|xmp|XMP)(N); do
  violation "${file#$TR_ROOT/}: only project-made .trlook.json files belong in Resources/CameraLooks (never an Adobe or vendor profile)"
done
# The bundle copies whole folders of Resources/: the synthetic fixtures must never be referenced by the app target.
if grep -qE 'Tests/Fixtures/camera-looks|fuzz-seeds/camera-look' "$TR_ROOT/TruongRoom.xcodeproj/project.pbxproj"; then
  violation "the Xcode project references the synthetic camera-look fixtures (they are never bundled)"
fi
for file in "$TR_ROOT"/AppMac/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N); do
  hit="$(grep -nE 'Tests/Fixtures/camera-looks|test\.synthetic\.' "$file" | head -3 || true)"
  [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: product code names the synthetic test looks: $hit"
done

# ---- 13. S22a: XML and ZIP ingress boundaries ----------------------------------------------
for file in "$TR_ROOT"/AppMac/**/*.swift(N) "$TR_ROOT"/Packages/PhotoCore/Sources/**/*.swift(N); do
  if [[ "$file" != "$TR_ROOT/Packages/PhotoCore/Sources/PhotoParsers/"* ]]; then
    hit="$(grep -nE '\b(XMLParser|XMLDocument)[[:space:]]*\(' "$file" | head -3 || true)"
    [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: XML is parsed only in PhotoParsers (the bounded XMP reader): $hit"
  fi
  if [[ "$file" != "$TR_ROOT/Packages/PhotoCore/Sources/PhotoInterchange/Packs/"* ]]; then
    hit="$(grep -nE '(^|[^A-Za-z_])Archive[[:space:]]*\((url|data):' "$file" | head -3 || true)"
    [[ -z "$hit" ]] || violation "${file#$TR_ROOT/}: ZIP archives are opened only in PhotoInterchange/Packs (SafeZipIngress): $hit"
  fi
done

# ---- 6. External pins identical in SwiftPM and Xcode -------------------------------------
if [[ ! -f "$TR_PACKAGE_RESOLVED" ]]; then
  violation "missing ${TR_PACKAGE_RESOLVED#$TR_ROOT/}"
elif [[ ! -f "$TR_XCODE_RESOLVED" ]]; then
  violation "missing ${TR_XCODE_RESOLVED#$TR_ROOT/} (Xcode must resolve the same pins)"
else
  swiftpm_pins="$(/usr/bin/jq -S -c '[.pins[] | {identity, location, state}] | sort_by(.identity)' "$TR_PACKAGE_RESOLVED")"
  xcode_pins="$(/usr/bin/jq -S -c '[.pins[] | {identity, location, state}] | sort_by(.identity)' "$TR_XCODE_RESOLVED")"
  [[ "$swiftpm_pins" == "$xcode_pins" ]] || violation "SwiftPM and Xcode resolver files record different pins"
  for pin in "${TR_PINS[@]}"; do
    identity="${pin%% *}"; rest="${pin#* }"; version="${rest%% *}"; revision="${rest#* }"
    actual="$(/usr/bin/jq -r --arg id "$identity" '.pins[] | select(.identity == $id) | "\(.state.version) \(.state.revision)"' "$TR_PACKAGE_RESOLVED")"
    [[ "$actual" == "$version $revision" ]] || violation "$identity pinned to '$actual', expected '$version $revision'"
  done
  pinned_count="$(/usr/bin/jq '.pins | length' "$TR_PACKAGE_RESOLVED")"
  (( pinned_count == ${#TR_PINS} )) || violation "Package.resolved has $pinned_count pins; TR_PINS lists ${#TR_PINS}"
  tr_log "Pins: $swiftpm_pins"
fi

if (( violations > 0 )); then
  tr_fail "$violations dependency rule violation(s)"
fi
tr_log "DEPENDENCY RULES PASSED (${#targets[@]} package targets checked)"

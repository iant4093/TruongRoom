#!/bin/zsh
# Release build, ad-hoc signature verification, DMG and checksums.
# Usage: Scripts/package-dmg.sh [--marketing-version 0.1.<run number> --build-number <run number>]
#        (writes dist/TruongRoom-macOS.dmg and dist/SHA256SUMS). The version options become xcodebuild settings (ADR-157),
#        so the app reports 0.1.<run number> and the update check can compare it with the next tag v0.1.<run number>.
#        Without them the project's own 0.1.0 / 1 are used.
# Needs Xcode 27 on an Apple Silicon Mac (Scripts/build.sh checks). No Apple ID or paid account:
# the app is ad-hoc signed by the Xcode project, not notarized.
set -euo pipefail
source "${0:A:h}/lib/common.zsh"

app="$("$TR_ROOT/Scripts/build.sh" --configuration Release "$@" | tail -1)"
[[ -d "$app" ]] || tr_fail "build did not produce an app: $app"

tr_log "Verifying the signature of $app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
signature="$(/usr/bin/codesign -dvv "$app" 2>&1)"
print -r -- "$signature" | grep -q 'Signature=adhoc' || tr_fail "expected an ad-hoc signature (Signature=adhoc)"
[[ "$(/usr/bin/lipo -archs "$app/Contents/MacOS/TruongRoom")" == arm64 ]] || tr_fail "expected an arm64-only executable"

dist="$TR_ROOT/dist"
stage="$(mktemp -d "${TMPDIR:-/tmp}/truongroom-dmg.XXXXXX")"
trap 'python3 -I -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$stage"' EXIT
mkdir -p "$dist"
rm -f -- "$dist/TruongRoom-macOS.dmg" "$dist/SHA256SUMS"
/usr/bin/ditto "$app" "$stage/TruongRoom.app"
ln -s /Applications "$stage/Applications"

tr_log "Creating the DMG"
# CI sets MAKE_DMG (TruongTemplate's designed window); a local build gets a plain disk image.
if [[ -n "${MAKE_DMG:-}" ]]; then
  "$MAKE_DMG" "$stage/TruongRoom.app" "$dist/TruongRoom-macOS.dmg"
else
  /usr/bin/hdiutil create -volname "TruongRoom" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dist/TruongRoom-macOS.dmg" >/dev/null
fi
/usr/bin/hdiutil verify "$dist/TruongRoom-macOS.dmg" >/dev/null

( cd "$dist" && /usr/bin/shasum -a 256 TruongRoom-macOS.dmg > SHA256SUMS && /usr/bin/shasum -a 256 -c SHA256SUMS )
tr_log "Done: $dist/TruongRoom-macOS.dmg"
print -r -- "$dist/TruongRoom-macOS.dmg"

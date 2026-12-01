#!/bin/zsh
# Compiles PhotoImaging's Metal shaders: the Core Image kernels into PhotoImaging.metallib
# and the compute kernels into PhotoImagingCompute.metallib (written next to it). The single
# shader build path (document 25) used by the app target's build phase and by
# Scripts/test-unit.sh for the kernel tests. Shaders are never compiled at runtime.
#
# Usage: Scripts/compile-metal.sh [--output <PhotoImaging.metallib>] [--air <file.air>]
#   --output  default: <build products>/Metal/PhotoImaging.metallib (ADR-087: outside the checkout)
#   --air     intermediate .air (default: next to the output)
# Prints the Core Image library's path; the compute library is <output dir>/PhotoImagingCompute.metallib.
#
# Steps: `xcrun -sdk macosx metal -c -fcikernel -mmacosx-version-min=27.0` then
# `xcrun -sdk macosx metallib -cikernel` (Core Image kernels); `metal -c` then `metallib`
# (compute kernels). Fast math is off so the clipping thresholds are exact IEEE comparisons
# and no conversion is relaxed. Standalone on purpose (no lib/common.zsh): Xcode runs it
# inside the user-script sandbox with only its declared inputs readable.
# S10: first Scripts/gen-color-constants.sh checks that the committed Swift color constants equal
# the one table (Shaders/TRColorConstants.table) and writes the Metal constants header next to the
# .air (`<air dir>/TRColorConstants.generated.h`, a declared output of the Xcode build phase); the
# Core Image compile gets that folder as an include path. TRKernels.ci.metal includes TRColorKernels.ci.metal (one translation unit).
set -euo pipefail

script_dir="${0:A:h}"
root="${script_dir:h}"
source_file="$root/Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRKernels.ci.metal"
compute_source="$root/Packages/PhotoCore/Sources/PhotoImaging/Shaders/TRCompute.metal"
output=""
air=""
while (( $# )); do
  case "$1" in
    --output) output="${2:?missing output path}"; shift ;;
    --air) air="${2:?missing air path}"; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) print -r -- "ERROR: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
# ADR-087: products live outside the checkout (the same place Scripts/lib/common.zsh derives).
[[ -n "$output" ]] || output="${TR_DERIVED_DATA:-${TR_BUILD_ROOT:-$HOME/Library/Caches/app.truongroom.TruongRoom.build/${root:t}}/DerivedData}/Metal/PhotoImaging.metallib"
[[ -n "$air" ]] || air="${output:r}.air"
[[ -f "$source_file" ]] || { print -r -- "ERROR: kernel source missing: $source_file" >&2; exit 1 }
[[ -f "$compute_source" ]] || { print -r -- "ERROR: kernel source missing: $compute_source" >&2; exit 1 }
# S13: the detail kernels (included by TRKernels.ci.metal: one translation unit, one .air).
detail_source="${source_file:h}/TRDetailKernels.ci.metal"
[[ -f "$detail_source" ]] || { print -r -- "ERROR: kernel source missing: $detail_source" >&2; exit 1 }
# S14: the detail-band kernels (Clarity, Texture; included by TRKernels.ci.metal after the detail kernels).
band_source="${source_file:h}/TRDetailBandKernels.ci.metal"
[[ -f "$band_source" ]] || { print -r -- "ERROR: kernel source missing: $band_source" >&2; exit 1 }
# ADR-095: the detail-band kernels version 2 (included by TRKernels.ci.metal after version 1's).
band2_source="${source_file:h}/TRDetailBandV2Kernels.ci.metal"
[[ -f "$band2_source" ]] || { print -r -- "ERROR: kernel source missing: $band2_source" >&2; exit 1 }
color_source="${source_file:h}/TRColorKernels.ci.metal"
[[ -f "$color_source" ]] || { print -r -- "ERROR: kernel source missing: $color_source" >&2; exit 1 }
# S11: the tone curve kernel (included by TRKernels.ci.metal like the color kernels).
curve_source="${source_file:h}/TRCurveKernels.ci.metal"
[[ -f "$curve_source" ]] || { print -r -- "ERROR: kernel source missing: $curve_source" >&2; exit 1 }
# S12: TRKernels.ci.metal also includes TRGradeKernels.ci.metal (after the color kernels).
grade_source="${source_file:h}/TRGradeKernels.ci.metal"
[[ -f "$grade_source" ]] || { print -r -- "ERROR: kernel source missing: $grade_source" >&2; exit 1 }
# S15: the effects kernels (included by TRKernels.ci.metal after the color kernels).
effects_source="${source_file:h}/TREffectsKernels.ci.metal"
[[ -f "$effects_source" ]] || { print -r -- "ERROR: kernel source missing: $effects_source" >&2; exit 1 }
# S17b: the optics kernels (lens vignetting; included by TRKernels.ci.metal at its end).
optics_source="${source_file:h}/TROpticsKernels.ci.metal"
[[ -f "$optics_source" ]] || { print -r -- "ERROR: kernel source missing: $optics_source" >&2; exit 1 }
# S18a: the camera look kernel (OP-LOOK-1; included by TRKernels.ci.metal after the optics kernels).
look_source="${source_file:h}/TRLookKernels.ci.metal"
[[ -f "$look_source" ]] || { print -r -- "ERROR: kernel source missing: $look_source" >&2; exit 1 }
# S17d: the defringe kernels (included by TRKernels.ci.metal last: they use the detail and color helpers).
defringe_source="${source_file:h}/TRDefringeKernels.ci.metal"
[[ -f "$defringe_source" ]] || { print -r -- "ERROR: kernel source missing: $defringe_source" >&2; exit 1 }
# ADR-140: the scene-stage and tone curve version 2 kernels (included by TRKernels.ci.metal after the defringe
# kernels; placeholders until their packets land).
for adr140_source in TRSceneKernels.ci.metal TRCurveV2Kernels.ci.metal; do
  [[ -f "${source_file:h}/$adr140_source" ]] || { print -r -- "ERROR: kernel source missing: ${source_file:h}/$adr140_source" >&2; exit 1 }
done
# ADR-144: presence v2, basicTone v2 (T10) and grain v5 kernels (included by TRKernels.ci.metal after the ADR-140
# kernels; placeholders until their packets land).
for adr144_source in TRPresenceV2Kernels.ci.metal TRToneT10Kernels.ci.metal TRGrainV5Kernels.ci.metal; do
  [[ -f "${source_file:h}/$adr144_source" ]] || { print -r -- "ERROR: kernel source missing: ${source_file:h}/$adr144_source" >&2; exit 1 }
done
compute_output="${output:h}/PhotoImagingCompute.metallib"
compute_air="${air:r}-compute.air"
mkdir -p -- "${output:h}" "${air:h}"

if ! xcrun -sdk macosx --find metal > /dev/null 2>&1; then
  print -r -- "ERROR: the Metal compiler is not installed (Xcode ▸ Settings ▸ Components ▸ Metal Toolchain; EXP-009)." >&2
  exit 1
fi

# S10: the color constants (one table → the committed Swift file, checked; the Metal header, written).
generated="${air:h}"
"$script_dir/gen-color-constants.sh" --check-swift --metal "$generated/TRColorConstants.generated.h" > /dev/null

xcrun -sdk macosx metal -c -fcikernel -mmacosx-version-min=27.0 -fno-fast-math -I "$generated" \
  "$source_file" -o "$air"
xcrun -sdk macosx metallib -cikernel "$air" -o "$output"
xcrun -sdk macosx metal -c -mmacosx-version-min=27.0 -fno-fast-math "$compute_source" -o "$compute_air"
xcrun -sdk macosx metallib "$compute_air" -o "$compute_output"
print -r -- "$output"

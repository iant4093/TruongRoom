<div align="center">

<img src="AppMac/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256@1x.png" width="96" alt="TruongRoom app icon">

# TruongRoom

A native macOS RAW photo editor with Library, Develop and Export workspaces, for RAW files Apple can decode (tested mostly with the Canon EOS R7), with a Lightroom Classic-style layout.

[Download latest DMG](https://github.com/iant4093/TruongRoom/releases/latest/download/TruongRoom-macOS.dmg) · [Releases](https://github.com/iant4093/TruongRoom/releases) · [Build status](https://github.com/iant4093/TruongRoom/actions) · [Report an issue](https://github.com/iant4093/TruongRoom/issues)

[![Download for macOS](https://img.shields.io/badge/Download_for_macOS-0A84FF?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/iant4093/TruongRoom/releases/latest/download/TruongRoom-macOS.dmg)

![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
![AppKit](https://img.shields.io/badge/UI-AppKit_%2B_SwiftUI-007AFF?logo=swift&logoColor=white)
![macOS](https://img.shields.io/badge/macOS-27%2B_(Apple_Silicon)-000000?logo=apple&logoColor=white)
![Status](https://img.shields.io/badge/status-Beta_1_(early)-FF9F0A)
![Catalog](https://img.shields.io/badge/catalog-SQLite_(GRDB)-6E3FA3)
[![CI](https://github.com/iant4093/TruongRoom/actions/workflows/ci.yml/badge.svg)](https://github.com/iant4093/TruongRoom/actions/workflows/ci.yml)

</div>

---

TruongRoom is a RAW photo editor for people who like the Lightroom Classic way of working. The window follows its layout: navigation and presets on the left, the photo in the middle, histogram and adjustments on the right, a filmstrip below, with Library, Develop and Export as separate workspaces.

It opens your photos where they are, keeps your edits in a separate catalog and never changes the originals. Everything runs on your Mac: no account, no cloud, no telemetry, and no background network requests; the app contacts GitHub only when you click Check for Updates.

> **Beta 1: early and incomplete.** It is a first public build, not a Lightroom replacement.
> See [Known gaps](#known-gaps) before you edit photos you care about.

## Screenshots

Screenshots will be added once public-domain sample photos are chosen. The author's own test photos are private.

## Features

What is in the Beta 1 build:

**Library**

- Import photos from folders and cards without moving or changing them; originals stay where they are
- Grid and loupe views, filter bar, sources panel, collections and smart collections
- Flags, stars and color labels; virtual copies and stacks; keywords and a metadata panel; locate missing originals
- Import from a Lightroom Classic catalog, read from a copy and never written
- Catalog autosave, with backup and restore
- Check for Updates…, run only when you click it (no automatic or background checks)

**Develop**

- White balance, basic tone, tone curve, color mixer, color grading, detail and effects panels
- Crop, Transform sliders, vignette, grain, Dehaze, sharpening, black and white, targeted adjustments, history and snapshots, copy and sync settings
- Before/after view and Option-key slider views
- Lens corrections from the bundled Lensfun database, and your own Adobe LCP files if you import them
- Presets: import and export Lightroom-format XMP presets

**Export**

- A dedicated Export workspace: JPEG, PNG, HEIC, AVIF and TIFF, with size, output sharpening, color, metadata, naming, watermark and export presets
- JPEG XL when the build includes the optional encoder (see [Build locally](#build-locally))

## Known gaps

- Auto white balance, the white balance eyedropper, automatic Upright, the Navigator panel and Defringe are not available. Auto Tone is approximate and not matched to Lightroom.
- The starting look is Apple's default RAW rendering, not Lightroom's Camera Faithful or Adobe Standard.
- Basic tone, HSL, Color Grading, Clarity, Texture and Dehaze are not yet matched to Lightroom.
- No masks, Remove, Denoise or Super Resolution yet; noise reduction is Apple's.
- Lightroom catalog import has not yet been run on a full personal catalog.
- Not notarized: builds are ad-hoc signed and need "Open Anyway" once.
- Apple Silicon and macOS 27 only.
- Not yet through its full stress-test campaign. No speed or Lightroom-parity claims are made.

## Install

Download the latest build from [GitHub Releases](https://github.com/iant4093/TruongRoom/releases/latest).

**macOS** (Apple Silicon, macOS 27 or later)

1. Download [TruongRoom-macOS.dmg](https://github.com/iant4093/TruongRoom/releases/latest/download/TruongRoom-macOS.dmg) and drag TruongRoom into Applications.
2. Open TruongRoom. macOS will say it can't verify the developer, because release builds are ad-hoc signed rather than notarized. Click **Done**, then go to **System Settings › Privacy & Security**, scroll down to the message about TruongRoom and click **Open Anyway**, then confirm with your password. You only need to do this once.

To update, choose **TruongRoom › Check for Updates…**. It contacts GitHub only when you click it, downloads the new DMG from this repository's Releases and checks it against the release's `SHA256SUMS`; you then drag the new TruongRoom into Applications. There is no automatic or background update check.

## Tech stack

| Area | Technologies |
|---|---|
| Interface | AppKit and SwiftUI, Swift 6 |
| Imaging | Apple RAW decoding and Core Image with project-built Metal kernels, ImageIO for output formats |
| Catalog | SQLite through [GRDB.swift](https://github.com/groue/GRDB.swift), edit recipes stored as versioned data |
| Presets | XMP parsing and ZIP packs through [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) |
| Lens data | Lensfun database (data only, CC BY-SA 3.0) |
| Updates | Manual check against this repository's GitHub Releases, SHA-256 verification of the downloaded DMG; no background requests |
| Optional | libjxl for JPEG XL export, built from pinned sources |

## Build locally

Requires an Apple Silicon Mac with **Xcode 27** selected and macOS 27 or later.

```bash
Scripts/build.sh                 # Release build; prints the path of TruongRoom.app
Scripts/package-dmg.sh           # build, verify the ad-hoc signature, write dist/TruongRoom-macOS.dmg and SHA256SUMS
Scripts/build-codecs.sh          # optional: build libjxl from pinned sources to enable JPEG XL export
```

Open `TruongRoom.xcodeproj` and run the `TruongRoom` scheme to work in Xcode.

## Tests

```bash
Scripts/verify-dependencies.sh   # module dependency and import rules
Scripts/compile-metal.sh         # builds the Core Image kernel library the imaging tests load
cd Packages/PhotoCore && xcrun swift test --no-parallel
```

CI skips the `PhotoImagingTests` target, because it compares GPU output at full size and needs a real Apple GPU; run it on your Mac.

The tests use only the synthetic fixtures in `Tests/Fixtures`; they never need real photos.

## CI and releases

Pull requests and pushes to `main` run:

1. Workflow and secret checks (actionlint, shellcheck, zizmor, Gitleaks and CodeQL for workflows).
2. The module dependency rules and the PhotoCore unit tests on Xcode 27 (there is no SwiftLint step: the repository has no lint configuration).
3. A Release build, an ad-hoc signature check and packaging of `TruongRoom-macOS.dmg` with `SHA256SUMS`.

After all gates pass, each push to `main` publishes a GitHub Release `v<major>.<minor>.<run number>` titled "Beta 1 (early)" with the DMG and `SHA256SUMS`, plus a build provenance attestation. Pull requests never publish. GitHub Actions are pinned to commit SHAs, and Dependabot checks them weekly.

## Repository layout

```text
.
├── AppMac/                 The macOS app: workspaces, windows, composition root, build settings
├── Packages/PhotoCore/     Core library: domain, catalog, files, imaging, interchange, tests
├── Resources/              Lens database, profile manifests and licence texts bundled into the app
├── Scripts/                Build, packaging, codecs, Metal and dependency-rule scripts
├── Tests/                  Synthetic fixtures and the oracles the unit tests call
├── TruongRoom.xcodeproj/
├── .github/                CI workflow and Dependabot
├── LICENSE                 MIT
└── README.md
```

## Third-party software and data

TruongRoom is MIT licensed (`LICENSE`). It includes the components below; their licence texts are in
`Resources/Licenses/`, which also lists versions and pins in `THIRD-PARTY-NOTICES.md`.

- GRDB.swift 7.11.1 (MIT) and ZIPFoundation 0.9.20 (MIT)
- Lensfun lens database, data only, unmodified (CC BY-SA 3.0), licensed separately from the code
- In builds with JPEG XL: libjxl 0.12.0 (BSD-3-Clause), Highway (Apache-2.0 or BSD-3-Clause), Brotli (MIT), skcms (BSD-3-Clause)

No Adobe software, profile or data is included. TruongRoom is not affiliated with or endorsed by Adobe.
Canon, Lightroom and other names belong to their owners.

TruongRoom is licensed under the MIT License.

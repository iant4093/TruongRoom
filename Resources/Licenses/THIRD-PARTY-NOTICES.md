# Third-party notices

TruongRoom is released under the MIT License (`TruongRoom-LICENSE`). It includes the software below.
The full license text of each component is in this folder under the file named in its row.
Versions, commits and hashes are the ones the build pins (`Packages/PhotoCore/Package.swift`,
`Scripts/build-codecs.sh`, `Scripts/codecs-archives.lock`).

## Always included

| Component | Version | Source | Pin | License | File |
|---|---|---|---|---|---|
| GRDB.swift | 7.11.1 | https://github.com/groue/GRDB.swift | revision b83108d10f42680d78f23fe4d4d80fc88dab3212 | MIT | `GRDB-LICENSE` |
| ZIPFoundation | 0.9.20 | https://github.com/weichsel/ZIPFoundation | revision 22787ffb59de99e5dc1fbfe80b19c97a904ad48d | MIT | `ZIPFoundation-LICENSE` |

GRDB.swift is the SQLite toolkit of the catalog. SQLite itself is the copy that ships with macOS.
ZIPFoundation reads the entries of develop preset packs (ZIP files) when presets are imported.

## Data always included

| Data | Source | Pin | License | File |
|---|---|---|---|---|
| Lensfun lens database (`data/db`, unmodified) | https://github.com/lensfun/lensfun | commit bbd4332a9ec566fd9aa548c9e0d8ced238c56261; every file's SHA-256 in `ProfileManifests/lens-profiles.json` | CC BY-SA 3.0 | `Lensfun-database.txt` |

The lens database is data only, read by TruongRoom's own reader; no Lensfun program code is used or
included. It keeps its own license, separate from TruongRoom's.

## Data included

| Component | Version | Source | Pin | License | File |
|---|---|---|---|---|---|
| Lensfun lens database (data only) | commit bbd4332a | https://github.com/lensfun/lensfun | `data/db/*.xml` at bbd4332a9ec566fd9aa548c9e0d8ced238c56261, unmodified, SHA-256 per file in `ProfileManifests/lens-profiles.json` | CC BY-SA 3.0 | `Lensfun-database.txt` |

Lensfun lens database, © the Lensfun contributors, licensed CC BY-SA 3.0, included unmodified. It is
used for lens identity and lens corrections (labeled unqualified until measured). No Lensfun program
code (LGPL-3.0) is used. Lens profiles you import yourself (Adobe LCP files) are copied into this
Mac's Application Support folder for your own use only; none is bundled with the app.

## Included only in builds with the JPEG XL encoder

These are compiled from source by `Scripts/build-codecs.sh` into one static library and linked into
the app. A build without that library has no JPEG XL export (the Export workspace says so) and
contains none of this code; About ▸ Acknowledgements states which case applies.

| Component | Version | Source | Commit | Archive SHA-256 | License | Files |
|---|---|---|---|---|---|---|
| libjxl (JPEG XL reference implementation) | 0.12.0 | https://github.com/libjxl/libjxl | a7a9c787341cf703dede03c2009fa460cae5e5df | 03e9be69a30be4011f559da75328b6d7cea8ad921fabfbd551ce10bf45cdc992 | BSD-3-Clause, with an additional patent grant | `libjxl-LICENSE`, `libjxl-PATENTS` |
| Highway | 1.2.0 | https://github.com/google/highway | 457c891775a7397bdb0376bb1031e6e027af1c48 | see `Scripts/codecs-archives.lock` | Apache-2.0 or BSD-3-Clause (dual) | `highway-LICENSE`, `highway-LICENSE-BSD3` |
| Brotli | 1.2.0 | https://github.com/google/brotli | 028fb5a23661f123017c060daa546b55cf4bde29 | see `Scripts/codecs-archives.lock` | MIT | `brotli-LICENSE` |
| skcms | 2025-09-16 | https://github.com/google/skcms | 96d9171c94b937a1b5f0293de7309ac16311b722 | see `Scripts/codecs-archives.lock` | BSD-3-Clause | `skcms-LICENSE` |

Build options: static library, skcms color management, metadata boxes on, JPEG transcoding off,
`-O2 -DNDEBUG -fvisibility=hidden`, C++17, arm64, macOS 27.0. The sources are unmodified.

## Not included

HEIC, AVIF, PNG, TIFF and JPEG files are written by Apple's ImageIO, which is part of macOS. No Adobe
software, profile or data is included.

Synthetic, project-made fuzz seeds (MIT). No private data.
json/    StrictJSON inputs.
recipe/  RecipeDecoder inputs (recipe schema 1 with a synthetic asset ID).
zlib/    BoundedZlib inputs: a 4-byte little-endian declared decoded length, then a zlib stream.
         19-49 (G3, graph v3): one seed per declared operation kind this build cannot render
         (each must decode to "unsupported"), the canonical order and the graph-version gate.
         Their bytes and expected outcomes are Tests/Fixtures/recipes/g3-seed-expect.json.
         s13-01 … s13-37 (S13): sharpen v1 and noiseReduction v1: valid values, the reserved
         noise-reduction fields, every rejection, the canonical order and the graph gate
         (Tests/Fixtures/recipes/s13-seed-expect.json). The G3 seeds 22 and 32 lost "-unavailable".
         s14-01 … s14-24 (S14): detailBand v1: valid values, every rejection, the canonical order and
         the graph gate; dehaze (blocked, ADR-062 item 4) is "unsupported" whatever its parameters,
         and malformed only for structure (order, duplicate, graph gate)
         (Tests/Fixtures/recipes/s14-seed-expect.json). The G3 seed 27 lost "-unavailable".
         28 and 30 (presence, colorMixer) decode since S10 and lost the "-unavailable" suffix.
         s10-01 … s10-29 (S10): presence v1 and colorMixer v1, valid and rejected (ranges, key
         sets, list lengths, modes, order, graph gate, later versions); bytes and expected outcomes
         are Tests/Fixtures/recipes/s10-seed-expect.json.
         29 (toneCurve) decodes since S11 and lost the "-unavailable" suffix; s10-29 now carries
         the camera look (S18) as its still-unavailable kind instead of the tone curve.
         s11-01 … s11-41 (S11): toneCurve v1, valid and rejected (knot counts, x order and ends,
         ranges, fractions, key sets, parametric values and splits, order, graph gate, a later
         version); bytes and expected outcomes are Tests/Fixtures/recipes/s11-seed-expect.json.
         31 (colorGrade) decodes since S12 and lost the "-unavailable" suffix.
         s12-01 … s12-29 (S12): colorGrade v1, valid and rejected (ranges, key sets of the
         operation and of each range, types, every value at its default, order, graph gate, a
         later version); bytes and expected outcomes are Tests/Fixtures/recipes/s12-seed-expect.json.
         37 and 38 (postCropVignette, grain) decode since S15 and lost the "-unavailable" suffix;
         49 (reserved parameters unread) uses the camera look (S18), which is still reserved (it used defringe
         until S17d implemented it).
         s15-01 … s15-38 (S15): postCropVignette v1 and grain v1, valid and rejected (ranges, key
         sets, the three declared styles, the UInt32 seed, order, graph gate, later versions);
         bytes and expected outcomes are Tests/Fixtures/recipes/s15-seed-expect.json.
         34 (perspective, S16b) and 35 (crop, S16) decode and lost the "-unavailable" suffix (S16/S16b named them "-available";
         the merged generator uses S10's naming).
         s16-01…s16-33 (S16, `crop` v1): valid crops and every rejection the decoder must make
         (ranges, exact millionths and hundredths, the aspect forms, the key set, the graph gate,
         the order, a later version). Bytes and outcomes: Tests/Fixtures/recipes/s16-seed-expect.json.
         s19d1-01-rendered (S19d-1): a rendered source's provider configuration (dispatched as 05-rendered).
         23 and 24 (lensProfile, lensManual) decode since S17b and lost the "-unavailable" suffix (the G3
         lensProfile sample is now a valid v1 encoding); s08-20 and s13-35 now carry cameraLook (S18) as their
         still-unavailable kind instead of lensProfile.
         s17b-01…s17b-51 (S17b, `lensProfile` v1 and `lensManual` v1): valid profiles (Lensfun ptlens/pa, an
         imported LCP chosen by hand on another mount, a rule, enabled without a profile, the Manual tab, both
         with crop and perspective) and every rejection the decoder must make (every default, resolved without
         a profile, rule mode and rule ID disagreeing, a hand-chosen lens without a profile, unsorted, duplicate
         or unknown flags, orientation 0 and 9, LCP and Lensfun models mixed, ptlens a+b+c = 1, a number that
         overflows binary64, NaN, wrong term counts, amounts out of range or not integers, Manual values out of
         range or all default, missing and extra keys, a bad calibration, control characters, a 257-byte key,
         an unknown source, the graph gate, the order, a duplicate, a later version). Bytes and outcomes:
         Tests/Fixtures/recipes/s17b-seed-expect.json.
         33 (caAuto) decodes since S17c and lost the "-unavailable" suffix (its G3 sample was already a valid
         v1 estimate). s17c-01…s17c-26 (S17c, `caAuto` v1): pending, estimated, off with an estimate,
         skipped and rejected results, with the lens operations and perspective, the storage bound; and
         every rejection (off with nothing stored, an unknown status, missing or extra keys, numbers on a
         skipped result, a coefficient over the bound or a string, NaN, an overflow, a non-boolean switch,
         a resolved array, the graph gate, a duplicate, the order against perspective and lensManual, a
         later version, a reserved kind after it). Bytes and outcomes: Tests/Fixtures/recipes/s17c-seed-expect.json.
         ADR-131 (`caAuto` v2): s17c-25 is now caAuto-version-3-unsupported (version 2 decodes; the file was renamed);
         s17c-27…s17c-41 are v2: pending, estimated with translations, off with an estimate, skipped, the ±4 px
         translation storage bound, with the lens operations and perspective; and every rejection (a v2 estimate
         without its translations or missing one, a v1 estimate with translations, a translation over the bound, a
         string or NaN, a skipped result with a translation, off with nothing stored, an extra key).
         36 (defringe) decodes since S17d and lost the "-unavailable" suffix (its G3 sample is a valid v1
         encoding). The seeds that carried defringe as their still-unavailable kind now carry dehaze and were
         renamed: s11-41 and s12-29 (…-with-reserved-dehaze), s13-36 (reserved-then-sharpen), s14-24
         (reserved-then-band), s15-37 (effects-with-reserved-dehaze), s17c-26 (reserved-dehaze-then-caAuto).
         s17d-01…s17d-30 (S17d, `defringe` v1): amounts and hue windows (the range ends, equal endpoints, a
         window without an amount, after crop and before the effects) and every rejection (every default, an
         amount or hue endpoint out of range, negative, a fraction, a string, a boolean or null, a window with
         its low end above its high end, a missing or extra key, params that are no object, NaN, an overflow,
         the graph gate, a duplicate, the order against crop and the post-crop vignette, a later version, a
         reserved kind before it). Bytes and outcomes: Tests/Fixtures/recipes/s17d-seed-expect.json.
         adr140-01…adr140-12 (ADR-140, `postCropVignette` and `toneCurve` version 2, the same parameters as
         version 1): version 2 parses (the codec refuses it while ToneProcessV3 is off), version 3 is
         unsupported, and the rejections of version 1 hold at version 2. Bytes and outcomes (shipped and with the
         switch on): Tests/Fixtures/recipes/adr140-seed-expect.json. s11-40 and s15-23 ("later version") now carry
         version 3, since version 2 is declared.
         adr144-01…adr144-16 (ADR-144, `presence` and `basicTone` version 2 and `grain` version 5, the same
         parameters as their earlier versions): they parse in every state (the codec refuses them while
         ProcessBump2 is off), presence 3, basicTone 3 and grain 6 are unsupported, and the rejections of the
         earlier versions hold. Bytes and outcomes (shipped and with the switch on):
         Tests/Fixtures/recipes/adr144-seed-expect.json. 46 (G3) and s10-15 ("later version") now carry presence
         version 3, since version 2 is declared.
jpeg/   S19d-1: JPEGColorTagScanner inputs (the synthetic JPEG fixtures of Tests/Fixtures/rendered).
tiff-dng/ B1-E (ADR-093.2): TIFFDNGProbe inputs, small classic TIFF headers with DNGVersion present or not, both
         byte orders, IFD0 after a gap, and a BigTIFF header (Tests/Fuzz/make_seeds.py).
Regenerate with: python3 Tests/Fixtures/recipes/make_recipe_fixtures.py && python3 Tests/Fuzz/make_seeds.py
pealpha/ PEALPHA v1 hostile and valid seeds crafted by the Q07.R15 lab's src/craft_hostile.py
         (synthetic, no private pixels; expect.json lists each file's expected outcome).
         Their manifests were completed (all nine required keys; ruling 2026-10-01) by
         Tests/Fuzz/rewrite_lab_pealpha_seeds.py so each seed reaches the rule it targets.
backup-manifest/ S05b: backup-manifest.json v1 seeds (valid, an empty pre-migration set, pretty
         unsorted keys, a Unicode catalog name; a duplicate key, a newer version and inconsistent
         counts), with expect.json. Regenerate with:
         python3 Tests/Fixtures/backup/make_backup_fixtures.py --seeds
lensfun/ S17a: Lensfun-format database files (a minimal file, a small database with mounts, cameras,
         a zoom, a prime, a fisheye and other-mount lenses, and one exercising the less common
         documented elements). Project-made; every number is invented, not calibration data, and
         nothing is copied from the Lensfun database.
lcp/     S17a: Adobe LCP-format lens profiles in the three documented serializations plus the
         packet form with creator extras. Project-made; every number is invented. A real Adobe
         LCP is never committed (ADR-031 item 5; Scripts/verify-dependencies.sh checks the marker).
lens-manifest/ S17a: a small lens-profile manifest (schema 1) with one of every entry kind.
         The three folders are also unit-test fixtures (their invented numbers are the tests'
         expected values). Regenerate with: python3 Tests/Fuzz/make_lens_seeds.py
lens-rules/ S17b: LensRules.json format 1 seeds (empty, the Viltrox-style "no lens data" rule, an
         exact-model rule with nulls and Unicode, pretty unsorted; a newer format, a duplicate ID, an
         unknown key, a scale out of range, a duplicate key, an unknown source, a missing lens model, a
         blank camera make, a bad ID, a zero focal length), with expect.json.
lens-index/ S17b: LensProfiles/index.json format 1 seeds (empty, two entries with a null camera
         model, pretty Unicode; a newer format, a duplicate hash, a path as the file name, an
         uppercase hash, zero sub-profiles, an unknown key, a duplicate key, a negative date), with
         expect.json. Invented names and hashes (one is the SHA-256 of the synthetic
         Tests/Fixtures/lens/lcp/synthetic-other-mount-75mm.lcp). Both folders are hand-made with a
         one-off script; the parsers' tests check every expect.json outcome.
isobmff/ S21a: synthetic HEIF/AVIF files (ftyp, a meta box with pitm/iinf/iprp, a filler mdat; no
         coded image, no photo) for the bounded reader of the export output check, valid (8- and
         10-bit AVIF and HEIC, ICC and nclx color, tiled and single items, rotation, mirror) and
         hostile (truncated, sizes past the file, a zero-size box, a stray association, a bad av1C),
         with expect.json written by the independent Python reader. Regenerate with:
         python3 Tests/Fuzz/make_isobmff_seeds.py
raster-header/ S21c: the watermark image fixtures (Tests/Fixtures/watermark/images and hostile:
         synthetic PNGs and JPEG headers, decompression-bomb headers, damaged files), copied for
         the PNG/JPEG header reader. watermark-file/ S21c: watermark files (valid text and image,
         a newer schema, an unknown key, a wrong type, pretty-printed, a duplicate key).
         Regenerate with: python3 Tests/Fuzz/make_watermark_seeds.py
export-preset/ S21d: export preset files, schema 1 (valid ones in the app's canonical shape, a
         Unicode name, a version-1 template; and a newer schema, JPEG XL effort 9, AVIF lossless, an
         unknown token, a folder on a "same folder" destination, which the decoder or validate()
         refuses). Bookmarks are synthetic bytes, never a path.
filename-template/ S21d: one version byte (1 or 2), then template text (valid and refused).
         Regenerate both with: python3 Tests/Fuzz/make_export_preset_seeds.py
library-rule/ S19a: Library filter-rule format version 1 seeds (every evaluated field, the filter
         bar's canonical shape, nesting to depth 4, Unicode text, pretty unsorted input; a newer
         version, reserved names, an unknown operator, a duplicate key, out-of-range values, a
         control character, depth 5 and 65 rules; S19a review: 17-18 canonical equivalence; S19c (19-25, renumbered): the keyword field's operators, an
         uppercase ID, an operator it does not have, the still-reserved collection field, the text
         scopes title/caption/keywords), with expect.json. Regenerate with:
         python3 Tests/Fuzz/make_seeds.py
descriptive/ S19c: descriptive set and template bodies, patches, keyword changes and synonym lists
         (valid, pretty unsorted, Unicode, a caption line break; a newer version, an unknown field,
         duplicates, a line break outside the caption, over-bound lists, an empty patch, a keyword
         that is its own parent). expect.json maps each file to <format>:<outcome>. Regenerate with:
         python3 Tests/Fuzz/make_seeds.py
xmp/     S22a: XMP packets for the strict reader and the Camera Raw classifier (synthetic develop-preset
         test vectors with invented values and no creative intent, plus hostile packets: a DTD, a
         truncated file, conflicting duplicates, a bad curve, a non-XMP root), with expect.json.
preset-library/ S22a: library.json v1 seeds of the develop preset library (valid, versions with a
         tombstone and non-ASCII names, pretty-printed; a duplicate source, a newer version, an unknown
         key, a missing current version, a sequence behind its presets, a duplicate key), with expect.json.
         Both are regenerated with: python3 Tests/Fixtures/xmp/make_xmp_fixtures.py
xmp-sidecar/ S22b: synthetic photo sidecars (23 vectors: As Shot, Custom WB, sparse fields, rating -1, the three
         label sets and unmatched text, RawFileName mismatch, AlreadyApplied, a preset next to a photo,
         PV 11.0 and 5.7, a DTD, UTF-16, local corrections, lens settings, an invalid value, keywords,
         orientation, truncated, element form), with expect.json. They are also the committed
         sidecar fixtures (Tests/Fixtures/xmp/sidecars/, MANIFEST.json). Regenerate with:
         python3 Tests/Fixtures/xmp/make_sidecar_fixtures.py
native-preset/ S22c: native preset documents (the stored form of presets made in TruongRoom; invented
         UUIDs and values): Exposure only, a sequence, an unknown future path; a newer format, a foreign
         namespace, a duplicate setting, an rdf:Bag, a lowercase UUID, no settings, an x:xmptk), with
         expect.json. Regenerate with: python3 Tests/Fixtures/fuzz-seeds/native-preset/make_native_seeds.py
lua/     S23a: 50 Lua-table seeds for LuaTableParser (20 valid documents shaped like Lightroom develop
         settings, smart-collection rules and image properties; 30 rejections, one per rejected
         form or limit), with expect.json (ok / malformed / limitExceeded / unsupported). Field
         names are public Camera Raw setting names; every value is generated.
lrblob/  S23a: LightroomBlob seeds (a 4-byte big-endian decoded length, then one zlib stream, then
         the Lua parser): valid, declared length too small/large/zero/over the cap, truncated,
         missing trailer, trailing bytes, bad Adler-32, bad header, unframed text and an inflation
         bomb, with expect.json (… / integrity).
         Regenerate both with: python3 Tests/Fuzz/make_lua_seeds.py (also writes Tests/Fuzz/lua.dict)
lrmedia/ S23c: Lightroom side files. jpeg/ holds preview pyramid-level files for
         LightroomPreviewFile.validate, and dng/ holds Smart Preview containers for
         SmartPreviewDNG.validate (maximumLongEdge 2560). The valid baseline/restart/fill-byte JPEGs and
         the strip/tiled/big-endian/SubIFD/CFA DNGs are made by
         Tests/Fixtures/lrcat/lightroom_media.py. Each hostile file changes one thing in a valid one.
         expect.json maps each seed to valid / malformed / limitExceeded / unsupported (prefixes v/m/l/u).
         Regenerate with: python3 -B Tests/Fuzz/make_lightroom_media_seeds.py (--check compares)

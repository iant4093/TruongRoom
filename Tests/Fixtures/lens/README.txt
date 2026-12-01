S17b lens-correction fixtures (lensProfile v1, lensManual v1)
==============================================================

Provenance and licence
- Everything in this folder is project-made and MIT licensed (see LICENSE at the repository root).
- All numbers (Lensfun-style terms, Adobe-camera-model terms, LCP sub-profiles) are invented,
  hand-picked synthetic values. None is copied from the Lensfun database (CC BY-SA 3.0) or from any
  Adobe or third-party lens profile, and none is calibration data.
- The Lensfun-database-derived checks (the S17 brief's C-1 vectors for the Sigma 17-40mm and the
  Canon RF100-400mm) are computed at run time by Tests/IndependentVerifier/s17_oracle.py selftest
  from the pinned database; no database-derived number is stored here.
- lcp/*.lcp are project-made synthetic test profiles, not Adobe profiles (each file says so in its
  header comment). Names such as "Viltrox 75mm F1.2 XF" and "Canon EOS R7" are used only as matching
  identities for tests; the numbers are not those lenses' properties. Never place a real Adobe LCP
  in this folder (ADR-031.5).

Files (all generated, deterministic; regenerate with
  python3 Tests/Fixtures/lens/make_lens_fixtures.py
and check with
  python3 Tests/IndependentVerifier/s17b_selfcheck.py)
- lens-fixtures.json   the independent oracle's expected values:
    cases[]       id, width/height (S frame), orientation, profile (lensProfile params, with
                  resolved.orientation), manual (lensManual params or null), crop (S16 crop params or
                  null), outputSize, opaque, points[] {p (output point), red/green/blue (S-frame source
                  positions after steps 1-5), gainAtGreen (profile gain^scale x manual gain at the
                  green position), alpha}
    roundTrip[]   {case, source, output}: output = forward(source) to <= 0.05 px (overlays)
    raster[]      24 x 16 (or 16 x 24) sources value(x, y, c) = ((7x + 3y + 11c) mod 17) / 16, linear,
                  through the whole node (vignetting gain at source pixel centers, then per-channel
                  Catmull-Rom); pixels[] = [r, g, b, alpha] row-major, unpremultiplied, before the
                  compose over white
    gainMaps[]    {case, grid[] {p, profile, manual, total}} on a 9 x 7 grid of source pixel centers
                  (corners included)
  Values are rounded to 1e-9.
- lcp/                 synthetic-other-mount-75mm.lcp (Fujifilm X-T3, prime 75 mm, 7 apertures x 2
                       distances, geometry + chromatic + vignette, element form in an xpacket),
                       synthetic-attributes.lcp (the same data in attribute form),
                       synthetic-native-zoom.lcp (Canon EOS R7, 24/35/50/70 mm x f/2.8, 4, 8 x 2
                       distances, tangential terms, no chromatic models),
                       corrupt-truncated.lcp, corrupt-no-profiles.lcp (must be rejected).
- lcp-expected.json    s17_oracle lcp-resolve results for those files at several shots, including
                       clamped (outside calibrated range) ones. Normative: resolved (1e-12) and
                       profile.calibCrop / calibAspect, and rejection vs acceptance. key, name,
                       sourceVersion, mountRelation and the error reason strings are illustrative.

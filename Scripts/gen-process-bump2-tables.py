#!/usr/bin/env python3
"""Generates PhotoImaging's ADR-144 process-bump-2 tables from ONE table, Tests/Fixtures/adr144/tables.json
(frozen lab outputs promoted under ADR-144: the VP-b positive-branch constants of presence v2, the T10 Whites/Blacks
tables of basicTone v2 and the G12 parameters of grain v5), so no frozen number is typed twice in product code.

  Scripts/gen-process-bump2-tables.py                 writes the committed
                                                      Packages/PhotoCore/Sources/PhotoImaging/Operators/ProcessBump2Tables.generated.swift
  Scripts/gen-process-bump2-tables.py --check         exits 1 when that file is not exactly what the generator writes
  Scripts/gen-process-bump2-tables.py --out <file>    writes another file (tests)
  Scripts/gen-process-bump2-tables.py --tables <file> reads another table (tests)

A pure text transform: every number is copied character for character from the JSON text (no float
round trip). Standard library only, so /usr/bin/python3 runs it; no network, no lab files. Reruns are
byte-identical (no timestamps; the header carries the sha256 of the table it was generated from).
"""
import argparse
import hashlib
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLES = os.path.join(ROOT, 'Tests', 'Fixtures', 'adr144', 'tables.json')
SWIFT = os.path.join(ROOT, 'Packages', 'PhotoCore', 'Sources', 'PhotoImaging', 'Operators', 'ProcessBump2Tables.generated.swift')
PER_LINE = 6

VIB_PORTED = ['gp', 'v_V0p', 'v_ep', 'v_dp', 'v_mup', 'hn0', 'hn1', 'hn2', 'hn3', 'hn4', 'hn5', 'v_hs', 'v_wb']
VIB_NOT_PORTED = ['v_V0m', 'v_em', 'v_dm', 'v_mum', 's_k1', 's_k2']
G12_KEYS = {'sig', 'c_r', 'theta_pow', 'form', 'h', 'k', 'ms', 'mr', 'k_a', 'eta_a', 'gamma', 'perchannel', 'v_k_tab2', 'mx',
            'blur', 'beta', 'v_s', 'mA', 's_SR', 'dbeta0', 'dbeta18'}


class Num(str):
    """A JSON number kept as its source text."""


def load(path):
    with open(path, 'rb') as fh:
        raw = fh.read()
    return json.loads(raw.decode('utf-8'), parse_float=Num, parse_int=Num), hashlib.sha256(raw).hexdigest()


def num(x, what):
    if not isinstance(x, Num):
        sys.exit('ERROR: %s is not a number: %r' % (what, x))
    return str(x)


def integer(x, what):
    s = num(x, what)
    if not s.lstrip('-').isdigit():
        sys.exit('ERROR: %s is not an integer: %s' % (what, s))
    return s


def arr(values, what, indent):
    vals = [num(v, what) for v in values]
    pad = ' ' * indent
    lines = [', '.join(vals[i:i + PER_LINE]) for i in range(0, len(vals), PER_LINE)]
    return '[\n' + ',\n'.join(pad + '    ' + ln for ln in lines) + ',\n' + pad + ']'


def arr2(rows, what, indent):
    pad = ' ' * indent
    return '[\n' + ''.join(pad + '    ' + arr(r, what, indent + 4) + ',\n' for r in rows) + pad + ']'


def scalar(name, x, what, kind='Double'):
    v = integer(x, what) if kind in ('Int', 'UInt64') else num(x, what)
    return '        public static let %s: %s = %s\n' % (name, kind, v)


def string(name, s):
    if not isinstance(s, str) or isinstance(s, Num):
        sys.exit('ERROR: %s is not a string' % name)
    return '        public static let %s: String = %s\n' % (name, json.dumps(s))


def array(name, values, what):
    return '        public static let %s: [Double] = %s\n' % (name, arr(values, what, 8))


def matrix(name, rows, what):
    if len(rows) != 3 or any(len(r) != 3 for r in rows):
        sys.exit('ERROR: %s is not 3x3' % what)
    return '        public static let %s: [[Double]] = %s\n' % (name, arr2(rows, what, 8))


def law(o, prefix, t, what):
    if len(t['knots']) != len(t['vals']):
        sys.exit('ERROR: %s knots/vals lengths differ' % what)
    o.append(array(prefix + 'Knots', t['knots'], what + '.knots'))
    o.append(array(prefix + 'Values', t['vals'], what + '.vals'))


def law2(o, prefix, t, what):
    if len(t['vals']) != len(t['x']) or any(len(r) != len(t['y']) for r in t['vals']):
        sys.exit('ERROR: %s table shape differs from its axes' % what)
    o.append(array(prefix + 'X', t['x'], what + '.x'))
    o.append(array(prefix + 'Y', t['y'], what + '.y'))
    o.append('        public static let %sValues: [[Double]] = %s\n' % (prefix, arr2(t['vals'], what + '.vals', 8)))


def generate(tables_path):
    t, sha = load(tables_path)
    if t.get('schema') != 'adr144-tables/1':
        sys.exit('ERROR: unexpected schema %r' % t.get('schema'))
    vb, wb, gr = t['vibrance'], t['whitesBlacks'], t['grain']

    # ---- checks (the generator refuses a table that does not describe the frozen operators)
    if vb['paramOrder'] != VIB_PORTED or sorted(vb['params']) != sorted(VIB_PORTED):
        sys.exit('ERROR: vibrance must carry exactly the 13 VP-b positive constants')
    if vb['notPorted'] != VIB_NOT_PORTED or any(n in vb['params'] for n in VIB_NOT_PORTED):
        sys.exit('ERROR: the negative-branch / SA parameters must not be carried')
    if len(vb['luminanceWeights']) != 3:
        sys.exit('ERROR: luminanceWeights')
    bins = wb['bins']
    count = int(integer(bins['count'], 'bins.count'))
    if len(wb['cen']) != count:
        sys.exit('ERROR: cen length differs from bins.count')
    tabs = {}
    for ctrl in ('Whites2012', 'Blacks2012'):
        tab = wb['tables'][ctrl]
        knots = [integer(k, ctrl + '.knots') for k in tab['knots']]
        if sorted(tab['m'], key=int) != knots or sorted(knots, key=int) != knots:
            sys.exit('ERROR: %s m keys must equal its ascending knots' % ctrl)
        rows = [tab['m'][k] for k in knots]
        if any(len(r) != count for r in rows):
            sys.exit('ERROR: %s m rows must have %d entries' % (ctrl, count))
        tabs[ctrl] = (tab['knots'], rows, tab['anchor'])
    if set(wb['colour']) != {'Whites2012+1', 'Whites2012-1', 'Blacks2012-1', 'Blacks2012+1'}:
        sys.exit('ERROR: colour model keys')
    p = gr['params']
    if set(p) != G12_KEYS:
        sys.exit('ERROR: G12 keys changed: %s' % sorted(set(p) ^ G12_KEYS))
    if p['form'] != 'bp' or p['perchannel'] is not True:
        sys.exit('ERROR: grain v5 is the per-channel band-pass form')
    cc = gr['codeConstants']

    src = ''.join('//   %s  %s\n' % (v, k) for k, v in sorted(t['frozenSources'].items()))
    o = []
    o.append('// Generated by Scripts/gen-process-bump2-tables.py from Tests/Fixtures/adr144/tables.json\n'
             '// (sha256 %s). Do not edit: change the table, then run\n'
             '// `Scripts/gen-process-bump2-tables.py`; `--check` exits 1 when this file is stale. The table promotes\n'
             '// frozen lab OUTPUTS (constants and tables fitted to Lightroom renders; no pixels, no lab code) under\n'
             '// ADR-144. Frozen lab sources (sha256, lab-relative):\n' % sha + src + '\n')
    o.append('/// ADR-144 process bump 2: the frozen constants of presence v2 (VP-b positive branch), basicTone v2\n'
             '/// (T10 Whites/Blacks, one generic table pair) and grain v5 (G12), exactly as the table writes them.\n'
             '/// The operators derive everything else (knot interpolation, plan laws, taps) in Float64.\n'
             'public enum ProcessBump2Tables {\n')

    # ---- Vibrance
    v = vb['params']
    o.append('    /// presence v2, Vibrance > 0: frozen VP-b positive branch in linear ProPhoto (frozen_vib7.json).\n'
             '    /// x\' = (v/100)^gp; Vt = vV0p (1 - s)^vEp B(h) G(h); B(h) = 1 - vDp (1 - S(dist/vWb)), dist = circular\n'
             '    /// |h - vHs|; G(h) periodic linear over hueGains at hueNodeDegrees; s2 = 1 - (1 - s)^exp(x\' Vt);\n'
             '    /// out = out (Y0/max(Y1, yFloor))^vMup when Y1 > yThreshold. The negative-branch and lab Saturation\n'
             '    /// parameters (v_V0m, v_em, v_dm, v_mum, s_k1, s_k2) are deliberately not carried (ADR-144 1(a)).\n'
             '    public enum Vibrance {\n')
    o.append(scalar('gp', v['gp'], 'gp'))
    o.append(scalar('vV0p', v['v_V0p'], 'v_V0p'))
    o.append('        /// Exactly 0 in the frozen fit ((1 - s)^0 = 1, also at s = 1); kept so a refit is caught.\n')
    o.append(scalar('vEp', v['v_ep'], 'v_ep'))
    o.append(scalar('vDp', v['v_dp'], 'v_dp'))
    o.append(scalar('vMup', v['v_mup'], 'v_mup'))
    o.append('        /// Hue gains hn0...hn5 at HSV hue 0, 60, ..., 300 degrees.\n')
    o.append(array('hueGains', [v['hn%d' % i] for i in range(6)], 'hn'))
    o.append(array('hueNodeDegrees', vb['hueNodeDegrees'], 'hueNodeDegrees'))
    o.append('        /// Skin bump centre and half-width (degrees).\n')
    o.append(scalar('vHs', v['v_hs'], 'v_hs'))
    o.append(scalar('vWb', v['v_wb'], 'v_wb'))
    o.append('        /// ProPhoto luminance weights YW (lab digits of ROMM_TO_XYZ row 1; not CurveV2Domain.proPhotoLuminance).\n')
    o.append(array('luminanceWeights', vb['luminanceWeights'], 'luminanceWeights'))
    o.append(scalar('yThreshold', vb['yThreshold'], 'yThreshold'))
    o.append(scalar('yFloor', vb['yFloor'], 'yFloor'))
    o.append('    }\n\n')

    # ---- Whites / Blacks
    o.append('    /// basicTone v2: T10 Whites then Blacks in linear ProPhoto (selected10wb.json, arm %s).\n'
             '    /// binCentres[i] = binLow + (i + 0.5) binWidth; m rows are absolute m(u) per knot (no 0 row: s = 0 is the\n'
             '    /// identity CEN); offsets = m - binCentres; F(v) = 2^(log2 v + interp(log2 v - a, binCentres, offsets)), constant\n'
             '    /// end extension. Y = matrixProPhotoToXYZD50 row 1 . x in Float32.\n'
             '    public enum WhitesBlacks {\n' % wb['lab']['selectedArm'])
    o.append(scalar('binLow', bins['lo'], 'bins.lo'))
    o.append(scalar('binHigh', bins['hi'], 'bins.hi'))
    o.append(scalar('binWidth', bins['bw'], 'bins.bw'))
    o.append(scalar('binCount', bins['count'], 'bins.count', 'Int'))
    o.append(array('binCentres', wb['cen'], 'cen'))
    for ctrl, nm in (('Whites2012', 'whites'), ('Blacks2012', 'blacks')):
        knots, rows, anchor = tabs[ctrl]
        o.append('        /// %s: anchor %s; knots ascending; %sM[j] belongs to %sKnots[j].\n' % (ctrl, json.dumps(anchor), nm, nm))
        o.append(string(nm + 'Anchor', anchor))
        o.append(array(nm + 'Knots', knots, ctrl + '.knots'))
        o.append('        public static let %sM: [[Double]] = %s\n' % (nm, arr2(rows, ctrl + '.m', 8)))
    o.append('        /// Colour model by control and sign of the slider.\n')
    o.append(string('whitesPositiveModel', wb['colour']['Whites2012+1']))
    o.append(string('whitesNegativeModel', wb['colour']['Whites2012-1']))
    o.append(string('blacksPositiveModel', wb['colour']['Blacks2012+1']))
    o.append(string('blacksNegativeModel', wb['colour']['Blacks2012-1']))
    o.append('        /// M_P: linear ProPhoto -> XYZ D50, the Lightroom ICC colorants of PORT-10WB-golden.json (rows).\n')
    o.append(matrix('matrixProPhotoToXYZD50', wb['matrixProPhotoToXYZD50'], 'M_P'))
    o.append('        /// Linear Rec.2020 (D65) -> XYZ D50 (Bradford), the lab\'s c7lib.M2020_XYZ50 (rows).\n')
    o.append(matrix('rec2020ToXYZD50', wb['rec2020ToXYZD50'], 'M2020_XYZ50'))
    o.append('        /// F-ID floor of the Y-ratio models (2^-12), anchor log floor (2^-16), division guard.\n')
    o.append(scalar('fIdFloor', wb['fIdFloor'], 'fIdFloor'))
    o.append(scalar('anchorFloor', wb['anchorFloor'], 'anchorFloor'))
    o.append(scalar('epsilon', wb['epsilon'], 'epsilon'))
    o.append('    }\n\n')

    # ---- Grain
    o.append('    /// grain v5 = G12 (frozen-8/G12.json; grain_u.py per-channel band-pass path). Laws: piecewise-linear with\n'
             '    /// clamped ends (numpy.interp); 2-D tables: rows are X knots, columns Y knots (interp along X per column, then Y).\n'
             '    public enum Grain {\n')
    o.append('        /// Lattice: octave k at pixel (x, y) = Float(numpy default_rng([seed, k, y + rowOffset]).uniform(-1, 1)[x + latticeMargin]).\n')
    o.append(scalar('seed', cc['seed'], 'seed', 'UInt64'))
    o.append(scalar('latticeMargin', cc['latticeMargin'], 'latticeMargin', 'Int'))
    o.append(scalar('rowOffset', cc['rowOffset'], 'rowOffset', 'Int'))
    o.append(scalar('fieldClip', cc['fieldClip'], 'fieldClip'))
    o.append(scalar('kneeFloor', cc['kneeFloor'], 'kneeFloor'))
    o.append('        /// sigma0 = sigma(Size) (x sSR(Size, Roughness) when Size > 30); sigma1 = cR sigma0.\n')
    law(o, 'sigma', p['sig'], 'sig')
    o.append(scalar('cR', p['c_r'], 'c_r'))
    o.append('        /// theta = pi/2 (Roughness/100)^thetaPower; mix = (cos theta, sin theta).\n')
    o.append(scalar('thetaPower', p['theta_pow'], 'theta_pow'))
    o.append('        /// Band-pass ratio k(Size): octave 0 = G(sigma0) - G(k sigma0).\n')
    law(o, 'k', p['k'], 'k')
    o.append('        /// a = kA (Amount/100)^etaA ms(Size) mr(Roughness) (0 when Amount <= 0).\n')
    o.append(scalar('kA', p['k_a'], 'k_a'))
    o.append(scalar('etaA', p['eta_a'], 'eta_a'))
    law(o, 'ms', p['ms'], 'ms')
    law(o, 'mr', p['mr'], 'mr')
    o.append(scalar('gamma', p['gamma'], 'gamma'))
    o.append('        /// Knee V_k over (Amount, Roughness).\n')
    law2(o, 'knee', p['v_k_tab2'], 'v_k_tab2')
    o.append('        /// Amplitude cross term over (Size, Roughness), applied when Size > 30 and a > 0.\n')
    law2(o, 'mx', p['mx'], 'mx')
    o.append('        /// Size/Roughness spectral term on sigma0 (Size > 30).\n')
    law2(o, 'sSR', p['s_SR'], 's_SR')
    o.append('        /// Deep-shadow boost beta(Amount), dBeta18 (w18 term), dBeta0 (Size/Roughness 0 term); V_s.\n')
    law(o, 'beta', p['beta'], 'beta')
    o.append(scalar('dBeta18', p['dbeta18'], 'dbeta18'))
    o.append(scalar('dBeta0', p['dbeta0'], 'dbeta0'))
    o.append(scalar('vS', p['v_s'], 'v_s'))
    o.append('        /// Amount multiplier (Amount > 30 and a > 0).\n')
    law(o, 'mA', p['mA'], 'mA')
    o.append('        /// Blur-mix (Size > 30, Amount > 0): w_b = clip(w(Size) wr(Roughness) (Amount/30)^blurEta, 0, 1); sigma_b(Size).\n')
    law(o, 'blurW', p['blur']['w'], 'blur.w')
    law(o, 'blurWR', p['blur']['wr'], 'blur.wr')
    o.append(scalar('blurEta', p['blur']['eta_b'], 'blur.eta_b'))
    law(o, 'blurSigma', p['blur']['sig'], 'blur.sig')
    o.append('        /// h(Size) is read by the plan and then overridden to 0 by the band-pass form (all zero in G12).\n')
    law(o, 'h', p['h'], 'h')
    o.append('    }\n')
    o.append('}\n')
    return ''.join(o)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--tables', default=TABLES)
    g = ap.add_mutually_exclusive_group()
    g.add_argument('--out')
    g.add_argument('--check', nargs='?', const=SWIFT, default=None)
    a = ap.parse_args()
    text = generate(a.tables)
    if a.check is not None:
        with open(a.check, encoding='utf-8') as fh:
            cur = fh.read()
        if cur != text:
            print('ERROR: %s is stale; run Scripts/gen-process-bump2-tables.py' % a.check, file=sys.stderr)
            return 1
        print('OK: %s matches %s' % (os.path.relpath(a.check, ROOT), os.path.relpath(a.tables, ROOT)))
        return 0
    out = a.out or SWIFT
    with open(out, 'w', encoding='utf-8') as fh:
        fh.write(text)
    print('wrote %s' % os.path.relpath(out, ROOT))
    return 0


if __name__ == '__main__':
    sys.exit(main())

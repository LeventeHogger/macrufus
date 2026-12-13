#!/usr/bin/env python3
"""Generate Sources/RufusCore/UIRulesFontMetricsData.swift: GDI text metrics of the Windows UI fonts Rufus uses.

The output holds METRICS ONLY (per-character advance widths in pixels, ascent/descent, base units). No glyph
outlines, no font data. The fonts themselves are never copied into the repository or the app bundle.

GDI at 96 DPI with a TrueType font measures text with the hinted advance widths of the 'hdmx' table at the
requested ppem (CreateFont(-MulDiv(pt, 96, 72)) asks for that em height) and takes ascent/descent from 'VDMX'.
GetTextExtentPoint32 does not apply kerning; characters missing from the face come from the linked fonts
(SystemLink of "Segoe UI": Tahoma first, then the East Asian UI fonts).

Usage: scripts/gen-win-font-metrics.py <dir with segoeui.ttf seguisym.ttf seguisb.ttf segoeuib.ttf> \
           /System/Library/Fonts/Supplemental > Sources/RufusCore/UIRulesFontMetricsData.swift
(the macOS supplemental fonts provide Tahoma, Tahoma Bold, Courier New and Microsoft Sans Serif).
The character set is every character of Resources/loc/rufus.loc, the MacRufus Swift sources and Latin-1.
"""
import os
import struct
import sys
import unicodedata

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


class TTF:
    def __init__(self, path):
        self.path = path
        d = self.d = open(path, 'rb').read()
        n = struct.unpack('>H', d[4:6])[0]
        self.t = {}
        for i in range(n):
            tag, _, off, _ = struct.unpack('>4sIII', d[12 + 16 * i:28 + 16 * i])
            self.t[tag.decode('latin-1')] = off
        self.upem = struct.unpack('>H', d[self.t['head'] + 18:self.t['head'] + 20])[0]
        self.cmap = self._cmap()

    def _cmap(self):
        d, c = self.d, self.t['cmap']
        m = {}
        for i in range(struct.unpack('>H', d[c + 2:c + 4])[0]):
            pid, eid, off = struct.unpack('>HHI', d[c + 4 + 8 * i:c + 12 + 8 * i])
            s = c + off
            fmt = struct.unpack('>H', d[s:s + 2])[0]
            if fmt == 12:
                for g in range(struct.unpack('>I', d[s + 12:s + 16])[0]):
                    a, b, st = struct.unpack('>III', d[s + 16 + 12 * g:s + 28 + 12 * g])
                    for cp in range(a, b + 1):
                        m.setdefault(cp, st + cp - a)
            elif fmt == 4 and pid in (0, 3):
                sc = struct.unpack('>H', d[s + 6:s + 8])[0] // 2
                ends = struct.unpack('>%dH' % sc, d[s + 14:s + 14 + 2 * sc])
                starts = struct.unpack('>%dH' % sc, d[s + 16 + 2 * sc:s + 16 + 4 * sc])
                deltas = struct.unpack('>%dh' % sc, d[s + 16 + 4 * sc:s + 16 + 6 * sc])
                ro = s + 16 + 6 * sc
                for k in range(sc):
                    r = struct.unpack('>H', d[ro + 2 * k:ro + 2 * k + 2])[0]
                    for cp in range(starts[k], ends[k] + 1):
                        if cp == 0xFFFF:
                            continue
                        if r == 0:
                            g = (cp + deltas[k]) & 0xFFFF
                        else:
                            a = ro + 2 * k + r + 2 * (cp - starts[k])
                            g = struct.unpack('>H', d[a:a + 2])[0]
                            if g:
                                g = (g + deltas[k]) & 0xFFFF
                        if g:
                            m.setdefault(cp, g)
        return m

    def hdmx(self, ppem):
        if 'hdmx' not in self.t:
            raise SystemExit('%s: no hdmx table' % self.path)
        d, o = self.d, self.t['hdmx']
        _, nrec, size = struct.unpack('>HhI', d[o:o + 8])
        for i in range(nrec):
            r = o + 8 + i * size
            if d[r] == ppem:
                return d[r + 2:r + size]
        raise SystemExit('%s: no hdmx record for ppem %d' % (self.path, ppem))

    def vdmx(self, ppem):
        if 'VDMX' not in self.t:
            raise SystemExit('%s: no VDMX table' % self.path)
        d, o = self.d, self.t['VDMX']
        _, _, nratios = struct.unpack('>HHH', d[o:o + 6])
        offs = struct.unpack('>%dH' % nratios, d[o + 6 + 4 * nratios:o + 6 + 6 * nratios])
        for i in range(nratios):
            g = o + offs[i]
            recs = struct.unpack('>H', d[g:g + 2])[0]
            for k in range(recs):
                yp, ymax, ymin = struct.unpack('>Hhh', d[g + 4 + 6 * k:g + 10 + 6 * k])
                if yp == ppem:
                    return ymax, -ymin
        raise SystemExit('%s: no VDMX record for ppem %d' % (self.path, ppem))


def charset():
    chars = set(chr(c) for c in range(0x20, 0x7F)) | set(chr(c) for c in range(0xA0, 0x100))
    chars |= set('…–—‘’“”•←→▲▼✔✖')
    srcs = [os.path.join(ROOT, 'Resources/loc/rufus.loc')]
    for d in ('Sources/MacRufus', 'Sources/RufusCore'):
        for f in sorted(os.listdir(os.path.join(ROOT, d))):
            if f.endswith('.swift') and not f.startswith('UIRulesFontMetricsData'):
                srcs.append(os.path.join(ROOT, d, f))
    for p in srcs:
        chars |= set(open(p, encoding='utf-8').read())
    return sorted(c for c in chars if ord(c) >= 0x20 and not 0xD800 <= ord(c) < 0xE000)


# Arabic contextual forms: base letter -> (isolated, final, initial, medial) presentation forms
def arabic_forms():
    forms = {}
    kinds = {'<isolated>': 0, '<final>': 1, '<initial>': 2, '<medial>': 3}
    for cp in range(0xFE70, 0xFEFD):
        dec = unicodedata.decomposition(chr(cp)).split()
        if len(dec) == 2 and dec[0] in kinds:
            forms.setdefault(int(dec[1], 16), [0, 0, 0, 0])[kinds[dec[0]]] = cp
    for cp in range(0xFB50, 0xFC00):   # Persian/Urdu letters (peh, tcheh, gaf, keheh, farsi yeh)
        dec = unicodedata.decomposition(chr(cp)).split()
        if len(dec) == 2 and dec[0] in kinds:
            forms.setdefault(int(dec[1], 16), [0, 0, 0, 0])[kinds[dec[0]]] = cp
    return forms


def win_metrics(face, ppem):
    """tmAscent/tmDescent: VDMX when it has the size, else the scaled OS/2 win metrics."""
    try:
        return face.vdmx(ppem)
    except SystemExit:
        o = face.t['OS/2']
        wa, wd = struct.unpack('>HH', face.d[o + 74:o + 78])
        return round(wa * ppem / face.upem), round(wd * ppem / face.upem)


def widths_or_scaled(face, ppem):
    try:
        return face.hdmx(ppem)
    except SystemExit:
        h = face.t['hhea']
        n = struct.unpack('>H', face.d[h + 34:h + 36])[0]
        m = face.t['hmtx']
        adv = [struct.unpack('>H', face.d[m + 4 * i:m + 4 * i + 2])[0] for i in range(n)]
        return [round(adv[min(g, n - 1)] * ppem / face.upem) for g in range(max(face.cmap.values()) + 1)]


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    sdir, supp = sys.argv[1], sys.argv[2]
    ui, sym, sb, uib = (TTF(os.path.join(sdir, n)) for n in ('segoeui.ttf', 'seguisym.ttf', 'seguisb.ttf', 'segoeuib.ttf'))
    tahoma, tahoma_bold, courier, mss = (TTF(os.path.join(supp, n)) for n in
                                         ('Tahoma.ttf', 'Tahoma Bold.ttf', 'Courier New.ttf', 'Microsoft Sans Serif.ttf'))
    chars = charset()
    forms = {b: f for b, f in arabic_forms().items() if chr(b) in chars}
    cps = sorted(set(ord(c) for c in chars) | {cp for f in forms.values() for cp in f if cp}
                 | set(range(0xFEF5, 0xFEFD)))
    ascii_cps = list(range(0x20, 0x7F))

    # role: (name, primary face, ppem, linked faces, characters)
    roles = [('segoeUI9', ui, 12, [tahoma], cps), ('segoeUISymbol9', sym, 12, [tahoma, ui], cps),
             ('segoeUISemibold14', sb, 19, [tahoma_bold], cps),
             ('courierNew9', courier, 12, [], ascii_cps),
             ('msSansSerif8', mss, 11, [tahoma, ui], cps), ('msSansSerif10', mss, 13, [tahoma, ui], cps)]
    out = []
    w = out.append
    w('// GENERATED by scripts/gen-win-font-metrics.py -- do not edit.')
    w('// METRICS ONLY: GDI advance widths (hdmx, 96 DPI) and VDMX ascent/descent of the Windows UI fonts, so that')
    w('// layout matches Rufus on Windows pixel for pixel. No font data or glyph outlines are included; the fonts')
    w('// themselves are not redistributed.')
    w('')
    w('enum UIRulesFontMetricsData {')
    w('    /// Arabic letters with contextual forms: base, isolated, final, initial, medial (0 = none), hex, ";" separated.')
    w('    static let arabicForms = "' + ';'.join('%X,%X,%X,%X,%X' % (b, *f) for b, f in sorted(forms.items())) + '"')
    w('    /// tmAscent/tmDescent per ppem 2...20 of Segoe UI and Segoe UI Bold (rich edit line heights): "ppem:a:d,..."')
    for name, face in (('segoeUIHeights', ui), ('segoeUIBoldHeights', uib), ('msSansSerifHeights', mss)):
        w('    static let %s = "%s"' % (name, ','.join('%d:%d:%d' % (p, *win_metrics(face, p)) for p in range(2, 21))))
    for name, face, ppem, links, charlist in roles:
        hd = widths_or_scaled(face, ppem)
        asc, desc = win_metrics(face, ppem)
        lhd = [(lf, widths_or_scaled(lf, ppem)) for lf in links]
        entries = []
        for cp in charlist:
            if cp in face.cmap:
                adv = hd[face.cmap[cp]]
            else:
                adv = None
                for lf, lh in lhd:
                    if cp in lf.cmap:
                        adv = lh[lf.cmap[cp]]
                        break
                if adv is None:
                    if unicodedata.east_asian_width(chr(cp)) in ('W', 'F'):
                        adv = ppem      # East Asian UI fonts: ideographs/kana/hangul are one em wide
                    else:
                        continue        # unknown: the runtime uses the .notdef width
            entries.append('%X:%X' % (cp, adv))
        abc = sum(hd[face.cmap[ord(c)]] for c in 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz')
        w('    /// %s at %d px: ascent, descent, .notdef advance, GetTextExtent("A..Za..z"), codepoint:advance (hex)'
          % (name, ppem))
        w('    static let %s = (ascent: %d, descent: %d, notdef: %d, alphabet: %d, ppem: %d,' % (name, asc, desc, hd[0], abc, ppem))
        w('        widths: "' + ','.join(entries) + '")')
    w('}')
    print('\n'.join(out))


main()

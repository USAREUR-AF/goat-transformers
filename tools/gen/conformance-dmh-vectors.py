#!/usr/bin/env python3
"""Write the vectors that pin `dmh` (spec/engine-spec.md, "Version 0.104:
degrees, minutes and a hemisphere letter in one text field") for the pack
packs/conformance-text-dmh/pack.def, and the load vectors of the directive.

Every expected value is worked out here from the rules the specification
states: the decode shape, the checksum (the digits before the letter, modulo
10), the value in doubles (minutes form `degrees + minutes / 60`, seconds form
`degrees + (60 * mm + seconds) / 3600`), and encode with `n = round(|x| * 60 *
p)` or `round(|x| * 3600 * p)`, products left to right in doubles and `round`
half away from zero (rule 2 of the 0.10 transforms). The record is read and
written by the steps of Version 0.10 ("Reading a record", "Locators",
"Writing a record"). Floats are written as ruling 3 of 0.1.1 states. Nothing
calls an engine; the pack is read by the small table KINDS below, which
restates its lines.

The script writes, and owns:
  packs/conformance-text-dmh/vectors/*.json
  packs/geojson/vectors/dmh-*.json       (vectors whose input is geojson;
                                          a vector lives with its input's pack)
  packs/conformance/load-vectors/text-dmh-*.json

It does not write packs/conformance-text-dmh/pack.def.

Usage: python3 -I tools/gen/conformance-dmh-vectors.py [--out DIR] [--check]
"""
import decimal
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import genio  # noqa: E402

PACK = "conformance-text-dmh"
LOAD_DIR = "packs/conformance/load-vectors"
SOURCE = ("constructed; derived by tools/gen/conformance-dmh-vectors.py from spec/engine-spec.md "
          "Versions 0.10 and 0.104 (Python standard library, no engine run)")


class DecodeError(Exception):
    pass


class EncodeError(Exception):
    pass


# ---------------------------------------------------------------- numbers

def round_half_away(v):
    """`round` of rule 2 of the 0.10 transforms: half away from zero, exact."""
    return int(decimal.Decimal(v).to_integral_value(rounding=decimal.ROUND_HALF_UP))


def fmt(x):
    """Ruling 3 of 0.1.1 (2f of 0.11): shortest round-trip digits, plain, -0 is 0."""
    if x == 0:
        return "0"
    if x == int(x) and abs(x) < 2 ** 63:
        return str(int(x))
    d = decimal.Decimal(repr(x))
    s = format(d, "f")
    if "." in s:
        s = s.rstrip("0").rstrip(".")
    return s


# ---------------------------------------------------------------- dmh

def params(spec):
    d, u, f, pn, c = spec.split(":")
    return int(d), u, int(f), pn, c


def checksum(digits):
    return sum(int(ch) for ch in digits) % 10


def dmh_decode(text, spec):
    """Decode of 0.104, steps 1 to 4, the range check, the checksum, the value."""
    d, _u, _f, pn, c = params(spec)
    m = re.fullmatch(r"([0-9]+)(?:\.([0-9]+))?([A-Z])([0-9]?)", text)
    if not m:
        # also: a lowercase letter, `.` without a digit, a letter missing,
        # more than one digit after the letter
        raise DecodeError("shape")
    whole, frac, letter, check = m.group(1), m.group(2), m.group(3), m.group(4)
    if letter not in pn:
        raise DecodeError("letter")
    if c == "sum" and check == "":
        raise DecodeError("checksum missing")
    if c == "none" and check != "":
        raise DecodeError("digit after the letter")
    if len(whole) == d + 2:
        form = "m"
    elif len(whole) == d + 4:
        form = "s"
    else:
        raise DecodeError("digit count")
    deg = int(whole[:d])
    mm = int(whole[d:d + 2])
    if mm >= 60:
        raise DecodeError("minutes")
    if form == "s" and int(whole[d + 2:d + 4]) >= 60:
        raise DecodeError("seconds")
    if check != "" and int(check) != checksum(whole + (frac or "")):
        raise DecodeError("checksum")
    if form == "m":
        minutes = float(whole[d:] + ("." + frac if frac else ""))
        v = float(deg) + minutes / 60.0          # degrees + minutes / 60
    else:
        seconds = float(whole[d + 2:] + ("." + frac if frac else ""))
        v = float(deg) + (float(60 * mm) + seconds) / 3600.0
    if letter == pn[1]:
        v = -v
    return v


def dmh_encode(x, spec):
    """Encode of 0.104."""
    d, u, f, pn, c = params(spec)
    if x != x or x in (float("inf"), float("-inf")):
        raise EncodeError("not finite")
    p = float(10 ** f)
    if u == "m":
        n = round_half_away(abs(x) * 60.0 * p)
        if n >= 2 ** 53:
            raise EncodeError("n")
        deg, rest = divmod(n, 60 * 10 ** f)
        body = "%02d" % (rest // 10 ** f)
        frac = rest % 10 ** f
    else:
        n = round_half_away(abs(x) * 3600.0 * p)
        if n >= 2 ** 53:
            raise EncodeError("n")
        deg, r = divmod(n, 3600 * 10 ** f)
        body = "%02d%02d" % (r // (60 * 10 ** f), (r % (60 * 10 ** f)) // 10 ** f)
        frac = r % 10 ** f
    if len(str(deg)) > d:
        raise EncodeError("degrees do not fit")
    text = ("%0*d" % (d, deg)) + body
    if f:
        text += "." + ("%0*d" % (f, frac))
    before = text
    text += pn[1] if (x < 0 and n > 0) else pn[0]
    if c in ("sum", "opt"):
        text += str(checksum(before.replace(".", "")))
    return text


# ---------------------------------------------------------------- the pack

# The lines of packs/conformance-text-dmh/pack.def, restated:
# (key, field, column or None, dmh parameters, optional)
KINDS = {
    "m": [("lat", 1, None, "2:m:0:NS:sum", False), ("lon", 2, None, "3:m:0:EW:sum", False)],
    "s": [("lat", 1, None, "2:s:2:NS:sum", False), ("lon", 2, None, "3:s:2:EW:sum", False)],
    "o": [("lat", 1, None, "2:m:3:NS:opt", False), ("lon", 2, None, "3:m:3:EW:opt", False)],
    "n": [("lat", 1, None, "2:s:0:NS:none", False), ("lon", 2, None, "3:s:0:EW:none", False),
          ("probe.a", 3, None, "1:m:1:PQ:none", True)],
    "c": [("lat", 1, (0, 12), "2:s:1:NS:sum", False), ("lon", 1, (12, 13), "3:s:1:EW:sum", False)],
}
KIND_ORDER = ["m", "s", "o", "n", "c"]


def decode_record(text):
    """0.10 "Reading a record" (no start, no checksum, delimiter `/`), the kind by
    `when 0 <K>`, then each field. Returns (kind, {key: value})."""
    fields = text.split("/")
    ent = {}
    if fields[0]:
        ent["probe.s1"] = fields[0]
    kind = next((k for k in KIND_ORDER if fields[0] == k.upper()), None)
    if kind is None:
        raise DecodeError("no-kind")
    failed = []
    for key, i, col, spec, _opt in KINDS[kind]:
        if i >= len(fields) or fields[i] == "":
            continue
        t = fields[i]
        if col:
            frm, ln = col
            if len(t) <= frm:
                continue
            t = t[frm:frm + ln].rstrip(" ")      # ruling 7 of 0.104: trailing spaces only
            if t == "":
                continue
        try:
            ent[key] = dmh_decode(t, spec)
        except DecodeError as e:
            failed.append(e)
    if failed:
        raise failed[0]
    return kind, ent


def encode_record(kind, ent):
    """0.10 "Writing a record" for one kind of this pack."""
    lines = KINDS[kind]
    top = max(i for _k, i, _c, _s, _o in lines)
    fields = [""] * (top + 1)
    fields[0] = kind.upper()                     # field probe.s1, and `when 0 <K>`
    cols = {}
    for key, i, col, spec, _opt in lines:
        if key not in ent:
            continue
        t = dmh_encode(ent[key], spec)
        if col:
            frm, ln = col
            if len(t) > ln:
                raise EncodeError("column")
            cols.setdefault(i, []).append((frm, t.ljust(ln)))   # step 2: spaces on the right
        else:
            fields[i] = t
    for i, parts in cols.items():
        end = max(frm + len(t) for frm, t in parts)
        buf = [" "] * end
        for frm, t in parts:
            buf[frm:frm + len(t)] = t
        fields[i] = "".join(buf)
    # step 5: trailing optional fields that are empty are removed
    while len(fields) > 1 and fields[-1] == "" and all(
            o for _k, i, _c, _s, o in lines if i == len(fields) - 1):
        fields.pop()
    return "/".join(fields)


def geojson_out(ent):
    if "lat" in ent and "lon" in ent:
        geom = '{"type":"Point","coordinates":[%s,%s]}' % (fmt(ent["lon"]), fmt(ent["lat"]))
    else:
        geom = "null"
    return '{"type":"Feature","geometry":%s,"properties":{}}' % geom


def geojson_in(lon_text, lat_text):
    return '{"type":"Feature","geometry":{"type":"Point","coordinates":[%s,%s]},"properties":{}}' % (
        lon_text, lat_text)


# ---------------------------------------------------------------- build

def build(sink):
    written = {}

    def put(rel, d):
        sink.write(rel, json.dumps(d, indent=2, ensure_ascii=False) + "\n")
        owner = rel.split("/")[1]
        written[owner] = written.get(owner, 0) + 1

    def clear(rel_dir, keep=lambda name: False):
        for old in sink.listdir(rel_dir):
            if old.endswith(".json") and not keep(old):
                sink.remove(rel_dir + "/" + old)

    clear("packs/%s/vectors" % PACK)
    clear("packs/geojson/vectors", keep=lambda n: not n.startswith("dmh-"))
    clear(LOAD_DIR, keep=lambda n: not n.startswith("text-dmh-"))
    num = {"t": 0, "g": 0}

    def model_of(kind, ent):
        m = {"@kind": kind}
        for k in ("probe.s1", "lat", "lon", "probe.a"):
            if k in ent:
                m[k] = ent[k] if k == "probe.s1" else fmt(ent[k])
        return m

    def text_vec(name, inp, to=PACK, error=None, reference="", expect_check=None):
        """A vector from this pack. The expected output is computed here by
        decode_record and encode_record (or geojson_out); `expect_check`, when
        given, is the value worked by hand in the reference, and must agree."""
        num["t"] += 1
        d = {"name": name, "from": PACK, "to": to, "input": inp}
        try:
            kind, ent = decode_record(inp)
            out = encode_record(kind, ent) if to == PACK else geojson_out(ent)
            got_error = None
        except DecodeError:
            got_error = "transform-decode"
        except EncodeError:
            got_error = "transform-encode"
        assert got_error == error, (name, got_error, error)
        if error:
            d["expect_error"] = error
        else:
            if expect_check is not None:
                assert out == expect_check, (name, out, expect_check)
            d["expect"] = out
            d["model"] = model_of(kind, ent)
        d["source"] = SOURCE
        d["reference"] = reference
        put("packs/%s/vectors/%02d-%s.json" % (PACK, num["t"], name), d)

    def geo_vec(name, lon_text, lat_text, kind, error=None, reference="", expect_check=None):
        num["g"] += 1
        inp = geojson_in(lon_text, lat_text)
        d = {"name": "dmh-%02d-%s" % (num["g"], name), "from": "geojson", "to": PACK, "input": inp,
             "context": {"probe.s1": kind.upper()}}
        ent = {"lat": float(lat_text), "lon": float(lon_text), "probe.s1": kind.upper()}
        try:
            out, got_error = encode_record(kind, ent), None
        except EncodeError:
            got_error = "transform-encode"
        assert got_error == error, (name, got_error, error)
        if error:
            d["expect_error"] = error
        else:
            if expect_check is not None:
                assert out == expect_check, (name, out, expect_check)
            d["expect"] = out
        d["source"] = SOURCE
        d["reference"] = reference
        put("packs/geojson/vectors/dmh-%02d-%s.json" % (num["g"], name), d)

    R = "spec/engine-spec.md Version 0.104 (dmh): "

    # ---- round trips of each kind (ruling 8)
    text_vec("m-round-trip", "M/4807N9/01131E6", expect_check="M/4807N9/01131E6",
             reference=R + "minutes form; lat 48 + 7/60, lon 11 + 31/60; checksums 4+8+0+7 = 19 -> 9, "
             "0+1+1+3+1 = 6; encode n = round(|x|*60*1) = 2887 and 691; ruling 8.")
    text_vec("s-round-trip", "S/480712.34N9/0113045.50E9", expect_check="S/480712.34N9/0113045.50E9",
             reference=R + "seconds form; lat 48 + (60*7 + 12.34)/3600, checksum 29 -> 9 (ruling 2); lon "
             "11 + (60*30 + 45.5)/3600, checksum 0+1+1+3+0+4+5+5+0 = 19 -> 9; encode n = round(|x|*3600*100); ruling 8.")
    text_vec("o-round-trip-with-checksum", "O/4807.038N0/01131.000E6",
             expect_check="O/4807.038N0/01131.000E6",
             reference=R + "opt with a checksum digit: checked (ruling 3); 4+8+0+7+0+3+8 = 30 -> 0; "
             "encode m with f = 3 writes 3 fraction digits and the checksum.")
    text_vec("n-round-trip-without-probe-a", "N/480712N/0113045E", expect_check="N/480712N/0113045E",
             reference=R + "none; seconds form with f = 0; field 3 (probe.a, optional) absent and removed "
             "on encode (0.10 Writing a record, step 5).")
    text_vec("n-round-trip-with-probe-a", "N/480712S/0113045W/512.5Q", expect_check="N/480712S/0113045W/512.5Q",
             reference=R + "probe.a dmh:1:m:1:PQ:none: one degree digit, 5 + 12.5/60 negated for Q; lat and "
             "lon negated for S and W.")
    text_vec("c-round-trip", "C/480712.3N5  0113045.5E9  ", expect_check="C/480712.3N5  0113045.5E9  ",
             reference=R + "ruling 7: columns 1:0:12 and 1:12:13 read with trailing spaces removed and written "
             "padded with spaces on the right (0.10 Writing a record, step 2), so the record ends in two spaces; "
             "checksums 4+8+0+7+1+2+3 = 25 -> 5 and 0+1+1+3+0+4+5+5 = 19 -> 9.")
    text_vec("c-trailing-spaces-cut", "C/480712.3N5  0113045.5E9", expect_check="C/480712.3N5  0113045.5E9  ",
             reference=R + "0.10 Locators: the field ends inside column 12:13, so the column is the characters "
             "the field has; encode pads the column to 13 with spaces.")
    text_vec("c-leading-space-not-removed", "C/ 480712.3N5 0113045.5E9  ", error="transform-decode",
             reference=R + "ruling 7: dmh is not a numeric transform, so leading spaces stay; ' 480712.3N5 ' "
             "is not of the decode shape.")

    # ---- the other form read and re-written
    text_vec("minutes-form-read-by-seconds-kind", "S/4807.5N4/01131.25W3",
             expect_check="S/480730.00N2/0113115.00W2",
             reference=R + "ruling 1: both forms decode; 48 + 7.5/60 = 48.125, 11 + 31.25/60 negated; encode s with "
             "f = 2: 07'30.00\" and 31'15.00\"; input checksums 24 -> 4 and 13 -> 3; written 22 -> 2 and 12 -> 2.")
    text_vec("seconds-form-read-by-minutes-kind", "M/480731N3/0113029E6",
             expect_check="M/4808N0/01130E5",
             reference=R + "ruling 1; 48 + (420 + 31)/3600, n = round(|x|*60) = round(2887.516..) = 2888 -> "
             "4808N0; 11 + (1800 + 29)/3600, n = round(690.48..) = 690 -> 01130E5.")
    text_vec("fraction-many-digits-rewritten-with-fewer", "S/480712.3456789N4/0113045.123456789E9",
             expect_check="S/480712.35N0/0113045.12E7",
             reference=R + "ruling 9 and ruling 2: the checksum counts every fraction digit (4+8+0+7+1+2+3+4+5+6+7+8+9 "
             "= 64 -> 4; 0+1+1+3+0+4+5+1+2+3+4+5+6+7+8+9 = 59 -> 9); "
             "encode f = 2 rounds the seconds to 12.35 and 45.12; written checksums 4+8+0+7+1+2+3+5 = 30 -> 0 and 17 -> 7.")
    text_vec("minutes-fraction-many-digits-to-minutes-kind", "M/4807.987654321N4/01131.5E1",
             expect_check="M/4808N0/01132E7",
             reference=R + "ruling 2: checksum 4+8+0+7+9+8+7+6+5+4+3+2+1 = 64 -> 4, 0+1+1+3+1+5 = 11 -> 1; minutes 7.98.. "
             "round to 8; 31.5 minutes: n = round(691.5) = 692 (half away from zero).")

    # ---- checksum cases
    text_vec("checksum-wrong", "M/4807N8/01131E6", error="transform-decode",
             reference=R + "Decode: checksum 19 -> 9, the digit 8 differs.")
    text_vec("checksum-missing-under-sum", "M/4807N/01131E6", error="transform-decode",
             reference=R + "Decode step 4: with sum exactly one digit follows the letter.")
    text_vec("opt-without-checksum-encode-adds-it", "O/4807.038N/01131.000E",
             expect_check="O/4807.038N0/01131.000E6",
             reference=R + "ruling 3: a text ending with the letter decodes; encode writes the checksum with opt.")
    text_vec("opt-checksum-wrong", "O/4807.038N1/01131.000E6", error="transform-decode",
             reference=R + "ruling 3: a digit after the letter is checked; 30 -> 0, not 1.")
    text_vec("digit-after-letter-under-none", "N/480712N3/0113045E", error="transform-decode",
             reference=R + "Decode step 4: with none nothing follows the letter.")
    text_vec("two-digits-after-letter", "M/4807N99/01131E6", error="transform-decode",
             reference=R + "Decode step 4: exactly one digit; nothing else follows.")

    # ---- ranges (ruling 15 of 0.10)
    text_vec("minutes-sixty", "M/4860N8/01131E6", error="transform-decode",
             reference=R + "Decode: minutes of 60 or more (checksum 4+8+6+0 = 18 -> 8 is right).")
    text_vec("seconds-sixty", "S/480760.00N5/0113045.50E9", error="transform-decode",
             reference=R + "Decode: seconds of 60 or more, compared as two digits before the fraction.")
    text_vec("minutes-fifty-nine-with-fraction", "M/4859.99999999999999999N9/01131E6",
             expect_check="M/4900N3/01131E6",
             reference=R + "ruling 15 of 0.10: 59 is accepted; the double nearest 59.99999999999999999 is 60.0, "
             "48 + 60/60 = 49 -> 4900N3; input checksum 4+8+5+9+9*17 = 179 -> 9.")
    text_vec("seconds-fifty-nine-with-fraction-carries", "S/480759.999N0/0113045.50E9",
             expect_check="S/480800.00N0/0113045.50E9",
             reference=R + "ruling 15 of 0.10 and ruling 6: seconds 59.999 accepted; n = round(|x|*3600*100) "
             "= round(17327999.9) = 17328000 carries into the minutes: 48 08' 00.00\".")

    # ---- shape
    text_vec("lowercase-letter", "M/4807n9/01131E6", error="transform-decode",
             reference=R + "Decode step 3: P or N of the parameters, case counts.")
    text_vec("letter-of-another-pair", "M/4807E9/01131E6", error="transform-decode",
             reference=R + "Decode step 3: E is not N or S.")
    text_vec("five-digits", "M/48071N0/01131E6", error="transform-decode",
             reference=R + "ruling 1: d + 2 = 4 or d + 4 = 6 digits; 5 is neither.")
    text_vec("three-digits", "M/480N2/01131E6", error="transform-decode",
             reference=R + "ruling 1: 3 digits is neither 4 nor 6.")
    text_vec("dot-without-digit", "M/4807.N9/01131E6", error="transform-decode",
             reference=R + "Decode step 2: `.` and one or more digits.")
    text_vec("letter-missing", "M/4807/01131E6", error="transform-decode",
             reference=R + "Decode step 3: one letter.")
    text_vec("no-range-of-degrees", "M/9100N0/18100E0", expect_check="M/9100N0/18100E0",
             reference=R + "ruling 4: 9100 is 91 and 18100 is 181; checksums 9+1 = 10 -> 0 and 1+8+1 = 10 -> 0 (the 9100N1 of ruling 4 has checksum 0, not 1).")
    text_vec("zero-south-is-negative-zero-written-north", "M/0000S0/00000W0",
             expect_check="M/0000N0/00000E0",
             reference=R + "ruling 5: all zero with S decodes as -0; encode of -0 has n = 0 and writes the first letter.")

    # ---- to geojson
    text_vec("m-south-west-to-geojson", "M/3330S9/07045W6", to="geojson",
             expect_check='{"type":"Feature","geometry":{"type":"Point","coordinates":[-70.75,-33.5]},"properties":{}}',
             reference=R + "33 + 30/60 = 33.5 and 70 + 45/60 = 70.75, exact, negated for S and W; geojson ruling 4 of "
             "0.1.1; probe.s1 is not written into geojson.")
    text_vec("s-south-west-to-geojson", "S/123730.00S6/0451115.00W7", to="geojson",
             expect_check='{"type":"Feature","geometry":{"type":"Point","coordinates":[-45.1875,-12.625]},"properties":{}}',
             reference=R + "seconds form: 12 + (2220 + 30)/3600 = 12.625 and 45 + (660 + 15)/3600 = 45.1875, exact.")
    text_vec("negative-zero-to-geojson", "M/0000S0/00000W0", to="geojson",
             expect_check='{"type":"Feature","geometry":{"type":"Point","coordinates":[0,0]},"properties":{}}',
             reference=R + "ruling 5: -0; ruling 3 of 0.1.1: negative zero is written 0.")
    text_vec("n-probe-a-to-geojson", "N/123730N/0451115E/512.5P", to="geojson",
             expect_check='{"type":"Feature","geometry":{"type":"Point","coordinates":[45.1875,12.625]},"properties":{}}',
             reference=R + "geojson maps lat and lon only; probe.a (5 + 12.5/60) is held in the model and not written.")

    # ---- from geojson
    G = R + "conversion from geojson; the context gives probe.s1, which selects the kind by its requires (0.6, 0.20). "
    geo_vec("south-west-into-m", "-70.75", "-33.5", "m", expect_check="M/3330S9/07045W6",
            reference=G + "n = round(33.5*60) = 2010 -> 33 30; round(70.75*60) = 4245 -> 070 45; letters S and W.")
    geo_vec("into-s", "-45.1875", "12.625", "s", expect_check="S/123730.00N6/0451115.00W7",
            reference=G + "n = round(12.625*3600*100) = 4545000 -> 12 37 30.00; 45.1875 -> 045 11 15.00.")
    geo_vec("seconds-round-to-sixty-carry-into-s", "11.5", "30.999999999", "s",
            expect_check="S/310000.00N4/0113000.00E5",
            reference=G + "ruling 6: n = round(30.999999999*3600*100) = round(11159999.99964) = 11160000 -> 31 00 00.00.")
    geo_vec("ruling-6-example-into-n", "11.5", "30.999999999", "n", expect_check="N/310000N/0113000E",
            reference=G + "ruling 6 as stated, with dmh:2:s:0:NS:none: 310000N.")
    geo_vec("half-away-from-zero-into-m", "-20.375", "-10.375", "m", expect_check="M/1023S6/02023W7",
            reference=G + "10.375*60 = 622.5 and 20.375*60 = 1222.5 exactly; half away from zero gives 623 and 1223 "
            "(half to even would give 622 and 1222).")
    geo_vec("negative-zero-into-m", "0", "-0.0", "m", expect_check="M/0000N0/00000E0",
            reference=G + "ruling 5: -0.0 (2b of 0.11) has n = 0, so the first letter N is written.")
    geo_vec("degrees-carry-past-two-digits-into-m", "11.5", "99.9999999", "m", error="transform-encode",
            reference=G + "n = round(99.9999999*60) = 6000, degrees 100 do not fit d = 2 digits.")
    geo_vec("degrees-do-not-fit-into-s", "1000", "10", "s", error="transform-encode",
            reference=G + "lon 1000 has degrees 1000, more than d = 3 digits.")

    # ---- load vectors
    CORE = ('module core\nversion 0.1.0\ndistribution public\nsource "probe"\n'
            'key uid string -\nkey lat float deg\nkey lon float deg\n')
    HEAD = 'format probe\nversion 0.104.0\ndistribution public\nsource "probe"\n'
    ln = [0]

    def load(name, pack_text, error=None):
        ln[0] += 1
        n = "text-dmh-%02d-%s" % (ln[0], name)
        d = {"name": n, "models": [CORE], "pack": pack_text}
        if error:
            d["expect_error"] = error
        put("%s/%s.json" % (LOAD_DIR, n), d)

    T = HEAD + "wire text\n"
    load("field-loads", T + "field lat 0 dmh:2:m:0:NS:sum\n")
    load("column-loads", T + "field lat 0:0:12 dmh:2:s:2:NS:opt\nfield lon 0:12:13 dmh:3:s:2:EW:none\n")
    load("on-json", HEAD + "wire json\nfield lat lat dmh:2:m:0:NS:sum\n", "bad-directive")
    load("on-a-pair", T + "field lat 0+1 dmh:2:m:0:NS:sum\n", "bad-directive")
    load("d-zero", T + "field lat 0 dmh:0:m:0:NS:sum\n", "bad-directive")
    load("d-four", T + "field lat 0 dmh:4:m:0:NS:sum\n", "bad-directive")
    load("u-x", T + "field lat 0 dmh:2:x:0:NS:sum\n", "bad-directive")
    load("f-ten", T + "field lat 0 dmh:2:m:10:NS:sum\n", "bad-directive")
    load("equal-letters", T + "field lat 0 dmh:2:m:0:NN:sum\n", "bad-directive")
    load("lowercase-letter", T + "field lat 0 dmh:2:m:0:Ns:sum\n", "bad-directive")
    load("three-letters", T + "field lat 0 dmh:2:m:0:NSE:sum\n", "bad-directive")
    load("c-other", T + "field lat 0 dmh:2:m:0:NS:xor\n", "bad-directive")
    load("four-parameters", T + "field lat 0 dmh:2:m:0:NS\n", "bad-directive")
    load("six-parameters", T + "field lat 0 dmh:2:m:0:NS:sum:1\n", "bad-directive")
    return written


def main(argv=None):
    return genio.vector_main("conformance-dmh-vectors.py", __doc__, build, argv)


if __name__ == "__main__":
    sys.exit(main())

"""The `cdr` wire (spec/engine-spec.md, "Version 0.61: the `cdr` wire"): one
value of a final IDL struct in OMG CDR, XCDR version 1 or 2, as hex text.

`parse_cdr_pack_text` reads a pack whose `wire` is `cdr`; `decode` and
`encode` convert between hex text and an Entity. A field line has no
locator: its place is its position among the lines.

The codec of the `cdr` wire (Version 0.24, ruling 1; ruling 30 of 0.61): a
build without `cdr` leaves this module out, and a pack on `cdr` is then
`unknown-wire` at line check 6."""

import math
import struct

from .entity import Entity, Item, _via_decode, _via_encode, failure, via_may_fail
from .errors import (
    BadDirective, DuplicateKind, MalformedWire, MissingDistribution, MissingFormat, MissingSource, MissingVersion,
    MissingWire, NoKind, TransformDecodeFailure, TransformEncodeFailure,
)
from .octets import hex_to_bytes as _hex_to_bytes  # shared with `bits`, `protobuf`, `tlv` and `cbor`

# type -> (size, align under cdr 1, align under cdr 2, class)
# class: "s" signed integer, "u" unsigned integer, "bool", "f" float, "e" enum (signed), "str" string
TYPES = {
    "int8": (1, 1, 1, "s"), "uint8": (1, 1, 1, "u"), "char8": (1, 1, 1, "u"), "octet": (1, 1, 1, "u"),
    "bool": (1, 1, 1, "bool"),
    "int16": (2, 2, 2, "s"), "uint16": (2, 2, 2, "u"),
    "int32": (4, 4, 4, "s"), "uint32": (4, 4, 4, "u"),
    "int64": (8, 8, 4, "s"), "uint64": (8, 8, 4, "u"),
    "float32": (4, 4, 4, "f"), "float64": (8, 8, 4, "f"),
    "enum8": (1, 1, 1, "e"), "enum16": (2, 2, 2, "e"), "enum32": (4, 4, 4, "e"),
    "string": (4, 4, 4, "str"),
}
# Ruling 23: the types a scale may stand on.
SCALE_TYPES = frozenset(("int8", "uint8", "int16", "uint16", "int32", "uint32", "int64", "uint64", "octet"))
# Ruling 27: the types a `const` may take (an integer type, or `bool`).
CONST_TYPES = frozenset(t for t, v in TYPES.items() if v[3] in ("s", "u", "e", "bool"))
_U63 = (1 << 63) - 1
_MISSING_LINE = 1 << 60  # the place in line order of a check about a line that is not there


def default_transform(type_name):
    cls = TYPES[type_name][3]
    return {"bool": "bool", "f": "float", "str": "string"}.get(cls, "int")


def type_range(type_name):
    """Ruling 7: the integers a type takes on encode."""
    size, _, _, cls = TYPES[type_name]
    bits = 8 * size
    if cls == "bool":
        return 0, 1
    if cls in ("s", "e"):
        return -(1 << (bits - 1)), (1 << (bits - 1)) - 1
    if bits == 64:
        return 0, _U63
    return 0, (1 << bits) - 1


def _signed(u, bits):
    return u - (1 << bits) if u >= (1 << (bits - 1)) else u


def _integer(name, value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError("%s needs an integer, got %s" % (name, type(value).__name__))
    if isinstance(value, float):
        if not value.is_integer():
            raise ValueError("%s got non-integral %r" % (name, value))
        value = int(value)
    return value


# --- transforms: the wire value is an int (integer types and bool), a float or
# bytes (string, without its NUL); decode takes the unsigned raw value of the
# type's size (string: the bytes) ----------------------------------------------


class _T:
    name = None
    yields = None

    def __init__(self, type_name):
        self.type = type_name
        self.size, _, _, self.cls = TYPES[type_name]
        self.bits = 8 * self.size

    def integer(self, raw):
        """The integer the type decodes, signed as the table says."""
        if self.cls in ("s", "e"):
            return _signed(raw, self.bits)
        if self.bits == 64 and raw > _U63:
            raise ValueError("%s value %d is above 2^63-1" % (self.type, raw))
        return raw

    def check_range(self, v):
        lo, hi = type_range(self.type)
        if v < lo or v > hi:
            raise ValueError("%s: value %d is outside %d..%d" % (self.type, v, lo, hi))
        return v


class IntT(_T):
    name = "int"
    yields = "int"

    def decode(self, raw):
        return self.integer(raw)

    def encode(self, value):
        return self.check_range(_integer("int", value))


class BoolT(_T):
    name = "bool"
    yields = "int"

    def decode(self, raw):
        if raw not in (0, 1):
            raise ValueError("bool byte %d is neither 0 nor 1" % raw)
        return raw

    def encode(self, value):
        return self.check_range(_integer("bool", value))


class FloatT(_T):
    name = "float"
    yields = "float"

    def decode(self, raw):
        if self.size == 4:
            v = struct.unpack(">f", raw.to_bytes(4, "big"))[0]
        else:
            v = struct.unpack(">d", raw.to_bytes(8, "big"))[0]
        if not math.isfinite(v):
            raise ValueError("%r read from the wire is not a finite number" % v)
        return v

    def encode(self, value):
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError("float needs a number, got %s" % type(value).__name__)
        try:
            x = float(value)
        except OverflowError:
            raise ValueError("%r is outside the double range" % (value,))
        if not math.isfinite(x):
            raise ValueError("float got non-finite %r" % (value,))
        if self.size == 4:
            try:
                f = struct.unpack(">f", struct.pack(">f", x))[0]
            except OverflowError:
                raise ValueError("%r is outside single range" % (value,))
            if not math.isfinite(f):
                raise ValueError("%r is outside single range" % (value,))
        return x


class StringT(_T):
    name = "string"
    yields = "string"

    def decode(self, raw):
        if b"\x00" in raw:
            raise ValueError("a NUL before the string's last byte")
        try:
            return raw.decode("utf-8")
        except UnicodeDecodeError as e:
            raise ValueError("string bytes are not UTF-8: %s" % e)

    def encode(self, value):
        if not isinstance(value, str):
            raise ValueError("string needs a str, got %s" % type(value).__name__)
        if "\x00" in value:
            raise ValueError("a string holding U+0000")
        try:
            return value.encode("utf-8")
        except UnicodeEncodeError as e:
            raise ValueError("string is not UTF-8: %s" % e)


class ScaleT(_T):
    """`uscale` / `sscale` (0.2) over the integer the type decodes (ruling 4)."""

    yields = "float"

    def __init__(self, type_name, tname):
        from .transforms import scale_params
        super().__init__(type_name)
        self.name = tname
        self.factor, self.fraction, self.offset = scale_params(tname)

    def decode(self, raw):
        v = float(self.integer(raw))
        if self.fraction is not None:
            scaled = v * self.fraction[0] / self.fraction[1]
        else:
            scaled = v * self.factor
        return scaled + self.offset

    def encode(self, value):
        from .transforms import round_half_away
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise ValueError("%s needs a number, got %s" % (self.name, type(value).__name__))
        try:
            x = float(value)
        except OverflowError:
            raise ValueError("%r is outside the double range" % (value,))
        if not math.isfinite(x):
            raise ValueError("%s got non-finite %r" % (self.name, value))
        if self.fraction is not None:
            q = (x - self.offset) * self.fraction[1] / self.fraction[0]
        else:
            q = (x - self.offset) / self.factor
        if not math.isfinite(q):
            raise ValueError("%s: value %r is out of the type's range" % (self.name, value))
        return self.check_range(round_half_away(q))


_BY_DEFAULT = {"int": IntT, "bool": BoolT, "float": FloatT, "string": StringT}


# --- lines ---------------------------------------------------------------------


class CField:
    """`field <model-key> <type> [<transform>] [via <table>] [with <key>]`."""

    is_field = True
    is_const = False
    is_group = False
    present = False
    gate = None
    absent = None
    absent_out = None
    swap = False
    optional = False
    ext = None  # 0.62: no `extend` line stands on this wire (its ruling 20)

    def __init__(self, key, type_name, transform, lineno, via=None, with_key=None):
        self.key = key
        self.type = type_name
        self.locator = type_name
        self.transform = transform
        self.lineno = lineno
        self.via = via
        self.with_key = with_key
        self.key_type = None
        self.via_dec = None
        self.via_enc = None


class CConst:
    """`const <type> <value>` (ruling 12): written at its position, not checked on decode."""

    is_field = False
    is_const = True
    is_group = False
    present = False
    gate = None

    def __init__(self, type_name, value, lineno):
        self.type = type_name
        self.locator = type_name
        self.value = value
        self.lineno = lineno


class CGroup:
    """`group <list> <seq | array:<n>>` ... `end`."""

    is_field = False
    is_const = False
    is_group = True
    present = False
    gate = None
    is_ext = False  # 0.62: no `extensions` line stands on this wire (its ruling 12)

    def __init__(self, list_name, mode, n, lineno):
        self.list = list_name
        self.locator = mode if n is None else "array:%d" % n
        self.mode = mode
        self.n = n
        self.lineno = lineno
        self.lines = []
        self.defaults = []
        self.dheader = False  # set when the pack is built: cdr 2 and a body that is not primitive (ruling 8)
        self._lists = set()

    def primitive(self):
        """Ruling 8: the only wire line is one `field` of a type other than `string` and `enum8/16/32`."""
        return (len(self.lines) == 1 and self.lines[0].is_field
                and TYPES[self.lines[0].type][3] not in ("str", "e"))


class CWhen:
    """`when <n> <value>`: `pos` is 1-based among the common wire lines."""

    def __init__(self, pos, ranges, lineno):
        self.pos = pos
        self.ranges = ranges
        self.value = ranges[0][0]
        self.lineno = lineno

    def holds(self, v):
        for lo, hi in self.ranges:
            if lo <= v <= hi:
                return True
        return False


class CdrSpec:
    """What the pack states for the wire: the version, the representation
    identifier, the common `when` lines and each kind's."""

    def __init__(self, version, rep, common_whens):
        self.version = version
        self.rep = rep
        self.common_whens = common_whens
        self.kind_whens = {}


# --- the pack --------------------------------------------------------------------


def parse_cdr_pack_text(text, *, source="pack.def"):
    """Parse one pack.def whose `wire` is `cdr`, in the order of ruling 5b of
    0.11: line checks as the file is read, then `missing-format`,
    `missing-version`, the whole-file `bad-directive` checks (the first in line
    order), `missing-distribution`, `missing-source`."""
    from .packdef import (
        ARG_COUNTS, FIELD_OPTIONS, HEADER_ONCE, Default, Kind, Pack, ValueCheck, _check_transform, _LineBad,
        _parse_options, line_head, requires_term, when_values,
    )

    arg_counts = dict(ARG_COUNTS, field=(2, None))  # a field line has no locator
    seen = {}
    sources = []
    uses = []
    typemap = []
    tables = {}
    key_refs = []
    value_checks = []
    via_fields = []
    deferred = []
    common = []
    common_defaults = []
    common_lists = set()
    kinds = []
    kind_names = set()
    current = None
    kind_lists = None
    stack = []
    gates = []        # the open gate blocks: the depth of `stack` at each `if` (ruling 31)
    whens = []        # (n text, value text, lineno, kind or None, inside a group)
    cdr_lines = []    # (value, lineno)
    rep_lines = []

    for lineno, raw in enumerate(text.splitlines(), 1):
        head = line_head(raw, source, lineno, seen, arg_counts=arg_counts)
        if head is None:
            continue
        kw, args = head
        fmt = seen.get("format")
        where = "%s:%d" % (source, lineno)

        def bad(msg, locator=None):
            return BadDirective("%s, at %s" % (msg, where), format=fmt, locator=locator)

        try:
            if kw in HEADER_ONCE:
                pass  # read by `line_head`
            elif kw == "cdr" or kw == "representation":
                (cdr_lines if kw == "cdr" else rep_lines).append((args[0], lineno))
                if current is not None or stack:
                    raise bad("%r stands before the first 'kind'" % kw, kw)
            elif kw == "source":
                sources.append(args[0])
            elif kw == "uses":
                if args[0] not in uses:
                    uses.append(args[0])
            elif kw == "map":
                tables.setdefault(args[0], []).append((args[1], args[2]))
            elif kw == "typemap":
                typemap.append((lineno, args))
            elif kw == "kind":
                if stack:
                    raise bad("'kind' inside a group")
                if args[0] in kind_names:
                    raise DuplicateKind("kind %r is declared twice, at %s" % (args[0], where), format=fmt)
                kind_names.add(args[0])
                current = Kind(args[0], lineno=lineno)
                kinds.append(current)
                kind_lists = set()
            elif kw == "requires":
                if stack:
                    raise bad("'requires' inside a group")
                if current is None:
                    raise bad("'requires' before the first 'kind'")
                for term in args:
                    key, values = requires_term(term, bad)
                    if key not in current.requires:
                        current.requires.append(key)
                    if values is not None:
                        vc = ValueCheck("requires", key, values, lineno, current)
                        current.requires_eq.append(vc)
                        value_checks.append(vc)
                    key_refs.append((key, None))
            elif kw == "default":
                d = Default(args[0], args[1], lineno)
                if stack:
                    stack[-1].defaults.append(d)
                else:
                    (current.defaults if current is not None else common_defaults).append(d)
                key_refs.append((args[0], d))
            elif kw == "field":
                key, type_name = args[0], args[1]
                rest = args[2:]
                tname = None
                # rulings 26 and 32: a field option name as the third token
                # begins the options; `wrap` is not one (it follows `range`)
                if rest and (rest[0] not in FIELD_OPTIONS or rest[0] == "wrap"):
                    tname = rest[0]
                    rest = rest[1:]
                problems = []
                if tname is not None:  # step 7: the transform's name, a line check
                    try:
                        _check_transform(fmt, tname, type_name, where)
                    except _LineBad as e:  # ruling 33: its parameters are checked after the file
                        problems.append(str(e).rsplit(", at ", 1)[0])
                opts = _parse_options(rest, fmt, type_name, where)  # step 9
                for opt in opts:
                    if opt not in ("via", "with"):  # ruling 13
                        problems.append("field option %r is not a field option of the cdr wire" % opt)
                transform = None
                if type_name not in TYPES:
                    problems.insert(0, "unknown cdr type %r" % type_name)
                else:
                    dflt = default_transform(type_name)
                    if tname is None:
                        transform = _BY_DEFAULT[dflt](type_name)
                    else:
                        tn_head, colon, _ = tname.partition(":")
                        if tn_head == dflt and not colon:
                            transform = _BY_DEFAULT[dflt](type_name)
                        elif tn_head == dflt:  # ruling 29
                            problems.insert(0, "the default transform %r takes no parameter here" % tname)
                        elif tn_head in ("uscale", "sscale") and type_name in SCALE_TYPES:
                            try:
                                transform = ScaleT(type_name, tname)
                            except ValueError as e:  # `<places>` is on `bits` only (0.55, "Load errors")
                                problems.insert(0, "transform %r on a cdr %s: %s" % (tname, type_name, e))
                        elif tn_head in ("uscale", "sscale"):  # ruling 23
                            problems.insert(0, "%s is not valid on %s" % (tn_head, type_name))
                        else:  # ruling 4
                            problems.insert(0, "transform %r is not valid on a cdr %s" % (tname, type_name))
                if problems:
                    raise bad(problems[0], type_name)
                f = CField(key, type_name, transform, lineno, via=opts.get("via"), with_key=opts.get("with"))
                (stack[-1].lines if stack else current.lines if current is not None else common).append(f)
                key_refs.append((key, f))
                if f.with_key is not None:
                    key_refs.append((f.with_key, None))
                if f.via is not None:
                    via_fields.append(f)
            elif kw == "const":
                type_name, value = args[0], args[-1]
                c = CConst(type_name, 0, lineno)
                (stack[-1].lines if stack else current.lines if current is not None else common).append(c)
                if len(args) != 2:  # `const <locator> part:<sep>:<n> <text>` (0.64) is not a line of `cdr`
                    raise bad("a cdr 'const' line is: const <type> <value>", type_name)
                if type_name not in CONST_TYPES:  # ruling 27
                    raise bad("'const' takes an integer type or bool, got %r" % type_name, type_name)
                if not (value.isascii() and value.isdigit()):  # ruling 12
                    raise bad("a 'const' value is an unsigned decimal, got %r" % value, type_name)
                v = int(value)
                limit = 2 if TYPES[type_name][3] == "bool" else 1 << (8 * TYPES[type_name][0])
                if v >= limit:  # ruling 29
                    raise bad("'const' value %s does not fit %s" % (value, type_name), type_name)
                c.value = v
            elif kw == "group":
                name, mode = args[0], args[1]
                problem = None
                n = None
                if len(args) != 2:
                    problem = "a cdr 'group' line is: group <list> <seq | array:<n>>"
                elif mode == "seq":
                    pass
                elif mode.startswith("array:") and mode[6:].isascii() and mode[6:].isdigit():
                    n = int(mode[6:])
                    if n == 0:  # ruling 14
                        problem = "'array:0' is not a cdr array"
                else:
                    problem = "a cdr group is 'seq' or 'array:<n>', got %r" % mode
                g = CGroup(name, "seq" if n is None else "array", n, lineno)
                if stack:
                    seen_lists = stack[-1]._lists
                    twice = name in seen_lists
                else:
                    seen_lists = kind_lists if kind_lists is not None else common_lists
                    twice = name in common_lists or (kind_lists is not None and name in kind_lists)
                seen_lists.add(name)
                (stack[-1].lines if stack else current.lines if current is not None else common).append(g)
                key_refs.append((name, g))
                stack.append(g)
                if problem is None and twice:
                    problem = "list %s is mapped by two groups of one scope" % name
                if problem is not None:
                    raise bad(problem, mode)
            elif kw == "if":  # ruling 31: a gate block (0.17) is on `bits` only
                gates.append(len(stack))
                raise bad("a gate block 'if ... end' is not a line of the cdr wire", kw)
            elif kw == "end":
                if gates and gates[-1] == len(stack):  # the `end` of a gate block, refused at its `if`
                    gates.pop()
                    continue
                if not stack:
                    raise bad("'end' with no open group")
                g = stack.pop()
                if not g.lines:  # ruling 14
                    deferred.append((g.lineno, BadDirective(
                        "a group with no wire line in its body, at %s:%d" % (source, g.lineno),
                        format=fmt, locator=g.locator)))
            elif kw == "when":
                whens.append((args[0], args[1], lineno, current, bool(stack)))
            else:
                raise bad("%r is not a directive of the cdr wire" % kw, kw)
        except _LineBad:
            raise
        except (BadDirective, DuplicateKind) as e:  # not a line check: after the file
            deferred.append((lineno, e))

    name = seen.get("format")
    version = seen.get("version")
    if not name:
        raise MissingFormat("the pack has no 'format' line in %s" % source)
    if not version:
        raise MissingVersion("the pack has no 'version' line in %s" % source, format=name)
    if "wire" not in seen:
        raise MissingWire("the pack has no 'wire' line in %s" % source, format=name)

    def late(lineno, msg, locator=None):
        where = ("%s:%d" % (source, lineno)) if lineno < _MISSING_LINE else source
        deferred.append((lineno, BadDirective("%s, at %s" % (msg, where), format=name, locator=locator)))

    for g in stack:
        late(g.lineno, "'group' with no 'end'", g.locator)
    # rulings 10 and 22: the header lines
    version_n = None
    if not cdr_lines:
        late(_MISSING_LINE, "a cdr pack needs a 'cdr' line", "cdr")
    else:
        for v, ln in cdr_lines[1:]:
            late(ln, "a second 'cdr' line", "cdr")
        v, ln = cdr_lines[0]
        if v not in ("1", "2"):
            late(ln, "'cdr' is 1 or 2, got %r" % v, "cdr")
        else:
            version_n = int(v)
    rep = None
    if not rep_lines:
        late(_MISSING_LINE, "a cdr pack needs a 'representation' line", "representation")
    else:
        for v, ln in rep_lines[1:]:
            late(ln, "a second 'representation' line", "representation")
        v, ln = rep_lines[0]
        if len(v) != 4 or any(ch not in "0123456789abcdef" for ch in v):
            late(ln, "'representation' is four lowercase hex digits, got %r" % v, "representation")
        else:
            rep = bytes.fromhex(v)
    # ruling 3: the `when` lines name a common line by its position
    positions = [ln for ln in common if ln.is_field or ln.is_const or ln.is_group]
    common_whens = []
    kind_whens = {}
    first_when = None
    for n_text, value_text, ln, kind, in_group in whens:
        if first_when is None:
            first_when = ln
        if in_group:
            late(ln, "'when' inside a group")
            continue
        if not (n_text.isascii() and n_text.isdigit()) or not 1 <= int(n_text) <= len(positions):
            late(ln, "'when' names line %r; the common scope has %d field, const and group line(s)"
                 % (n_text, len(positions)), n_text)
            continue
        target = positions[int(n_text) - 1]
        if target.is_group or TYPES.get(target.type, (0, 0, 0, "str"))[3] in ("str", "f"):
            late(ln, "'when' names a group, a string or a float line", n_text)
            continue
        width = 8 * TYPES[target.type][0]

        def bad_when(msg, ln=ln, n_text=n_text):
            return BadDirective("%s, at %s:%d" % (msg, source, ln), format=name, locator=n_text)

        def make(value=None, ranges=None, **_):
            return ranges

        try:
            ranges = when_values("bits", value_text, width, bad_when, bad_when, make)
        except BadDirective as e:
            deferred.append((ln, e))
            continue
        w = CWhen(int(n_text), ranges, ln)
        if kind is None:
            common_whens.append(w)
        else:
            kind_whens.setdefault(kind.name, []).append(w)
    if first_when is not None and not kinds:
        late(first_when, "'when' in a pack with no 'kind' line")
    for f in via_fields:
        if f.via not in tables:
            late(f.lineno, "'via' names table %r, which has no 'map' line" % f.via, f.locator)
    if deferred:
        raise min(deferred, key=lambda d: d[0])[1]
    distribution = seen.get("distribution")
    if distribution is None:
        raise MissingDistribution("pack has no 'distribution' line in %s" % source, format=name)
    if not sources:
        raise MissingSource("pack has no 'source' line in %s" % source, format=name)

    def mark(lines):
        for ln in lines:
            if ln.is_group:
                ln.dheader = version_n == 2 and not ln.primitive()
                mark(ln.lines)

    mark(common)
    for k in kinds:
        mark(k.lines)
    pack = Pack(
        name=name, version=version, wire="cdr", common=common, kinds=kinds, key_refs=key_refs,
        distribution=distribution, sources=sources, uses=uses, defaults=common_defaults, tables=tables,
        value_checks=value_checks,
    )
    spec = CdrSpec(version_n, rep, common_whens)
    spec.kind_whens = kind_whens
    pack.cdr = spec
    for lineno, (native, cot) in typemap:
        if native in pack.native_to_cot or cot in pack.cot_to_native:
            raise BadDirective(
                "typemap %r <-> %r is not one-to-one at %s:%d" % (native, cot, source, lineno), format=name
            )
        pack.native_to_cot[native] = cot
        pack.cot_to_native[cot] = native
    return pack


# --- decode ------------------------------------------------------------------------


class _Reader:
    """The structural pass: every value aligned and read, counts, DHEADERs and
    the item limit checked. Values stay raw (unsigned integers, string bytes)
    until every structural check has passed (ruling 11)."""

    def __init__(self, pack, body, little, limit):
        self.pack = pack
        self.body = body
        self.n = len(body)
        self.pos = 0
        self.order = "little" if little else "big"
        self.cdr2 = pack.cdr.version == 2
        self.left = limit

    def bad(self, msg):
        return MalformedWire(msg, format=self.pack.name)

    def align(self, a):
        self.pos += (-self.pos) % a

    def take(self, size, what):
        if self.pos + size > self.n:
            raise self.bad("the input ends inside %s, at body offset %d" % (what, self.pos))
        b = self.body[self.pos:self.pos + size]
        self.pos += size
        return b

    def uint(self, type_name, what):
        size, a1, a2, _ = TYPES[type_name]
        self.align(a2 if self.cdr2 else a1)
        return int.from_bytes(self.take(size, what), self.order)

    def u32(self, what):
        self.align(4)
        return int.from_bytes(self.take(4, what), self.order)

    def line(self, ln):
        """-> the raw value of one wire line, or the items of a group."""
        if ln.is_group:
            return self.group(ln)
        if TYPES[ln.type][3] == "str":
            n = self.u32("a string length")
            data = self.take(n, "a string") if n <= self.n - self.pos else None
            if data is None:
                raise self.bad("the input ends inside a string of %d byte(s), at body offset %d" % (n, self.pos))
            if n < 1 or data[-1] != 0:
                raise self.bad("a string's length is below 1 or its last byte is not 0")
            return data[:-1]
        return self.uint(ln.type, "a %s" % ln.type)

    def lines(self, lines):
        return [self.line(ln) for ln in lines]

    def group(self, g):
        start = None
        if g.dheader:
            stated = self.u32("a DHEADER")
            start = self.pos
        if g.mode == "seq":
            count = self.u32("a sequence count")
        else:
            count = g.n
        if count > self.n - self.pos:  # step 4 and ruling 14: one byte per element at least
            raise self.bad("list %s states %d element(s) and %d byte(s) are left" % (g.list, count, self.n - self.pos))
        if self.left is not None:
            if count > self.left:
                raise self.bad("list %s has %d item(s); the limit on list items allows %d more"
                               % (g.list, count, self.left))
            self.left -= count
        items = [self.lines(g.lines) for _ in range(count)]
        if start is not None and self.pos - start != stated:
            raise self.bad("the DHEADER of list %s states %d byte(s); the collection takes %d"
                           % (g.list, stated, self.pos - start))
        return items

    def trailing(self):
        rest = self.body[self.pos:]
        if len(rest) > 3 or any(rest):
            raise self.bad("%d byte(s) remain after the last line; at most 3 zero bytes may" % len(rest))


def decode(pack, data, limit=None):
    """Hex text -> Entity."""
    spec = pack.cdr
    raw = _hex_to_bytes(data, pack.name)
    if len(raw) < 4:  # ruling 18
        raise MalformedWire("the input is %d byte(s), shorter than the 4-byte header" % len(raw), format=pack.name)
    rep = spec.rep
    if raw[0] != rep[0] or (raw[1] & 0xFE) != (rep[1] & 0xFE):
        raise MalformedWire("the identifier %s is not that of representation %s"
                            % (raw[:2].hex(), rep.hex()), format=pack.name)
    rd = _Reader(pack, raw[4:], raw[1] & 1, limit)
    common = pack.common
    values = rd.lines(common)
    kind = None
    if pack.kinds:
        positions = [v for ln, v in zip(common, values) if ln.is_field or ln.is_const or ln.is_group]
        if all(w.holds(positions[w.pos - 1]) for w in spec.common_whens):
            for k in pack.kinds:
                if all(w.holds(positions[w.pos - 1]) for w in spec.kind_whens.get(k.name, ())):
                    kind = k
                    break
        if kind is None:
            rd.trailing()  # ruling 25: a structural check ranks above `no-kind`
            raise NoKind("the message matches no kind of the format", format=pack.name)
        lines = common + kind.lines
        values = values + rd.lines(kind.lines)
    else:
        lines = common
    rd.trailing()

    ent = Entity()
    if kind is not None:
        ent.kind = (pack.name, kind.name)
    failures = []
    _fill(pack, lines, values, ent.fields, ent.lists, failures, "")
    if failures:
        raise TransformDecodeFailure(
            "%d field(s) could not be decoded" % len(failures), format=pack.name, entity=ent, absent=failures
        )
    return ent


def _fill(pack, lines, values, fields, lists, failures, prefix):
    """The transforms of one scope over its raw values, with the rules the
    other wires follow (`Engine._decode_scope`): a key takes the value of its
    earliest line whose transform succeeds; a failed transform is an error
    only when no line of its key succeeds; a value with no entry in its
    line's table fails the decode, even after the key is settled."""
    settled = set()
    failed = []
    n2c = pack.native_to_cot
    for ln, v in zip(lines, values):
        if ln.is_field:
            key = ln.key
            done = key in settled
            if done and not via_may_fail(ln):
                continue
            try:
                value = ln.transform.decode(v)
            except ValueError as e:
                failed.append((key, ln.locator, str(e), False))
                continue
            if ln.via_dec is not None:
                try:
                    value = _via_decode(ln, value)
                except ValueError as e:
                    settled.add(key)
                    failed.append((key, ln.locator, str(e), True))
                    continue
            if done:
                continue
            settled.add(key)
            if n2c and key == "type" and value in n2c:
                value = n2c[value]
            fields[key] = value
    failures.extend(
        failure(prefix + k, loc, why, final) for k, loc, why, final in failed if final or k not in settled
    )
    for ln, v in zip(lines, values):
        if ln.is_group and ln.list not in lists:
            items = []
            for i, item_values in enumerate(v):
                it = Item()
                _fill(pack, ln.lines, item_values, it.fields, it.lists, failures, "%s%s[%d]." % (prefix, ln.list, i))
                items.append(it)
            lists[ln.list] = items


# --- encode ------------------------------------------------------------------------


class _Writer:
    def __init__(self, pack):
        self.pack = pack
        self.out = bytearray()
        rep = pack.cdr.rep
        self.order = "little" if rep[1] & 1 else "big"
        self.cdr2 = pack.cdr.version == 2

    def fail(self, msg, ln):
        return TransformEncodeFailure(msg, format=self.pack.name, locator=getattr(ln, "locator", None))

    def align(self, a):
        self.out.extend(bytes((-len(self.out)) % a))

    def put_uint(self, type_name, u):
        size, a1, a2, _ = TYPES[type_name]
        self.align(a2 if self.cdr2 else a1)
        self.out.extend((u & ((1 << (8 * size)) - 1)).to_bytes(size, self.order))

    def put_u32(self, u):
        self.align(4)
        self.out.extend(u.to_bytes(4, self.order))

    def put_value(self, type_name, v):
        """`v` as the transform returned it: an int, a float or string bytes."""
        cls = TYPES[type_name][3]
        if cls == "str":
            self.put_u32(len(v) + 1)
            self.out.extend(v)
            self.out.append(0)
        elif cls == "f":
            size = TYPES[type_name][0]
            fmt = ("<" if self.order == "little" else ">") + ("f" if size == 4 else "d")
            self.align(4 if self.cdr2 else size)
            self.out.extend(struct.pack(fmt, v))
        else:
            self.put_uint(type_name, v)

    def zero(self, type_name):
        if TYPES[type_name][3] == "str":
            self.put_value(type_name, b"")
        else:
            self.put_uint(type_name, 0)

    def lines(self, lines, fields, lists, defaults, overrides=None):
        pos = 0
        for ln in lines:
            over = None
            if overrides is not None and (ln.is_field or ln.is_const or ln.is_group):
                pos += 1
                over = overrides.get(pos)
            if ln.is_group:
                self.group(ln, lists.get(ln.list))
            elif ln.is_const:
                self.put_uint(ln.type, ln.value if over is None else over)
            elif over is not None:  # ruling 21: the `when` value, before any range check
                self.put_uint(ln.type, over)
            else:
                self.field(ln, fields, lists, defaults)

    def field(self, f, fields, lists, defaults):
        key = f.key
        w = f.with_key
        if w is not None and w not in fields and not lists.get(w):
            self.zero(f.type)  # 0.18: as a line whose key is absent, with no default
            return
        if key in fields:
            value = fields[key]
        elif key in defaults:
            value = defaults[key]
        else:
            self.zero(f.type)  # step 3 and ruling 16
            return
        try:
            c2n = self.pack.cot_to_native
            if c2n and key == "type" and value in c2n:
                value = c2n[value]
            if f.via_enc is not None:
                value = _via_encode(f, value)
            v = f.transform.encode(value)
        except (ValueError, TypeError, OverflowError) as e:
            raise self.fail("%s: %s" % (key, e), f)
        self.put_value(f.type, v)

    def group(self, g, items):
        if g.mode == "array":
            if items is None or len(items) != g.n:
                raise self.fail("list %s has %s item(s); array:%d takes exactly %d"
                                % (g.list, "no" if items is None else len(items), g.n, g.n), g)
        elif items is None:
            items = []  # ruling 6: an absent list writes a count of 0
        at = None
        if g.dheader:
            self.put_u32(0)
            at = len(self.out)
        if g.mode == "seq":
            if len(items) > 0xFFFFFFFF:
                raise self.fail("list %s has too many items for a uint32 count" % g.list, g)
            self.put_u32(len(items))
        defaults = {d.key: d.value for d in g.defaults}
        for it in items:
            self.lines(g.lines, it.fields, it.lists, defaults)
        if at is not None:
            n = len(self.out) - at
            if n > 0xFFFFFFFF:
                raise self.fail("list %s takes more bytes than a DHEADER holds" % g.list, g)
            self.out[at - 4:at] = n.to_bytes(4, self.order)


def encode(pack, entity, kind):
    """Entity -> lowercase hex text."""
    spec = pack.cdr
    overrides = {}
    for w in spec.common_whens:
        overrides.setdefault(w.pos, w.value)
    if kind is not None:
        mine = {}
        for w in spec.kind_whens.get(kind.name, ()):
            mine.setdefault(w.pos, w.value)
        overrides.update(mine)  # ruling 28: the kind's value
    wr = _Writer(pack)
    defaults = {d.key: d.value for d in pack.defaults}
    if kind is not None:
        defaults.update((d.key, d.value) for d in kind.defaults)
    wr.lines(pack.common, entity.fields, entity.lists, defaults, overrides)
    if kind is not None:
        wr.lines(kind.lines, entity.fields, entity.lists, defaults)
    p = (-len(wr.out)) % 4  # ruling 5
    wr.out.extend(bytes(p))
    return (spec.rep + bytes((0, p)) + bytes(wr.out)).hex()

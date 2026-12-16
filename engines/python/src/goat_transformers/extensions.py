"""Extension entries (spec/engine-spec.md, Version 0.62): the items of an
`extensions` container read and checked on decode, the entries an `extend`
line gives, and the check of every entry before an encode writes it."""

import math

from .errors import ExtensionInvalid, ExtensionTooLarge
from .packdef import EXT_KEY_RE, EXT_MAX, EXT_VALUE_KEY
from .transforms import JSON_TRANSFORMS, TRANSFORMS

MEMBERS = ("key", "type", "value", "unit", "source", "producer")
REQUIRED = ("key", "type", "value", "source", "producer")
_XML_WS = frozenset(" \t\r\n")
_INT_MIN = -(1 << 63)
_INT_MAX = (1 << 63) - 1


def _invalid(n, why, fmt, locator):
    return ExtensionInvalid("entry %d: %s" % (n, why), format=fmt, locator=locator)


def _large(n, why, fmt, locator):
    return ExtensionTooLarge("entry %d: %s" % (n, why), format=fmt, locator=locator)


def _nbytes(text):
    return len(text.encode("utf-8"))


def _check_rest(n, key, typ, unit, source, producer, text, fmt, locator):
    """The checks every item and entry shares, `extension-invalid` before
    `extension-too-large` (ruling 8). `text` is the text value or None."""
    if not EXT_KEY_RE.match(key) or _nbytes(key) > 48:
        raise _invalid(n, "key %r is not [a-z][a-z0-9_]* of at most 48 bytes" % key[:60], fmt, locator)
    if unit == "":
        raise _invalid(n, "an empty unit (ruling 9)", fmt, locator)
    if source == "":
        raise _invalid(n, "an empty source", fmt, locator)
    if producer == "":
        raise _invalid(n, "an empty producer", fmt, locator)
    if unit is not None and _nbytes(unit) > 32:
        raise _large(n, "a unit over 32 bytes", fmt, locator)
    if _nbytes(source) > 128:
        raise _large(n, "a source over 128 bytes", fmt, locator)
    if _nbytes(producer) > 64:
        raise _large(n, "a producer over 64 bytes", fmt, locator)
    if text is not None and _nbytes(text) > 256:
        raise _large(n, "a text value over 256 bytes", fmt, locator)


def _entry(key, typ, value, unit, source, producer):
    from .entity import Item

    item = Item()
    f = item.fields
    f["ext_key"] = key
    f["ext_type"] = typ
    f[EXT_VALUE_KEY[typ]] = value
    if unit is not None:
        f["ext_unit"] = unit
    f["ext_source"] = source
    f["ext_producer"] = producer
    return item


def _count(n, fmt, locator):
    if n > EXT_MAX:
        raise _large(n, "an entity holds at most %d entries" % EXT_MAX, fmt, locator)


def xml_items(pack, root, c):
    """-> the entries of the container of `c` under `root` (an `_El`), in
    wire order; [] when it is absent or has no items."""
    from .wire_xml import _find

    fmt = pack.name
    loc = c.locator
    el = _find(root, c.cpath)
    if el is None:
        return []
    children = el.children
    stray = set()  # the index of the item each piece of other text precedes
    if el.tpos is not None:
        for piece, at in zip(el.text, el.tpos):
            if any(ch not in _XML_WS for ch in piece):
                stray.add(at)
    if not children:
        if stray:
            raise _invalid(1, "text in the container", fmt, loc)
        return []
    out = []
    after_last = len(children) in stray
    for i, child in enumerate(children):
        n = i + 1
        _count(n, fmt, loc)
        if i in stray or (i == 0 and after_last):
            raise _invalid(n, "text in the container", fmt, loc)
        if child.name != "entry":
            raise _invalid(n, "a child element <%s>, not <entry>" % child.name[:40], fmt, loc)
        if child.children or "".join(child.text):
            raise _invalid(n, "an entry holds an element or text", fmt, loc)
        attrs = {}
        for name, value in child.attrs:
            if name not in MEMBERS:
                raise _invalid(n, "attribute %r" % name[:40], fmt, loc)
            attrs[name] = value
        for name in REQUIRED:
            if name not in attrs:
                raise _invalid(n, "no attribute %r" % name, fmt, loc)
        key, typ, raw = attrs["key"], attrs["type"], attrs["value"]
        if not EXT_KEY_RE.match(key) or _nbytes(key) > 48:
            raise _invalid(n, "key %r is not [a-z][a-z0-9_]* of at most 48 bytes" % key[:60], fmt, loc)
        if typ not in EXT_VALUE_KEY:
            raise _invalid(n, "type %r is not text, int or float" % typ[:40], fmt, loc)
        if typ == "text":
            value = raw
        else:
            try:
                value = TRANSFORMS[typ].decode(raw)
            except (ValueError, OverflowError) as e:
                raise _invalid(n, "value: %s" % e, fmt, loc)
        unit = attrs.get("unit")
        _check_rest(n, key, typ, unit, attrs["source"], attrs["producer"], value if typ == "text" else None,
                    fmt, loc)
        out.append(_entry(key, typ, value, unit, attrs["source"], attrs["producer"]))
    return out


def json_container(doc, c):
    """-> the container's value, or None when it is absent or `null`."""
    from .wire_json import MISSING, lookup

    value = lookup(doc, c.cpath)
    return None if value is MISSING else value


def json_numbers(value, out):
    """Add the id of every number in `value` to `out`: the container is read
    by the entries, not as residue (ruling 16)."""
    from .jsonio import Num  # a build without `json` and `geojson` leaves `jsonio` out (0.24)

    stack = [value]
    while stack:
        node = stack.pop()
        if isinstance(node, dict):
            stack.extend(node.values())
        elif isinstance(node, list):
            stack.extend(node)
        elif isinstance(node, Num):
            out.add(id(node))


def _json_str(v):
    from .jsonio import Num

    return isinstance(v, str) and not isinstance(v, Num)


def json_items(pack, doc, c):
    from .jsonio import Num

    fmt = pack.name
    loc = c.locator
    value = json_container(doc, c)
    if value is None:
        return []
    if not isinstance(value, list):
        raise _invalid(1, "the container is not an array", fmt, loc)
    out = []
    for i, item in enumerate(value):
        n = i + 1
        _count(n, fmt, loc)
        if not isinstance(item, dict):
            raise _invalid(n, "an item is not an object", fmt, loc)
        for name in item:
            if name not in MEMBERS:
                raise _invalid(n, "member %r" % name[:40], fmt, loc)
        for name in REQUIRED:
            if name not in item:
                raise _invalid(n, "no member %r" % name, fmt, loc)
        for name in ("key", "type", "source", "producer"):
            if not _json_str(item[name]):
                raise _invalid(n, "member %r is not a string" % name, fmt, loc)
        if "unit" in item and not _json_str(item["unit"]):
            raise _invalid(n, "member 'unit' is not a string", fmt, loc)
        key, typ, raw = item["key"], item["type"], item["value"]
        if not EXT_KEY_RE.match(key) or _nbytes(key) > 48:
            raise _invalid(n, "key %r is not [a-z][a-z0-9_]* of at most 48 bytes" % key[:60], fmt, loc)
        if typ not in EXT_VALUE_KEY:
            raise _invalid(n, "type %r is not text, int or float" % typ[:40], fmt, loc)
        if typ == "text":
            if not _json_str(raw):
                raise _invalid(n, "a text value is a JSON string", fmt, loc)
            value_ = raw
        else:
            if not isinstance(raw, Num):
                raise _invalid(n, "an %s value is a JSON number" % typ, fmt, loc)
            try:
                if math.isinf(float(raw)):
                    raise ValueError("number %s is outside the double range" % raw[:40])
                value_ = JSON_TRANSFORMS[typ].decode_json(str(raw))
            except (ValueError, OverflowError) as e:
                raise _invalid(n, "value: %s" % e, fmt, loc)
        unit = item.get("unit")
        _check_rest(n, key, typ, unit, item["source"], item["producer"], value_ if typ == "text" else None,
                    fmt, loc)
        out.append(_entry(str(key), typ, value_, None if unit is None else str(unit), str(item["source"]),
                          str(item["producer"])))
    return out


def extend_entries(pack, kind, got, first):
    """-> the entries of the `extend` lines that gave a value: `got` is
    [(Field, value)] in line order; `first` the number of entries before."""
    fmt = pack.name
    producer = "%s@%s" % (fmt, pack.version)
    out = []
    for n, (f, value) in enumerate(got, first + 1):
        ext = f.ext
        if kind is not None:
            source = "%s/%s/%s" % (fmt, kind.name, f.locator)
        else:
            source = "%s/%s" % (fmt, f.locator)
        _count(n, fmt, f.locator)
        if ext.ext_type == "text" and _nbytes(value) > 256:
            raise _large(n, "a text value over 256 bytes (ruling 14)", fmt, f.locator)
        out.append(_entry(ext.ext_key, ext.ext_type, value, ext.unit, source, producer))
    return out


_KEYS = frozenset(("ext_key", "ext_type", "ext_text", "ext_int", "ext_float", "ext_unit", "ext_source",
                   "ext_producer"))


def check_for_encode(pack, items, locator):
    """Each entry checked by the rules of Decode before any is written
    (0.62, Encode; rulings 5 and 9)."""
    fmt = pack.name
    for i, item in enumerate(items):
        n = i + 1
        _count(n, fmt, locator)
        f = item.fields
        if getattr(item, "lists", None):
            raise _invalid(n, "an entry holds a list", fmt, locator)
        for k in f:
            if k not in _KEYS:
                raise _invalid(n, "an entry holds the key %s" % k, fmt, locator)
        for k in ("ext_key", "ext_type", "ext_source", "ext_producer"):
            if not isinstance(f.get(k), str):
                raise _invalid(n, "no %s" % k, fmt, locator)
        if "ext_unit" in f and not isinstance(f["ext_unit"], str):
            raise _invalid(n, "ext_unit is not text", fmt, locator)
        key, typ = f["ext_key"], f["ext_type"]
        if not EXT_KEY_RE.match(key) or _nbytes(key) > 48:
            raise _invalid(n, "key %r is not [a-z][a-z0-9_]* of at most 48 bytes" % key[:60], fmt, locator)
        if typ not in EXT_VALUE_KEY:
            raise _invalid(n, "type %r is not text, int or float" % typ[:40], fmt, locator)
        vk = EXT_VALUE_KEY[typ]
        if vk not in f or any(other in f for other in EXT_VALUE_KEY.values() if other != vk):
            raise _invalid(n, "ext_type %s names the value key %s, which must be its only value" % (typ, vk),
                           fmt, locator)
        v = f[vk]
        if typ == "text":
            ok = isinstance(v, str)
        elif typ == "int":
            ok = isinstance(v, int) and not isinstance(v, bool) and _INT_MIN <= v <= _INT_MAX
        else:
            ok = isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)
        if not ok:
            raise _invalid(n, "the %s value %r" % (typ, v), fmt, locator)
        _check_rest(n, key, typ, f.get("ext_unit"), f["ext_source"], f["ext_producer"],
                    v if typ == "text" else None, fmt, locator)

// The `cdr` wire (engine-spec.md, "Version 0.61: the `cdr` wire"): one value
// of a final IDL struct in OMG CDR, XCDR version 1 or 2, as hex text. A
// 4-byte encapsulation header, then the lines in order, each value aligned
// from the byte after the header; sequences and arrays of structs as groups.
#include <cfloat>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

#include "codecs.hpp"
#include "transforms.hpp"

namespace goat_transformers::detail {

CdrType parse_cdr_type(const std::string& name) {
    static const struct {
        const char* name;
        CdrType t;
    } kTypes[] = {{"int8", CdrType::Int8},       {"uint8", CdrType::Uint8},     {"char8", CdrType::Char8},
                  {"octet", CdrType::Octet},     {"bool", CdrType::Bool},       {"int16", CdrType::Int16},
                  {"uint16", CdrType::Uint16},   {"int32", CdrType::Int32},     {"uint32", CdrType::Uint32},
                  {"int64", CdrType::Int64},     {"uint64", CdrType::Uint64},   {"float32", CdrType::Float32},
                  {"float64", CdrType::Float64}, {"enum8", CdrType::Enum8},     {"enum16", CdrType::Enum16},
                  {"enum32", CdrType::Enum32},   {"string", CdrType::String}};
    for (const auto& e : kTypes)
        if (name == e.name) return e.t;
    return CdrType::None;
}

// Every field option name (ruling 26, completed by ruling 32): those of 0.56
// and 0.64 also begin the options, to be refused after the file (ruling 31).
// `wrap` is not one: it follows the two numbers of `range`.
bool cdr_option_word(const std::string& token) {
    return token == "via" || token == "with" || token == "absent" || token == "optional" || token == "swap" ||
           token == "trim" || token == "stop" || token == "range" || token == "null" || token == "implicit" ||
           token == "unlisted";
}

namespace {

// The size of a value of the type: for a string, its length field.
std::size_t type_size(CdrType t) {
    switch (t) {
        case CdrType::Int8:
        case CdrType::Uint8:
        case CdrType::Char8:
        case CdrType::Octet:
        case CdrType::Bool:
        case CdrType::Enum8: return 1;
        case CdrType::Int16:
        case CdrType::Uint16:
        case CdrType::Enum16: return 2;
        case CdrType::Int64:
        case CdrType::Uint64:
        case CdrType::Float64: return 8;
        default: return 4;
    }
}

std::size_t type_align(const Pack& p, CdrType t) {
    const std::size_t n = type_size(t);
    return n == 8 && p.cdr_version == 2 ? 4 : n;
}

bool is_signed(CdrType t) {
    return t == CdrType::Int8 || t == CdrType::Int16 || t == CdrType::Int32 || t == CdrType::Int64 ||
           t == CdrType::Enum8 || t == CdrType::Enum16 || t == CdrType::Enum32;
}

bool is_float(CdrType t) { return t == CdrType::Float32 || t == CdrType::Float64; }

// The range of an integer type, as encode checks it (ruling 7).
void int_range(CdrType t, std::int64_t& lo, std::int64_t& hi) {
    const std::size_t n = type_size(t);
    if (t == CdrType::Bool) {
        lo = 0;
        hi = 1;
    } else if (t == CdrType::Uint64) {
        lo = 0;
        hi = std::numeric_limits<std::int64_t>::max();
    } else if (n == 8) {
        lo = std::numeric_limits<std::int64_t>::min();
        hi = std::numeric_limits<std::int64_t>::max();
    } else if (is_signed(t)) {
        hi = (std::int64_t{1} << (8 * n - 1)) - 1;
        lo = -hi - 1;
    } else {
        lo = 0;
        hi = (std::int64_t{1} << (8 * n)) - 1;
    }
}

bool parse_dec(const std::string& s, std::uint64_t& out) {
    if (s.empty()) return false;
    std::uint64_t v = 0;
    for (char c : s) {
        if (c < '0' || c > '9') return false;
        const std::uint64_t d = static_cast<std::uint64_t>(c - '0');
        if (v > (~std::uint64_t{0} - d) / 10) return false;
        v = v * 10 + d;
    }
    out = v;
    return true;
}

bool fits_size(std::uint64_t v, std::size_t n) { return n >= 8 || (v >> (8 * n)) == 0; }

[[noreturn]] void bad(const Pack& p, std::size_t line, const std::string& locator, const std::string& why) {
    throw Error(ErrorKind::BadDirective, p.format, locator, p.source + ":" + std::to_string(line) + ": " + why);
}

// The wire lines of a scope: `field`, `const` and `group`, in line order.
std::vector<LineRef> wire_lines(const std::vector<LineRef>& lines) {
    std::vector<LineRef> out;
    for (const auto& l : lines)
        if (l.field || l.konst || l.group) out.push_back(l);
    return out;
}

void check_consts(const Pack& p, std::vector<WhenLine>& consts) {
    for (auto& w : consts) {
        w.cdr_type = parse_cdr_type(w.locator);
        if (w.cdr_type == CdrType::None) bad(p, w.line, w.locator, "'" + w.locator + "' is not a type of wire cdr");
        if (w.cdr_type == CdrType::String || is_float(w.cdr_type))
            bad(p, w.line, w.locator, "'const' takes an integer type or bool, not " + w.locator);
        if (!parse_dec(w.value, w.number))
            bad(p, w.line, w.locator, "'const' value '" + w.value + "' is not an unsigned decimal integer");
        if (w.cdr_type == CdrType::Bool ? w.number > 1 : !fits_size(w.number, type_size(w.cdr_type)))
            bad(p, w.line, w.locator, "'const' value " + w.value + " does not fit " + w.locator);
    }
}

void check_groups(const Pack& p, std::vector<GroupLine>& groups) {
    for (auto& g : groups) {
        if (g.locator == "seq") {
            g.cdr_array = false;
        } else if (g.locator.compare(0, 6, "array:") == 0 && parse_dec(g.locator.substr(6), g.cdr_n) &&
                   g.locator.substr(6).find_first_not_of("0123456789") == std::string::npos) {
            g.cdr_array = true;
            if (g.cdr_n == 0) bad(p, g.line, g.locator, "'array:0' is not an array (ruling 14)");
        } else {
            bad(p, g.line, g.locator, "a group on wire cdr is 'seq' or 'array:<n>', not '" + g.locator + "'");
        }
        if (g.fields.empty() && g.consts.empty() && g.groups.empty())
            bad(p, g.line, g.locator, "the group '" + g.list + "' has no wire line in its body");
        check_consts(p, g.consts);
        check_groups(p, g.groups);
        // Ruling 8: a body is primitive when its only wire line is one field of
        // a type other than string and enum.
        const bool primitive = g.fields.size() == 1 && g.consts.empty() && g.groups.empty() &&
                               g.fields[0].cdr_type != CdrType::String && g.fields[0].cdr_type != CdrType::Enum8 &&
                               g.fields[0].cdr_type != CdrType::Enum16 && g.fields[0].cdr_type != CdrType::Enum32;
        g.cdr_dheader = p.cdr_version == 2 && !primitive;
    }
}

void check_when(const Pack& p, const std::vector<LineRef>& common, WhenLine& w) {
    std::uint64_t n = 0;
    if (!parse_dec(w.locator, n) || n == 0 || n > common.size())
        bad(p, w.line, w.locator,
            "'when " + w.locator + "' does not name a line of the common scope (1 to " +
                std::to_string(common.size()) + ")");
    const LineRef& l = common[static_cast<std::size_t>(n - 1)];
    if (l.group) bad(p, w.line, w.locator, "'when " + w.locator + "' names a group");
    const CdrType t = l.field ? l.field->cdr_type : l.konst->cdr_type;
    if (t == CdrType::String || is_float(t))
        bad(p, w.line, w.locator, "'when " + w.locator + "' names a string or a float line");
    std::string why;
    if (!parse_when_numbers(w.value, static_cast<std::uint32_t>(8 * type_size(t)), w.ranges, why))
        bad(p, w.line, w.locator, "'when' " + why);
    w.number = w.ranges.front().first;
    w.cdr_type = t;
    w.cdr_index = static_cast<std::size_t>(n - 1);
}

}  // namespace

void check_cdr_pack(Pack& p) {
    check_consts(p, p.consts);
    check_groups(p, p.groups);
    for (auto& k : p.kinds) {
        check_consts(p, k.consts);
        check_groups(p, k.groups);
    }
    const std::vector<LineRef> common = wire_lines(active_lines(p, nullptr));
    for (auto& w : p.whens) check_when(p, common, w);
    for (auto& k : p.kinds)
        for (auto& w : k.whens) check_when(p, common, w);
}

// ---------------------------------------------------------------- decode

namespace {

struct Reader {
    const Pack& p;
    const std::string& d;
    std::size_t pos = 4;
    bool le = false;

    [[noreturn]] void short_input(const std::string& what) const {
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    "the input ends inside " + what + " at offset " + std::to_string(pos - 4));
    }
    std::size_t left() const { return d.size() - pos; }
    void align(std::size_t a, const std::string& what) {
        const std::size_t off = pos - 4;
        const std::size_t pad = (a - off % a) % a;
        if (pad > left()) short_input(what);
        pos += pad;
    }
    std::uint64_t raw(std::size_t n, const std::string& what) {
        if (n > left()) short_input(what);
        std::uint64_t v = 0;
        for (std::size_t k = 0; k < n; ++k) {
            const std::uint64_t b = static_cast<unsigned char>(d[pos + k]);
            v |= le ? b << (8 * k) : b << (8 * (n - 1 - k));
        }
        pos += n;
        return v;
    }
    std::uint64_t value(CdrType t, const std::string& what) {
        align(type_align(p, t), what);
        return raw(type_size(t), what);
    }
};

// A field's value from its raw bits; throws std::invalid_argument (transform-decode).
Value field_value(const FieldLine& f, std::uint64_t raw) {
    const CdrType t = f.cdr_type;
    if (t == CdrType::Float32) {
        const std::uint32_t u = static_cast<std::uint32_t>(raw);
        float fl;
        std::memcpy(&fl, &u, sizeof(fl));
        if (!std::isfinite(fl)) throw std::invalid_argument("the wire holds infinity or not-a-number");
        return Value::of_float(static_cast<double>(fl));
    }
    if (t == CdrType::Float64) {
        double db;
        std::memcpy(&db, &raw, sizeof(db));
        if (!std::isfinite(db)) throw std::invalid_argument("the wire holds infinity or not-a-number");
        return Value::of_float(db);
    }
    if (t == CdrType::Bool && raw > 1)
        throw std::invalid_argument("a bool is 0 or 1, not " + std::to_string(raw));
    const std::size_t n = type_size(t);
    std::int64_t v;
    if (is_signed(t) && n < 8) {
        const std::uint64_t sign = std::uint64_t{1} << (8 * n - 1);
        v = static_cast<std::int64_t>(raw & (sign - 1)) - static_cast<std::int64_t>(raw & sign);
    } else if (is_signed(t)) {
        v = static_cast<std::int64_t>(raw);
    } else {
        if (raw > static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max()))
            throw std::invalid_argument("a uint64 above 2^63-1: " + std::to_string(raw));
        v = static_cast<std::int64_t>(raw);
    }
    if (f.transform == Transform::Uscale || f.transform == Transform::Sscale) return decode_uper_int(f, v);
    return Value::of_int(v);
}

struct ScopeReader {
    const Pack& p;
    Reader& r;

    // The lines of one scope; `raws` (the common lines) receives the raw value
    // of each wire line that has one, by its index among the wire lines.
    void lines(const std::vector<LineRef>& ls, Decoder& d, std::vector<std::uint64_t>* raws) {
        for (const auto& l : ls) {
            if (!l.field && !l.konst && !l.group) continue;
            std::uint64_t raw = 0;
            if (l.group) {
                group(*l.group, d.out);
            } else if (l.konst) {
                raw = r.value(l.konst->cdr_type, "a const");  // not checked (ruling 12)
            } else {
                raw = field(*l.field, d);
            }
            if (raws) raws->push_back(raw);
        }
    }

    std::uint64_t field(const FieldLine& f, Decoder& d) {
        if (f.cdr_type == CdrType::String) {
            const std::uint64_t len = r.value(CdrType::Uint32, "a string length");
            if (len == 0)
                throw Error(ErrorKind::MalformedWire, p.format, f.locator,
                            "a string length of 0 at offset " + std::to_string(r.pos - 8));
            if (len > r.left()) r.short_input("a string");
            const std::string bytes = r.d.substr(r.pos, static_cast<std::size_t>(len));
            r.pos += static_cast<std::size_t>(len);
            if (bytes.back() != '\0')
                throw Error(ErrorKind::MalformedWire, p.format, f.locator,
                            "a string whose last byte is not 0, ending at offset " + std::to_string(r.pos - 4));
            if (!d.wants(f)) return 0;
            const std::string text = bytes.substr(0, bytes.size() - 1);
            if (text.find('\0') != std::string::npos) d.fail(f, "a NUL before the last byte of the string");
            else if (!utf8_is_valid(text)) d.fail(f, "the string is not UTF-8");
            else d.put(f, Value::of_string(text));
            return 0;
        }
        const std::uint64_t raw = r.value(f.cdr_type, "a value");
        if (!d.wants(f)) return raw;
        try {
            d.put(f, field_value(f, raw));
        } catch (const std::invalid_argument& ex) {
            d.fail(f, ex.what());
        }
        return raw;
    }

    void group(const GroupLine& g, Item& out) {
        std::uint64_t dheader = 0;
        std::size_t start = 0;
        if (g.cdr_dheader) {
            dheader = r.value(CdrType::Uint32, "a DHEADER");
            start = r.pos;
        }
        std::uint64_t n = g.cdr_n;
        if (!g.cdr_array) n = r.value(CdrType::Uint32, "a count");
        // At least one byte per element, before any memory is taken (step 4, ruling 14).
        if (n > r.left())
            throw Error(ErrorKind::MalformedWire, p.format, g.locator,
                        "the group '" + g.list + "' holds " + std::to_string(n) + " elements and " +
                            std::to_string(r.left()) + " bytes are left");
        take_items(p, g.list, n);
        std::vector<Item> items;
        items.reserve(static_cast<std::size_t>(n));
        const std::vector<LineRef> body = group_lines(g);
        for (std::uint64_t k = 0; k < n; ++k) {
            items.emplace_back();
            Decoder di(p, items.back());
            lines(body, di, nullptr);
            di.finish();
        }
        if (g.cdr_dheader && r.pos - start != dheader)
            throw Error(ErrorKind::MalformedWire, p.format, g.locator,
                        "the DHEADER of the group '" + g.list + "' holds " + std::to_string(dheader) +
                            " and the collection takes " + std::to_string(r.pos - start) + " bytes");
        out.lists[g.list] = std::move(items);
    }
};

// Step 2: at most 3 bytes remain, each zero.
void check_trailing(const Reader& r) {
    if (r.left() > 3)
        throw Error(ErrorKind::MalformedWire, r.p.format, "",
                    std::to_string(r.left()) + " bytes remain after the last line; at most 3 may");
    for (std::size_t k = r.pos; k < r.d.size(); ++k)
        if (r.d[k] != '\0')
            throw Error(ErrorKind::MalformedWire, r.p.format, "", "a byte after the last line is not zero");
}

bool when_holds(const WhenLine& w, const std::vector<std::uint64_t>& raws) {
    return w.cdr_index < raws.size() && w.holds_number(raws[w.cdr_index]);
}

}  // namespace

Entity decode_cdr(const Pack& p, const std::string& bytes) {
    const std::string data = hex_to_bytes(p, bytes);
    if (data.size() < 4)
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    "the input holds " + std::to_string(data.size()) + " bytes, fewer than the 4 of the header");
    const unsigned b0 = static_cast<unsigned char>(data[0]), b1 = static_cast<unsigned char>(data[1]);
    const unsigned r0 = p.cdr_representation >> 8, r1 = p.cdr_representation & 0xFFu;
    if (b0 != r0 || (b1 & 0xFEu) != (r1 & 0xFEu))
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    "the representation identifier " + bytes_to_hex(data.substr(0, 2)) + " is not that of the pack");
    Reader r{p, data};
    r.le = (b1 & 1u) != 0;
    ScopeReader sr{p, r};

    Entity e;
    Decoder d(p, e);
    std::vector<std::uint64_t> raws;
    sr.lines(active_lines(p, nullptr), d, &raws);

    const Kind* kind = nullptr;
    if (!p.kinds.empty()) {
        bool common = true;
        for (const auto& w : p.whens) common = common && when_holds(w, raws);
        if (common)
            for (const auto& k : p.kinds) {
                bool all = true;
                for (const auto& w : k.whens) all = all && when_holds(w, raws);
                if (all) {
                    kind = &k;
                    break;
                }
            }
        if (!kind) {
            // Ruling 25: the structural checks rank above no-kind; no kind line is read.
            check_trailing(r);
            d.finish();
            throw Error(ErrorKind::NoKind, p.format, "", "the message matches no kind");
        }
        const Pack none;  // the kind's own lines, in line order
        sr.lines(active_lines(none, kind), d, nullptr);
    }
    check_trailing(r);
    d.finish();
    if (kind) e.kind = {p.format, kind->name};
    return e;
}

// ---------------------------------------------------------------- encode

namespace {

struct Writer {
    const Pack& p;
    std::string out;
    bool le = false;

    void align(std::size_t a) {
        const std::size_t off = out.size() - 4;
        out.append((a - off % a) % a, '\0');
    }
    void raw(std::uint64_t v, std::size_t n) {
        for (std::size_t k = 0; k < n; ++k) {
            const std::size_t shift = le ? 8 * k : 8 * (n - 1 - k);
            out += static_cast<char>((v >> shift) & 0xFFu);
        }
    }
    void value(CdrType t, std::uint64_t v) {
        align(type_align(p, t));
        raw(v, type_size(t));
    }
    void patch_u32(std::size_t at, std::uint64_t v) {
        for (std::size_t k = 0; k < 4; ++k) {
            const std::size_t shift = le ? 8 * k : 8 * (3 - k);
            out[at + k] = static_cast<char>((v >> shift) & 0xFFu);
        }
    }
};

[[noreturn]] void refuse(const Pack& p, const FieldLine& f, const std::string& why) {
    throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + why);
}

// The raw bits of a field's model value (a number type).
std::uint64_t encode_number(const Pack& p, const FieldLine& f, const Value& v) {
    const CdrType t = f.cdr_type;
    try {
        if (t == CdrType::Float32 || t == CdrType::Float64) {
            const double db = model_double(v);
            if (!std::isfinite(db)) refuse(p, f, "a float that is not finite");
            if (t == CdrType::Float64) {
                std::uint64_t u = 0;
                std::memcpy(&u, &db, sizeof(db));
                return u;
            }
            if (std::fabs(db) > static_cast<double>(FLT_MAX)) refuse(p, f, "outside the range of float32");
            const float fl = static_cast<float>(db);
            std::uint32_t u = 0;
            std::memcpy(&u, &fl, sizeof(fl));
            return u;
        }
        std::int64_t n = 0;
        if (f.transform == Transform::Uscale || f.transform == Transform::Sscale) n = encode_uper_int(f, v);
        else n = model_int(v);
        std::int64_t lo = 0, hi = 0;
        int_range(t, lo, hi);
        if (n < lo || n > hi)
            refuse(p, f, "the value " + std::to_string(n) + " is outside the range of " + f.locator);
        const std::size_t size = type_size(t);
        const std::uint64_t u = static_cast<std::uint64_t>(n);
        return size >= 8 ? u : u & ((std::uint64_t{1} << (8 * size)) - 1);
    } catch (const std::invalid_argument& ex) {
        refuse(p, f, ex.what());
    }
}

struct ScopeWriter {
    const Pack& p;
    Writer& w;

    // `over` (the common lines): the `when` value written over each wire line, by index.
    void lines(const std::vector<LineRef>& ls, const EncodeSource& src,
               const std::vector<std::pair<bool, std::uint64_t>>* over) {
        std::size_t index = 0;
        for (const auto& l : ls) {
            if (!l.field && !l.konst && !l.group) continue;
            const bool forced = over && index < over->size() && (*over)[index].first;
            const std::uint64_t forced_value = forced ? (*over)[index].second : 0;
            ++index;
            if (l.group) {
                group(*l.group, src);
            } else if (l.konst) {
                w.value(l.konst->cdr_type, forced ? forced_value : l.konst->number);
            } else if (forced) {
                w.value(l.field->cdr_type, forced_value);  // ruling 21: the key's value is not encoded
            } else {
                field(*l.field, src);
            }
        }
    }

    void field(const FieldLine& f, const EncodeSource& src) {
        Value v;
        const bool present = !src.suppressed(f) && src.value(f, v);
        if (f.cdr_type == CdrType::String) {
            std::string text;
            if (present) {
                if (v.kind != Value::Kind::String) refuse(p, f, "the value is not text");
                text = v.s;
                if (text.find('\0') != std::string::npos) refuse(p, f, "the text holds U+0000");
            }
            if (text.size() >= 0xFFFFFFFFu) refuse(p, f, "the text is too long for a cdr string");
            w.value(CdrType::Uint32, text.size() + 1);
            w.out += text;
            w.out += '\0';
            return;
        }
        w.value(f.cdr_type, present ? encode_number(p, f, v) : 0);
    }

    void group(const GroupLine& g, const EncodeSource& src) {
        static const std::vector<Item> none;
        const std::vector<Item>* items = src.list(g);
        if (g.cdr_array) {
            if (!items)
                throw Error(ErrorKind::TransformEncode, p.format, g.locator,
                            "the list '" + g.list + "' of an array is absent");
            if (items->size() != g.cdr_n)
                throw Error(ErrorKind::TransformEncode, p.format, g.locator,
                            "the list '" + g.list + "' holds " + std::to_string(items->size()) +
                                " items and the array " + std::to_string(g.cdr_n));
        }
        if (!items) items = &none;  // ruling 6: an absent seq writes a count of 0
        std::size_t at = 0;
        if (g.cdr_dheader) {
            w.value(CdrType::Uint32, 0);
            at = w.out.size() - 4;
        }
        if (!g.cdr_array) w.value(CdrType::Uint32, items->size());
        const std::vector<LineRef> body = group_lines(g);
        for (const Item& item : *items) lines(body, EncodeSource(p, g, item), nullptr);
        if (g.cdr_dheader) w.patch_u32(at, w.out.size() - at - 4);
    }
};

}  // namespace

std::string encode_cdr(const Pack& p, const Entity& e) {
    const Kind* kind = select_encode_kind(p, e);
    Writer w{p, std::string()};
    w.le = (p.cdr_representation & 1u) != 0;
    w.out += static_cast<char>(p.cdr_representation >> 8);
    w.out += static_cast<char>(p.cdr_representation & 0xFFu);
    w.out += '\0';
    w.out += '\0';

    // The `when` values over the common lines: the common ones, then the
    // kind's, which win (ruling 28); a list or a range writes its first value.
    const std::vector<LineRef> common = active_lines(p, nullptr);
    std::vector<std::pair<bool, std::uint64_t>> over(common.size(), {false, 0});
    for (const auto& wl : p.whens) over[wl.cdr_index] = {true, wl.number};
    if (kind)
        for (const auto& wl : kind->whens) over[wl.cdr_index] = {true, wl.number};

    ScopeWriter sw{p, w};
    const EncodeSource src(p, kind, e);
    sw.lines(common, src, &over);
    if (kind) {
        const Pack none;
        sw.lines(active_lines(none, kind), src, nullptr);
    }
    // Ruling 5: zero bytes to a multiple of 4 after the header; `p` says how many.
    const std::size_t pad = (4 - (w.out.size() - 4) % 4) % 4;
    w.out.append(pad, '\0');
    w.out[3] = static_cast<char>(pad);
    return bytes_to_hex(w.out);
}

}  // namespace goat_transformers::detail

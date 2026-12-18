// xml, geojson and bits wire codecs, and the steps every codec shares
// (engine-spec.md: Locators, Residue, Type mapping, Canonicalisation; v0.2 bits
// wire; v0.5 message kinds, bit order, fields past their word; v0.6 constants,
// defaults, value tables, field options, a root per kind).
#include "codecs.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <memory>
#include <stdexcept>
#include <unordered_map>
#include <unordered_set>

#include "extensions.hpp"
#include "json.hpp"
#include "sequential.hpp"
#include "transforms.hpp"
#include "util.hpp"
#include "wires.hpp"
#include "xml.hpp"

namespace goat_transformers::detail {

// ---------------------------------------------------------------- locators

namespace {
std::vector<std::string> split(const std::string& s, char sep) {
    std::vector<std::string> out;
    std::size_t st = 0;
    for (;;) {
        std::size_t e = s.find(sep, st);
        out.push_back(s.substr(st, e == std::string::npos ? std::string::npos : e - st));
        if (e == std::string::npos) return out;
        st = e + 1;
    }
}
}  // namespace

bool parse_xml_locator(const std::string& loc, XmlLocator& out) {
    if (loc.empty()) return false;
    std::vector<std::string> segs = split(loc, '/');
    for (const auto& s : segs)
        if (s.empty()) return false;
    XmlLocator r;
    const std::string& last = segs.back();
    if (last[0] == '@') {
        if (last.size() < 2) return false;
        r.kind = XmlLocator::Kind::Attr;
        r.name = last.substr(1);
        segs.pop_back();
    } else if (last == "#text") {
        r.kind = XmlLocator::Kind::Text;
        segs.pop_back();
    } else {
        r.kind = XmlLocator::Kind::Element;
    }
    for (const auto& s : segs)
        if (s[0] == '@' || s[0] == '#') return false;
    r.path = std::move(segs);
    out = std::move(r);
    return true;
}

bool parse_geo_locator(const std::string& loc, GeoLocator& out) {
    static const std::string props = "properties.";
    GeoLocator r;
    if (loc == "geometry.lon") r.kind = GeoLocator::Kind::Lon;
    else if (loc == "geometry.lat") r.kind = GeoLocator::Kind::Lat;
    else if (loc == "geometry.alt") r.kind = GeoLocator::Kind::Alt;
    else if (loc.compare(0, props.size(), props) == 0) {
        if (loc.size() == props.size()) return false;
        r.kind = GeoLocator::Kind::Property;
        r.name = loc.substr(props.size());
    } else {
        if (loc.empty() || loc == "type" || loc == "geometry" || loc == "properties" ||
            loc.compare(0, 9, "geometry.") == 0)
            return false;
        r.kind = GeoLocator::Kind::Member;
        r.name = loc;
    }
    out = std::move(r);
    return true;
}

bool parse_bits_locator(const std::string& loc, BitsLocator& out) {
    std::vector<std::string> segs = split(loc, ':');
    if (segs.size() != 3) return false;
    std::uint64_t vals[3];
    for (int k = 0; k < 3; ++k) {
        const std::string& s = segs[k];
        if (s.empty()) return false;
        std::uint64_t v = 0;
        for (char c : s) {
            if (c < '0' || c > '9') return false;
            v = v * 10 + static_cast<std::uint64_t>(c - '0');
            if (v > 0xFFFFFFFFull) return false;  // keep word/pos/len in uint32 range
        }
        vals[k] = v;
    }
    BitsLocator r;
    r.word = static_cast<std::uint32_t>(vals[0]);
    r.pos = static_cast<std::uint32_t>(vals[1]);
    r.len = static_cast<std::uint32_t>(vals[2]);
    out = r;
    return true;
}

bool parse_bits_group_locator(const std::string& loc, std::uint32_t& word, std::uint32_t& pos) {
    BitsLocator b;
    if (loc.empty() || loc.back() == ':' || !parse_bits_locator(loc + ":0", b)) return false;
    word = b.word;
    pos = b.pos;
    return true;
}

bool valid_locator(Wire w, const std::string& loc, bool allow_element) {
    if (w == Wire::Xml) {
        XmlLocator x;
        if (!parse_xml_locator(loc, x)) return false;
        return allow_element || x.kind != XmlLocator::Kind::Element;
    }
    if (w == Wire::GeoJson) {
        GeoLocator g;
        return parse_geo_locator(loc, g);
    }
    if (w == Wire::Bits) {
        BitsLocator b;
        return parse_bits_locator(loc, b);
    }
    if (w == Wire::Json) {
        std::vector<std::string> path;
        return parse_json_locator(loc, path);
    }
    ProtobufLocator pb;
    return parse_protobuf_locator(loc, pb);
}

// The protobuf locator: its form is a line check (0.11 ruling 5a) of every build.
bool parse_protobuf_locator(const std::string& loc, ProtobufLocator& out) {
    if (loc.empty()) return false;
    ProtobufLocator r;
    std::uint64_t v = 0;
    bool have_digit = false;
    for (std::size_t i = 0; i <= loc.size(); ++i) {
        const char c = i < loc.size() ? loc[i] : '.';  // a virtual '.' flushes the last segment
        if (c == '.') {
            if (!have_digit) return false;                 // empty path segment
            if (v < 1 || v > 536870911ull) return false;   // field number 1..2^29-1
            r.path.push_back(static_cast<std::uint32_t>(v));
            v = 0;
            have_digit = false;
            continue;
        }
        if (c < '0' || c > '9') return false;
        v = v * 10 + static_cast<std::uint64_t>(c - '0');
        if (v > 536870911ull) return false;
        have_digit = true;
    }
    out = std::move(r);
    return true;
}

// v0.13: a tlv tag, here because `checksum sum16 <tag>` is read on every wire
// and refused on another wire after the file (0.24: a build without tlv reads
// it the same).
bool parse_tlv_tag(const std::string& text, std::uint32_t& out) {
    constexpr std::uint64_t kBerOidMax = (1u << 28) - 1;
    if (text.empty() || text.size() > 9) return false;
    if (text.size() > 1 && text[0] == '0') return false;
    std::uint64_t v = 0;
    for (char c : text) {
        if (c < '0' || c > '9') return false;
        v = v * 10 + static_cast<std::uint64_t>(c - '0');
    }
    if (v > kBerOidMax) return false;
    out = static_cast<std::uint32_t>(v);
    return true;
}

bool parse_json_locator(const std::string& loc, std::vector<std::string>& path) {
    if (loc.empty()) return false;
    std::vector<std::string> segs = split(loc, '.');
    for (const auto& s : segs)
        if (s.empty()) return false;
    path = std::move(segs);
    return true;
}

// ---------------------------------------------------------------- shared steps

namespace {
// One scope's lines merged in line order.
void merge_lines(std::vector<LineRef>& out, const std::vector<FieldLine>& fields, const std::vector<WhenLine>* whens,
                 const std::vector<WhenLine>& consts, const std::vector<GroupLine>& groups) {
    std::size_t fi = 0, wi = 0, ci = 0, gi = 0;
    const std::size_t none = static_cast<std::size_t>(-1);
    const std::size_t nwhens = whens ? whens->size() : 0;
    for (;;) {
        const std::size_t fl = fi < fields.size() ? fields[fi].line : none;
        const std::size_t wl = wi < nwhens ? (*whens)[wi].line : none;
        const std::size_t cl = ci < consts.size() ? consts[ci].line : none;
        const std::size_t gl = gi < groups.size() ? groups[gi].line : none;
        if (fl == none && wl == none && cl == none && gl == none) break;
        LineRef r;
        if (fl <= wl && fl <= cl && fl <= gl) r.field = &fields[fi++];
        else if (wl <= cl && wl <= gl) r.when = &(*whens)[wi++];
        else if (cl <= gl) r.konst = &consts[ci++];
        else r.group = &groups[gi++];
        out.push_back(r);
    }
}
}  // namespace

std::vector<LineRef> active_lines(const Pack& p, const Kind* kind) {
    std::vector<LineRef> out;
    out.reserve(p.fields.size() + p.whens.size() + p.consts.size() + p.groups.size() +
                (kind ? kind->fields.size() + kind->whens.size() + kind->consts.size() + kind->groups.size() : 0));
    merge_lines(out, p.fields, &p.whens, p.consts, p.groups);
    if (kind) merge_lines(out, kind->fields, &kind->whens, kind->consts, kind->groups);
    return out;
}

std::vector<LineRef> group_lines(const GroupLine& g) {
    std::vector<LineRef> out;
    out.reserve(g.fields.size() + g.consts.size() + g.groups.size());
    merge_lines(out, g.fields, nullptr, g.consts, g.groups);
    return out;
}

const Kind* select_encode_kind(const Pack& p, const Entity& e) {
    if (p.kinds.empty()) return nullptr;
    if (e.kind.first == p.format) {
        if (const PackPlan* plan = plan_of(p)) {
            auto it = plan->kind_by_name.find(e.kind.second);
            if (it != plan->kind_by_name.end()) return &p.kinds[it->second];
        } else {
            for (const auto& k : p.kinds)
                if (k.name == e.kind.second) return &k;
        }
        throw Error(ErrorKind::NoKind, p.format, "", "the entity names kind '" + e.kind.second +
                                                         "', which the format does not define");
    }
    for (const auto& k : p.kinds)
        if (requires_hold(k.requires_terms, k.requires_keys, e)) return &k;
    throw Error(ErrorKind::NoKind, p.format, "", "the entity has the 'requires' keys of no kind");
}

// ---- kind selection (Version 0.20)

bool split_value_list(const std::string& text, std::vector<std::string>& out) {
    out.clear();
    std::size_t from = 0;
    for (;;) {
        const std::size_t comma = text.find(',', from);
        std::string item = text.substr(from, comma == std::string::npos ? std::string::npos : comma - from);
        if (item.empty() && comma != std::string::npos) return false;
        if (item.empty() && !out.empty()) return false;  // `a,`
        out.push_back(std::move(item));
        if (comma == std::string::npos) return true;
        from = comma + 1;
    }
}

namespace {
bool digits_u64(const std::string& s, std::uint64_t& out) {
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
}  // namespace

bool parse_when_numbers(const std::string& text, std::uint32_t len,
                        std::vector<std::pair<std::uint64_t, std::uint64_t>>& out, std::string& why) {
    out.clear();
    std::vector<std::string> items;
    if (!split_value_list(text, items) || (items.size() == 1 && items[0].empty())) {
        why = "the value list '" + text + "' has an empty value";
        return false;
    }
    auto fits = [&](std::uint64_t v) { return len >= 64 || (v >> len) == 0; };
    for (const auto& item : items) {
        std::uint64_t lo = 0, hi = 0;
        const std::size_t dots = item.find("..");
        bool ok;
        if (dots == std::string::npos) {
            ok = digits_u64(item, lo);
            hi = lo;
        } else {
            ok = digits_u64(item.substr(0, dots), lo) && digits_u64(item.substr(dots + 2), hi);
        }
        if (!ok) {
            why = "'" + item + "' is not an unsigned decimal integer or a range <lo>..<hi>";
            return false;
        }
        if (lo > hi) {
            why = "the range '" + item + "' has its low end above its high end";
            return false;
        }
        if (!fits(lo) || !fits(hi)) {
            why = "the value '" + item + "' does not fit " + std::to_string(len) + " bits";
            return false;
        }
        out.emplace_back(lo, hi);
    }
    return true;
}

bool canonical_value_text(const std::string& text, KeyType type, std::string& out) {
    switch (type) {
        case KeyType::String: out = text; return true;
        case KeyType::Int: {
            const std::size_t from = !text.empty() && text[0] == '-' ? 1 : 0;
            if (from >= text.size()) return false;
            for (std::size_t i = from; i < text.size(); ++i)
                if (text[i] < '0' || text[i] > '9') return false;
            std::int64_t n;
            if (!parse_int(text, n)) return false;
            out = std::to_string(n);
            return true;
        }
        case KeyType::Float: {
            // As a JSON number: -?digits[.digits][e[+-]digits] (ruling 24).
            std::size_t i = !text.empty() && text[0] == '-' ? 1 : 0;
            auto digits = [&]() {
                const std::size_t from = i;
                while (i < text.size() && text[i] >= '0' && text[i] <= '9') ++i;
                return i > from;
            };
            if (!digits()) return false;
            if (i < text.size() && text[i] == '.') {
                ++i;
                if (!digits()) return false;
            }
            if (i < text.size() && (text[i] == 'e' || text[i] == 'E')) {
                ++i;
                if (i < text.size() && (text[i] == '+' || text[i] == '-')) ++i;
                if (!digits()) return false;
            }
            if (i != text.size()) return false;
            try {
                out = value_canonical_text(read_as(text, type, true));
            } catch (const std::invalid_argument&) {
                return false;
            }
            return true;
        }
    }
    return false;
}

bool parse_requires_term(const std::string& token, std::size_t line, RequiresTerm& out, std::string& why) {
    out = RequiresTerm();
    out.line = line;
    const std::size_t eq = token.find('=');
    if (eq == std::string::npos) {
        out.key = token;
        return true;
    }
    out.key = token.substr(0, eq);
    out.has_values = true;
    const std::string rest = token.substr(eq + 1);
    if (out.key.empty() || rest.empty()) {
        why = "the 'requires' term '" + token + "' needs a key before '=' and a value after it";
        return false;
    }
    if (!split_value_list(rest, out.values)) {
        why = "the 'requires' term '" + token + "' has an empty value in its list";
        return false;
    }
    return true;
}

bool requires_hold(const std::vector<RequiresTerm>& terms, const std::vector<std::string>& keys, const Item& e) {
    auto plain = [&](const std::string& key) {
        if (e.fields.count(key)) return true;
        // `requires <list>` holds when the list is present and has at least one item (0.7).
        auto list = e.lists.find(key);
        return list != e.lists.end() && !list->second.empty();
    };
    if (terms.empty()) {
        for (const auto& key : keys)
            if (!plain(key)) return false;
        return true;
    }
    for (const auto& t : terms) {
        if (!t.has_values) {
            if (!plain(t.key)) return false;
            continue;
        }
        auto it = e.fields.find(t.key);
        if (it == e.fields.end()) return false;
        std::string text;
        try {
            text = value_canonical_text(it->second);
        } catch (const std::invalid_argument&) {
            return false;
        }
        if (std::find(t.canon.begin(), t.canon.end(), text) == t.canon.end()) return false;
    }
    return true;
}

// ---- value tables

namespace {

// 0.11 ruling 2c: a table entry is an integer when 2a accepts it.
bool integer_text(const std::string& s) {
    std::int64_t n = 0;
    return parse_int_text(s, n);
}

std::string canonical_text(const Value& v) { return value_canonical_text(v); }

}  // namespace

std::string value_canonical_text(const Value& v) {
    switch (v.kind) {
        case Value::Kind::String: return v.s;
        case Value::Kind::Int: return std::to_string(v.i);
        case Value::Kind::Float:
            try {
                return format_double(v.f);
            } catch (const std::domain_error& ex) {
                throw std::invalid_argument(ex.what());
            }
    }
    return std::string();
}

namespace {

// A table entry in the canonical text of the type it is compared as; text that
// is not of that type is compared as written.
std::string canonical_entry(const std::string& text, KeyType type) {
    if (type == KeyType::Int) {
        std::int64_t n;
        if (parse_int_text(text, n)) return std::to_string(n);
    } else if (type == KeyType::Float) {
        double d;
        if (parse_number_text(text, d)) return format_double(d);
    }
    return text;
}

}  // namespace

Value read_as(const std::string& text, KeyType type, bool as_written) {
    auto ws = [](char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; };
    if (as_written && type != KeyType::String && !text.empty() && (ws(text.front()) || ws(text.back())))
        throw std::invalid_argument("a number with whitespace around it: \"" + text + "\"");
    switch (type) {
        case KeyType::String: return Value::of_string(text);
        // 0.11 ruling 2c: integer text (2a) and number text (2b).
        case KeyType::Int: {
            std::int64_t n;
            if (!parse_int_text(text, n)) throw std::invalid_argument("not integer text: \"" + text + "\"");
            return Value::of_int(n);
        }
        case KeyType::Float: {
            double d;
            if (!parse_number_text(text, d)) throw std::invalid_argument("not number text: \"" + text + "\"");
            return Value::of_float(d);
        }
    }
    throw std::invalid_argument("unknown type");
}

KeyType table_model_type(const MapTable& table) {
    bool all_int = !table.entries.empty(), all_num = !table.entries.empty();
    for (const auto& entry : table.entries) {
        double d;
        if (!integer_text(entry.second)) all_int = false;
        if (!parse_number_text(entry.second, d)) all_num = false;
    }
    return all_int ? KeyType::Int : all_num ? KeyType::Float : KeyType::String;
}

Value table_decode(const Pack& p, const FieldLine& f, const Value& native) {
    const MapTable& table = p.tables[static_cast<std::size_t>(f.table)];
    const KeyType wire_type = transform_yields(f.transform);
    const std::string text = canonical_text(native);
    for (const auto& entry : table.entries)  // several entries share a <native> value: the first
        if (canonical_entry(entry.first, wire_type) == text) return read_as(entry.second, f.key_type, true);
    if (wire_type == f.key_type && f.transform != Transform::Part) return native;  // 0.64 ruling 3
    throw std::invalid_argument("table '" + table.name + "' has no entry for the wire value " + text);
}

Value table_encode(const Pack& p, const FieldLine& f, const Value& model) {
    const MapTable& table = p.tables[static_cast<std::size_t>(f.table)];
    const KeyType wire_type = transform_yields(f.transform);
    const std::string text = canonical_text(model);
    for (const auto& entry : table.entries)  // several entries share a <model> value: the first
        if (canonical_entry(entry.second, f.key_type) == text) return read_as(entry.first, wire_type);
    if (wire_type == f.key_type && f.transform != Transform::Part) return model;  // 0.64 ruling 3
    throw std::invalid_argument("table '" + table.name + "' has no entry for the model value " + text);
}

// ---- one decode

namespace {
thread_local DecodeScope* current_scope = nullptr;
}  // namespace

DecodeScope::DecodeScope(std::uint64_t max_items) : limit(max_items), outer_(current_scope) { current_scope = this; }

DecodeScope::~DecodeScope() { current_scope = outer_; }

void DecodeScope::raise_failure() const {
    if (has_failure_) throw Error(ErrorKind::TransformDecode, fail_format, fail_locator, fail_detail);
}

void take_items(const Pack& p, const std::string& list, std::uint64_t n, bool count) {
    DecodeScope* s = current_scope;
    if (!s) return;
    if (s->discarding > 0 && !count) return;  // v0.34: a discarded list is not counted
    if (n > s->limit || s->held > s->limit - n)
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    "the list '" + list + "' takes the items of the message beyond the limit of " +
                        std::to_string(s->limit));
    if (s->discarding == 0) s->held += n;
}

void give_back_items(std::uint64_t n) {
    if (DecodeScope* s = current_scope)
        if (s->discarding == 0) s->held = n > s->held ? 0 : s->held - n;
}

DecodeScope* current_decode() { return current_scope; }

void begin_message(const Item& root) {
    DecodeScope* s = current_scope;
    if (!s || !s->discard_claim) return;
    s->discard_claim = false;
    s->discard_root = &root;
    s->inner_root = &root;
}

DiscardGuard::DiscardGuard(const Item& out, const std::string& list) {
    DecodeScope* s = current_scope;
    if (!s || s->discard_root != &out || !s->discard.count(list)) return;
    scope_ = s;
    ++s->discarding;
}

DiscardGuard::~DiscardGuard() {
    if (scope_) --scope_->discarding;
}

std::uint64_t count_items(const std::vector<Item>& items) {
    std::uint64_t n = items.size();
    for (const auto& item : items)
        for (const auto& kv : item.lists) n += count_items(kv.second);
    return n;
}

// ---- decode bookkeeping

bool Decoder::wants(const FieldLine& f) const {
    if (f.const_part) return true;
    if (f.table >= 0 && (f.transform == Transform::Part || transform_yields(f.transform) != f.key_type)) return true;
    return open(f);
}

bool Decoder::open(const FieldLine& f) const {
    if (out.fields.find(f.key) != out.fields.end()) return false;
    for (const auto& k : closed)
        if (k == f.key) return false;
    return true;
}

void Decoder::set(const FieldLine& f, const std::string& text) {
    if (!wants(f)) return;
    Value v;
    try {
        v = decode_value(f, text);
    } catch (const std::invalid_argument& ex) {
        fail(f, ex.what());
        return;
    }
    put(f, std::move(v));
}

void Decoder::set_json_number(const FieldLine& f, const std::string& text) {
    if (!wants(f)) return;
    Value v;
    try {
        v = decode_json_number(f, text);
    } catch (const std::invalid_argument& ex) {
        fail(f, ex.what());
        return;
    }
    put(f, std::move(v));
}

void Decoder::put(const FieldLine& f, Value native) {
    if (!wants(f)) {
        if (f.table >= 0 && joined.count(f.key)) {  // v0.34 ruling 23
            try {
                (void)table_decode(p, f, native);
            } catch (const std::invalid_argument& ex) {
                failures.push_back({f.key, f.locator, ex.what(), true});
                joined.erase(f.key);
            }
        }
        return;
    }
    if (f.const_part) {
        // v0.64: a `const ... part` compares its part; never forgiven (ruling 4).
        if (native.s != f.const_text)
            failures.push_back({"const", f.locator,
                                "part " + std::to_string(f.part_n) + " is \"" + native.s + "\", not \"" +
                                    f.const_text + "\"",
                                true});
        return;
    }
    if (f.table >= 0) {
        if (f.unlisted) {
            // v0.64: no entry is a line whose place is absent.
            const MapTable& table = p.tables[static_cast<std::size_t>(f.table)];
            const std::string text = canonical_text(native);
            bool listed = false;
            for (const auto& entry : table.entries)
                listed = listed || canonical_entry(entry.first, KeyType::String) == text;
            if (!listed) return;
        }
        try {
            native = table_decode(p, f, native);
        } catch (const std::invalid_argument& ex) {
            // The transform succeeded and the table has no entry: the decode
            // fails, and later lines of the key are not tried (0.6 ruling 4).
            failures.push_back({f.key, f.locator, ex.what(), true});
            closed.push_back(f.key);
            return;
        }
    }
    if (!open(f)) return;
    out.fields.emplace(f.key, std::move(native));
}

void Decoder::fail(const FieldLine& f, const std::string& why) {
    if (!wants(f)) return;
    // A `const ... part` is never forgiven by another line (0.64 ruling 4).
    failures.push_back({f.const_part ? "const" : f.key, f.locator, why, f.const_part});
}

void Decoder::finish() {
    // A key that another line filled is not a failure (one key at several locators).
    std::string d, first_locator, first_format = p.format;
    // v0.34 ruling 21: in an item of a discarded list a failed field is not an
    // error; a table with no entry is.
    const bool discarded = current_scope && current_scope->discarding > 0;
    for (const auto& f : failures) {
        if (discarded && !f.table) continue;
        if (!f.table && out.fields.count(f.key)) continue;
        if (d.empty()) {
            d = "fields absent after failed decode:";
            first_locator = f.locator;
            if (!f.format.empty()) first_format = f.format;  // v0.34: an inner message's
        }
        // v0.62: an `extend` line's hidden key is named as the line.
        const std::string name = !f.key.empty() && f.key[0] == '\x01' ? "extend " + f.key.substr(1) : f.key;
        d += " [" + name + " (" + f.locator + "): " + f.why + "]";
    }
    if (!d.empty() && current_scope && current_scope->inner_root == &out) {
        // v0.34 ruling 19: the inner message's failures are the outer message's
        // to raise; the keys whose lines succeeded join.
        for (auto& f : failures) {
            if (!f.table && out.fields.count(f.key)) continue;
            f.format = p.format;
            current_scope->inner_failures.push_back(f);
        }
        d.clear();
    }
    if (!d.empty()) {
        // Inside a decode the first failure is kept and the decode goes on (0.11 ruling 7f).
        if (DecodeScope* s = current_scope) {
            if (!s->has_failure_) {
                s->has_failure_ = true;
                s->fail_format = first_format;
                s->fail_locator = first_locator;
                s->fail_detail = d;
            }
            return;
        }
        throw Error(ErrorKind::TransformDecode, first_format, first_locator, d);
    }
    // Type mapping: native code -> CoT token; an unmapped code passes through.
    // A `type` an inner message gave is not this pack's to map (0.52 ruling 20d).
    if (!p.typemap.empty() && !joined.count("type")) {
        auto it = out.fields.find("type");
        if (it != out.fields.end() && it->second.kind == Value::Kind::String)
            for (const auto& tm : p.typemap)
                if (tm.first == it->second.s) {
                    it->second.s = tm.second;
                    break;
                }
    }
}

// ---- encode: the value of a field

const Value* EncodeSource::model_value(const FieldLine& f) const {
    const Value* v = nullptr;
    auto it = e.fields.find(f.key);
    if (it != e.fields.end()) {
        v = &it->second;
    } else {
        // v0.17 ruling 5: a default inside a gate block applies to the fields of
        // that block and of the blocks nested in it; the innermost wins, and it
        // wins over a kind or common default.
        for (int g = f.gate; g >= 0 && !v; g = p.gates[static_cast<std::size_t>(g)].parent)
            for (const std::vector<DefaultLine>* defs : {defaults.first, defaults.second}) {
                if (!defs || v) continue;
                for (const auto& d : *defs)
                    if (d.gate == g && d.key == f.key) {
                        v = &d.value;
                        break;
                    }
            }
        // The default in scope: the selected kind's (or the group body's), else a common one.
        for (const std::vector<DefaultLine>* defs : {defaults.first, defaults.second}) {
            if (!defs || v) continue;
            for (const auto& d : *defs)
                if (d.gate < 0 && d.key == f.key) {
                    v = &d.value;
                    break;
                }
        }
    }
    return v;
}

void EncodeSource::apply_line_range(const FieldLine& f, Value& v) const {
    if (use_range) {
        apply_range(p, f, v);
        return;
    }
    if (!f.range_wrap) return;
    try {
        apply_range(p, f, v);
    } catch (const Error&) {
        // A wrap that cannot be made is refused by the encode, not by a prediction.
    }
}

void EncodeSource::check_range(const FieldLine& f) const {
    if (!f.has_range || !use_range || suppressed(f)) return;
    if (const Value* v = model_value(f)) {
        Value ranged = *v;
        apply_range(p, f, ranged);
    }
}

bool EncodeSource::value(const FieldLine& f, Value& out) const {
    const Value* v = model_value(f);
    if (!v) return false;
    if (f.has_range) {
        // v0.56: the model value, a default's included, before `via` and the transform.
        Value ranged = *v;
        apply_line_range(f, ranged);
        out = typemapped_out(p, f, ranged);
    } else {
        out = typemapped_out(p, f, *v);
    }
    if (f.table >= 0) {
        try {
            out = table_encode(p, f, out);
        } catch (const std::invalid_argument& ex) {
            throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + ex.what());
        }
    }
    return true;
}

void apply_range(const Pack& p, const FieldLine& f, Value& v) {
    auto refuse = [&](const std::string& text) {
        throw Error(ErrorKind::TransformEncode, p.format, f.locator,
                    f.key + ": " + text + " is outside 'range " + f.range_min_text + " " + f.range_max_text + "'");
    };
    if (f.key_type == KeyType::Int) {
        std::int64_t x = 0;
        try {
            x = model_int(v);
        } catch (const std::invalid_argument& ex) {
            throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + ex.what());
        }
        const std::int64_t lo = f.range_min_i, hi = f.range_max_i;
        if (!f.range_wrap) {
            if (x < lo || x > hi) refuse(std::to_string(x));
            return;
        }
        if (x >= lo && x < hi) return;
        // Exact: x - span * floor((x - lo) / span), in unsigned 64-bit
        // arithmetic, where span = hi - lo lies in [1, 2^64 - 1] (ruling 7).
        const std::uint64_t ulo = static_cast<std::uint64_t>(lo);
        const std::uint64_t span = static_cast<std::uint64_t>(hi) - ulo;
        std::uint64_t offset = 0;  // the result minus lo, in [0, span)
        if (x < lo) {
            const std::uint64_t r = (ulo - static_cast<std::uint64_t>(x)) % span;
            offset = r == 0 ? 0 : span - r;
        } else {
            offset = (static_cast<std::uint64_t>(x) - ulo) % span;
        }
        v = Value::of_int(static_cast<std::int64_t>(ulo + offset));
        return;
    }
    double x = 0;
    try {
        x = model_double(v);
    } catch (const std::invalid_argument& ex) {
        throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + ex.what());
    }
    const double lo = f.range_min_d, hi = f.range_max_d;
    // A NaN is outside every interval (ruling 10).
    if (x >= lo && (f.range_wrap ? x < hi : x <= hi)) return;
    if (!std::isfinite(x)) refuse("a value that is not finite");
    if (!f.range_wrap) refuse(format_double(x));
    // Ruling 11: five operations, each rounded to a double. `volatile` keeps a
    // compiler from fusing the multiply and the subtract, or keeping excess
    // precision, whatever its flags.
    const volatile double d = hi - lo;
    const volatile double o = x - lo;
    const volatile double q = o / d;
    const volatile double fl = std::floor(q);
    const volatile double m = d * fl;
    const volatile double r = x - m;
    if (!std::isfinite(d) || !std::isfinite(o) || !std::isfinite(q) || !std::isfinite(m) || !std::isfinite(r) ||
        r < lo || r > hi)
        refuse(format_double(x) + ", whose wrap does not land in the interval,");
    v = Value::of_float(r == hi ? lo : static_cast<double>(r));
}

bool EncodeSource::holds(const std::string& key) const {
    if (e.fields.count(key)) return true;
    auto it = e.lists.find(key);
    return it != e.lists.end() && !it->second.empty();
}

const std::vector<Item>* EncodeSource::list(const GroupLine& g) const {
    auto it = e.lists.find(g.list);
    return it == e.lists.end() ? nullptr : &it->second;
}

Value typemapped_out(const Pack& p, const FieldLine& f, const Value& v) {
    if (f.key == "type" && !p.typemap.empty() && v.kind == Value::Kind::String)
        for (const auto& tm : p.typemap)
            if (tm.second == v.s) return Value::of_string(tm.first);
    return v;
}

// ---- part groups (Version 0.64)

std::vector<PartGroup> part_groups(const Pack& p, const std::vector<LineRef>& lines) {
    std::vector<PartGroup> out;
    if (!p.has_parts) return out;
    auto find = [&](const std::string& locator) -> PartGroup* {
        for (auto& g : out)
            if (*g.locator == locator) return &g;
        return nullptr;
    };
    for (const auto& line : lines) {
        const FieldLine* f = line.reads();
        if (!f || f->transform != Transform::Part) continue;
        PartGroup* g = find(f->locator);
        if (!g) {
            out.emplace_back();
            g = &out.back();
            g->locator = &line.locator();
            g->sep = f->part_sep;
        }
        if (line.field) g->fields.push_back(f);
        else g->consts.push_back(line.konst);
    }
    for (const auto& line : lines)
        if (line.field && line.field->transform != Transform::Part)
            if (PartGroup* g = find(line.field->locator)) g->whole = line.field;
    return out;
}

PartGroup* part_group_of(std::vector<PartGroup>& groups, const LineRef& line) {
    for (auto& g : groups)
        if (*g.locator == line.locator()) return &g;
    return nullptr;
}

namespace {
// Two model values of one key, numbers compared as numbers (ruling 22).
bool same_value(const Value& a, const Value& b) {
    if (a.kind == Value::Kind::String || b.kind == Value::Kind::String) return a.kind == b.kind && a.s == b.s;
    if (a.kind == Value::Kind::Int && b.kind == Value::Kind::Int) return a.i == b.i;
    return (a.kind == Value::Kind::Int ? static_cast<double>(a.i) : a.f) ==
           (b.kind == Value::Kind::Int ? static_cast<double>(b.i) : b.f);
}

// Encode step 1: the whole text against the group's part lines.
void check_whole_token(const EncodeSource& src, const std::vector<LineRef>& lines, const PartGroup& g,
                       const std::string& token) {
    const Pack& p = src.p;
    auto refuse = [&](const std::string& why) {
        throw Error(ErrorKind::TransformEncode, p.format, *g.locator, "the token \"" + token + "\": " + why);
    };
    const std::vector<std::string> parts = token_parts(token, g.sep);
    for (const WhenLine* c : g.consts)
        if (c->part->part_n >= parts.size() || parts[c->part->part_n] != c->text)
            refuse("part " + std::to_string(c->part->part_n) + " is not \"" + c->text + "\"");
    for (const FieldLine* f : g.fields) {
        bool another = false;  // rulings 18 and 25
        for (const auto& line : lines) another = another || (line.field && line.field != f && line.field->key == f->key);
        if (another) continue;
        auto held = src.e.fields.find(f->key);
        // The part as decode reads it, into an item of its own.
        Item back;
        Decoder d(p, back);
        d.set(*f, token);
        if (!d.failures.empty()) refuse(f->key + ": " + d.failures.front().why);
        auto got = back.fields.find(f->key);
        if (held == src.e.fields.end()) continue;
        if (got == back.fields.end()) refuse(f->key + " is held, and its part has no entry in its table");
        d.finish();  // type mapping
        if (!same_value(got->second, held->second)) refuse(f->key + " is held with another value");
    }
}
}  // namespace

bool part_token(const EncodeSource& src, const std::vector<LineRef>& lines, const PartGroup& g, std::string& token) {
    const Pack& p = src.p;
    Value v;
    if (g.whole && src.e.fields.count(g.whole->key)) {
        src.value(*g.whole, v);
        token = field_text(p, *g.whole, v);
        check_whole_token(src, lines, g, token);
        return true;
    }
    bool any_held = false, all_valued = true;
    for (const FieldLine* f : g.fields) {
        if (src.e.fields.count(f->key)) {
            any_held = true;
            continue;
        }
        bool valued;
        try {
            valued = src.value(*f, v);
        } catch (const Error&) {
            valued = true;  // a `default` its table has no entry for: refused below
        }
        all_valued = all_valued && valued;
    }
    if (any_held || all_valued) {
        std::vector<std::string> parts(g.fields.size() + g.consts.size());  // no gaps: checked at load
        for (const WhenLine* c : g.consts) parts[c->part->part_n] = c->text;
        for (const FieldLine* f : g.fields) {
            if (!src.value(*f, v))
                throw Error(ErrorKind::TransformEncode, p.format, f->locator,
                            f->key + ": part " + std::to_string(f->part_n) + " has no value");
            const std::string text = field_text(p, *f, v);
            if (text.find(g.sep) != std::string::npos)
                throw Error(ErrorKind::TransformEncode, p.format, f->locator,
                            f->key + ": the text \"" + text + "\" holds the separator");
            parts[f->part_n] = text;
        }
        token.clear();
        for (std::size_t k = 0; k < parts.size(); ++k) token += (k ? g.sep : std::string()) + parts[k];
        return true;
    }
    if (!g.whole || !src.value(*g.whole, v)) return false;
    token = field_text(p, *g.whole, v);
    check_whole_token(src, lines, g, token);
    return true;
}

std::string field_text(const Pack& p, const FieldLine& f, const Value& v) {
    try {
        return encode_value(f, v);
    } catch (const std::invalid_argument& ex) {
        throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + ex.what());
    }
}

int parse_output_option(const std::vector<std::string>& t, std::size_t& k, FieldLine& f, std::string& why) {
    const std::string& w = t[k];
    if (w == "null" || w == "implicit") {
        bool& flag = w == "null" ? f.null_member : f.implicit;
        if (flag) {
            why = "'" + w + "' is given twice";
            return -1;
        }
        flag = true;
        return 1;
    }
    if (w == "range") {
        if (f.has_range) {
            why = "'range' is given twice";
            return -1;
        }
        if (k + 2 >= t.size()) {
            why = "'range' takes <min> and <max>";
            return -1;
        }
        const std::string &lo = t[k + 1], &hi = t[k + 2];
        if (!parse_number_text(lo, f.range_min_d) || !parse_number_text(hi, f.range_max_d)) {
            why = "'range " + lo + " " + hi + "': <min> and <max> are number text";
            return -1;
        }
        f.range_ints = parse_int_text(lo, f.range_min_i) && parse_int_text(hi, f.range_max_i);
        f.range_min_text = lo;
        f.range_max_text = hi;
        f.has_range = true;
        k += 2;
        // `wrap` is the argument directly after <max>, or nowhere.
        if (k + 1 < t.size() && t[k + 1] == "wrap") {
            f.range_wrap = true;
            ++k;
        }
        return 1;
    }
    if (w == "wrap") {
        why = f.range_wrap ? "'wrap' is given twice" : "'wrap' stands directly after 'range <min> <max>'";
        return -1;
    }
    return 0;
}

bool check_range(const FieldLine& f, KeyType type, std::string& why) {
    if (!f.has_range) return true;
    const std::string what = "'range " + f.range_min_text + " " + f.range_max_text + "'";
    if (type == KeyType::Int) {
        if (!f.range_ints) {
            why = what + " on an int key takes integer text";
            return false;
        }
        if (!(f.range_min_i < f.range_max_i)) {
            why = what + ": <min> is not less than <max>";
            return false;
        }
        return true;
    }
    if (type == KeyType::Float) {
        if (!(f.range_min_d < f.range_max_d)) {
            why = what + ": <min> is not less than <max>";
            return false;
        }
        return true;
    }
    why = what + " applies to a key of type int or float";
    return false;
}

// ---- absent-value sentinels (Version 0.9)

namespace {

bool absent_u64(const std::string& s, std::uint64_t& out) {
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

// RFC 8259 number grammar: -?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?
bool json_number_text(const std::string& s) {
    std::size_t i = 0, n = s.size();
    auto digits = [&]() {
        const std::size_t from = i;
        while (i < n && s[i] >= '0' && s[i] <= '9') ++i;
        return i > from;
    };
    if (i < n && s[i] == '-') ++i;
    if (i >= n) return false;
    if (s[i] == '0') ++i;
    else if (!digits()) return false;
    if (i < n && s[i] == '.') {
        ++i;
        if (!digits()) return false;
    }
    if (i < n && (s[i] == 'e' || s[i] == 'E')) {
        ++i;
        if (i < n && (s[i] == '+' || s[i] == '-')) ++i;
        if (!digits()) return false;
    }
    return i == n;
}

}  // namespace

void resolve_absent(const Pack& p, Wire wire, FieldLine& f, std::uint32_t bits_len, bool coordinate) {
    if (!f.has_absent) return;
    f.absent_num.clear();
    f.absent_text.clear();
    f.absent_json.clear();
    f.absent_ranges.clear();
    f.absent_exact = false;
    const std::string where = p.source + ":" + std::to_string(f.line) + ": ";
    auto bad = [&](const std::string& why) {
        throw Error(ErrorKind::BadDirective, p.format, f.locator, where + "'absent " + f.absent_arg + "': " + why);
    };
    // 0.10 ruling 16: `absent` is not stated on the `text` wire yet.
    if (wire == Wire::Text) bad("'absent' is not available on the text wire");
    // 0.13 ruling 10: nor on the `tlv` wire, where an empty value is already absent.
    if (wire == Wire::Tlv) bad("'absent' is not available on the tlv wire");
    // 0.28 ruling 10: nor on the `cbor` wire, checked after the file is read.
    if (wire == Wire::Cbor) bad("'absent' is not available on the cbor wire");
    // The values: the quoted empty token is the one value "the empty text".
    std::vector<std::string> values;
    const bool empty_text = f.absent_arg.empty();
    if (empty_text) {
        values.emplace_back();
    } else {
        std::size_t st = 0;
        for (;;) {
            const std::size_t e = f.absent_arg.find(',', st);
            values.push_back(f.absent_arg.substr(st, e == std::string::npos ? std::string::npos : e - st));
            if (values.back().empty()) bad("an empty value in the list");
            if (e == std::string::npos) break;
            st = e + 1;
        }
    }
    for (const auto& v : values)
        if (v.find('"') != std::string::npos) bad("a value cannot hold a double quote");
    // v0.56: a value that begins with `>=` or `<=`, as written, is a range sentinel.
    auto is_range = [](const std::string& v) {
        return v.size() >= 2 && (v[0] == '>' || v[0] == '<') && v[1] == '=';
    };
    auto range_u64 = [&](const std::string& v, std::uint32_t width) {
        FieldLine::AbsentRange r;
        r.at_least = v[0] == '>';
        const std::string n = v.substr(2);
        if (!absent_u64(n, r.n)) bad("the range sentinel '" + v + "' takes an unsigned decimal integer");
        if (width < 64 && (r.n >> width) != 0) bad(v + " does not fit " + std::to_string(width) + " bits");
        f.absent_ranges.push_back(r);
    };
    auto range_number = [&](const std::string& v) {
        FieldLine::AbsentRange r;
        r.at_least = v[0] == '>';
        if (!parse_number_text(v.substr(2), r.d)) bad("the range sentinel '" + v + "' takes number text");
        f.absent_ranges.push_back(r);
    };
    if (f.transform == Transform::Bool)
        for (const auto& v : values)
            if (is_range(v)) bad("a range sentinel does not apply to transform bool");

    const bool is_bits = transform_is_bits(f.transform), is_pb = transform_is_protobuf(f.transform);
    if (wire == Wire::Bits) {
        if (!is_bits) return;  // invalid_pack later
        if (bits_len > 64) bad("a sentinel applies to a bits field of at most 64 bits, not " + std::to_string(bits_len));
        for (const auto& v : values) {
            if (is_range(v)) {
                range_u64(v, bits_len);
                continue;
            }
            std::uint64_t n = 0;
            if (!absent_u64(v, n)) bad("'" + v + "' is not an unsigned decimal integer");
            if (bits_len < 64 && (n >> bits_len) != 0)
                bad(v + " does not fit " + std::to_string(bits_len) + " bits");
            f.absent_num.push_back(n);
            f.absent_exact = true;
        }
        return;
    }
    if (wire == Wire::Protobuf) {
        if (!is_pb) return;
        if (f.transform == Transform::Pstring) {
            // `=` is part of the text on this wire (ruling 12), and `>=` or `<=`
            // always begins a range (0.56).
            for (const auto& v : values) {
                if (is_range(v)) {
                    range_number(v);
                    continue;
                }
                f.absent_text.push_back(v);
                f.absent_exact = true;
            }
            return;
        }
        for (const auto& v : values) {
            if (is_range(v)) {
                if (f.transform == Transform::Pdouble || f.transform == Transform::Pfloat)
                    bad("a range sentinel does not apply to transform " + std::string(transform_name(f.transform)));
                range_u64(v, 64);
                continue;
            }
            std::uint64_t n = 0;
            if (!absent_u64(v, n)) bad("'" + v + "' is not an unsigned decimal integer");
            if (f.transform == Transform::Pfloat && (n >> 32) != 0) bad(v + " does not fit 32 bits");
            f.absent_num.push_back(n);
            f.absent_exact = true;
        }
        return;
    }
    if ((is_bits && f.transform != Transform::CodeNum) || is_pb) return;
    // xml, json, geojson: a leading `=` is stripped.
    const bool json_wire = wire == Wire::Json || wire == Wire::GeoJson;
    for (std::size_t k = 0; k < values.size(); ++k) {
        std::string v = values[k];
        if (!empty_text && is_range(v)) {
            range_number(v);
            continue;
        }
        bool forced = false;
        if (!empty_text && !v.empty() && v[0] == '=') {
            forced = true;
            v.erase(0, 1);
            if (v.empty()) bad("a value empty after its '=' is stripped; write \"\" for the empty text");
        }
        std::string json_text;
        if (json_wire) {
            if (!forced && json_number_text(v)) {
                double d = 0;
                if (!parse_number_text(v, d)) bad("'" + v + "' is number text that does not fit a finite double");
                v = format_double(d);
                json_text = v;
            } else if (coordinate) {
                bad("a coordinate takes only number text as a sentinel");
            } else if (!forced && (v == "true" || v == "false")) {
                json_text = v;
            } else if (!forced && v == "null") {
                bad("'null' is not a value a transform can hold");
            } else {
#if GT_WIRE_JSON_READER
                json_text = json::quote(v);
#endif
            }
            if (f.transform == Transform::Bool && (forced || (v != "true" && v != "false")))
                bad("a sentinel on transform bool is true or false");
        }
        if (!f.absent_exact) f.absent_json = json_text;
        f.absent_text.push_back(std::move(v));
        f.absent_exact = true;
    }
}

bool sentinel_num(const FieldLine& f, std::uint64_t raw) {
    for (std::uint64_t n : f.absent_num)
        if (n == raw) return true;
    for (const auto& r : f.absent_ranges)
        if (r.at_least ? raw >= r.n : raw <= r.n) return true;
    return false;
}

bool sentinel_text(const FieldLine& f, const std::string& raw) {
    for (const auto& t : f.absent_text)
        if (t == raw) return true;
    // v0.56: a range sentinel matches raw text that is number text (2b) whose
    // nearest double is at least, or at most, the sentinel's.
    double d = 0;
    if (!f.absent_ranges.empty() && parse_number_text(raw, d))
        for (const auto& r : f.absent_ranges)
            if (r.at_least ? d >= r.d : d <= r.d) return true;
    return false;
}

#if GT_WIRE_JSON_READER
bool json_raw_text(const json::Value& v, std::string& out) {
    switch (v.kind) {
        case json::Value::Kind::String: out = v.text; return true;
        case json::Value::Kind::Bool: out = v.b ? "true" : "false"; return true;
        case json::Value::Kind::Number: {
            double d = 0;
            if (parse_number_text(v.text, d)) {
                out = format_double(d);
            } else {
                out = v.text;  // beyond a finite double: compared as written
            }
            return true;
        }
        default: return false;
    }
}

bool json_when_matches(const WhenLine& w, const json::Value& v) {
    switch (v.kind) {
        case json::Value::Kind::String: return w.holds_text(v.text);
        case json::Value::Kind::Number: return w.holds_text(json::canonical_number(v.text));
        case json::Value::Kind::Bool: return w.holds_text(v.b ? "true" : "false");
        default: return false;
    }
}

std::string json_when_text(const WhenLine& w) {
    if (w.forced_string) return json::quote(w.text);
    if (w.text == "true" || w.text == "false") return w.text;
    try {
        json::Value v = json::parse(w.text);
        if (v.is(json::Value::Kind::Number) && v.text == w.text && json::canonical_number(w.text) == w.text &&
            w.text != "-0")
            return w.text;
    } catch (const json::ParseError&) {
    }
    return json::quote(w.text);
}

#endif  // GT_WIRE_JSON_READER

#if GT_WIRE_HEX
namespace {
int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
}  // namespace

std::string hex_to_bytes(const Pack& p, const std::string& text) {
    std::string data;
    data.reserve(text.size() / 2);
    int hi = -1;
    for (char c : text) {
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') continue;
        int n = hex_nibble(c);
        if (n < 0) throw Error(ErrorKind::MalformedWire, p.format, "", std::string("not a hex digit: '") + c + "'");
        if (hi < 0) {
            hi = n;
        } else {
            data += static_cast<char>((hi << 4) | n);
            hi = -1;
        }
    }
    if (hi >= 0) throw Error(ErrorKind::MalformedWire, p.format, "", "odd number of hex digits");
    return data;
}

#endif  // GT_WIRE_HEX

#if GT_WIRE_BITS
std::string armor_to_bytes(const Pack& p, const std::string& text, std::uint64_t& bits) {
    std::string data((text.size() * 6 + 7) / 8, '\0');
    for (std::size_t k = 0; k < text.size(); ++k) {
        const unsigned char c = static_cast<unsigned char>(text[k]);
        unsigned v;
        if (c >= 0x30 && c <= 0x57) v = c - 0x30u;
        else if (c >= 0x60 && c <= 0x77) v = c - 0x38u;
        else
            throw Error(ErrorKind::MalformedWire, p.format, "",
                        "character " + std::to_string(k) + " (0x" + bytes_to_hex(std::string(1, static_cast<char>(c))) +
                            ") is not a six-bit armor character");
        write_bits(data, 6ull * k, 6, v, BitMode{true, true});
    }
    bits = 6ull * text.size();
    return data;
}

std::string bytes_to_armor(const std::string& data, std::uint64_t bits) {
    const std::uint64_t chars = (bits + 5) / 6;
    std::string out;
    out.reserve(static_cast<std::size_t>(chars));
    const std::uint64_t have = static_cast<std::uint64_t>(data.size()) * 8;
    for (std::uint64_t k = 0; k < chars; ++k) {
        unsigned v = 0;
        for (std::uint64_t b = 6 * k; b < 6 * k + 6; ++b) {
            const bool one = b < bits && b < have &&
                             ((static_cast<unsigned char>(data[static_cast<std::size_t>(b / 8)]) >> (7 - b % 8)) & 1u);
            v = (v << 1) | (one ? 1u : 0u);
        }
        out += static_cast<char>(v < 40 ? 0x30 + v : 0x38 + v);
    }
    return out;
}

bool decode_bits_text(const FieldLine& f, const std::string& data, std::uint64_t start, std::uint32_t len, BitMode msb,
                      Value& out) {
    if (f.transform == Transform::Ascii) {
        std::string text;
        for (std::uint32_t k = 0; k < len / 8; ++k)
            text += static_cast<char>(read_bits(data, start + 8ull * k, 8, msb));
        if (f.swap) std::reverse(text.begin(), text.end());
        out = decode_ascii(text, f.trim);
        return true;
    }
    if (f.transform == Transform::Utf8) {
        // v0.55: the bytes as `ascii` takes them, trailing NULs (and with `trim`
        // the spaces before them) removed, then valid UTF-8 with no NUL.
        std::string text;
        for (std::uint32_t k = 0; k < len / 8; ++k)
            text += static_cast<char>(read_bits(data, start + 8ull * k, 8, msb));
        if (f.swap) std::reverse(text.begin(), text.end());
        std::size_t n = text.size();
        while (n > 0 && text[n - 1] == '\0') --n;
        if (f.trim)
            while (n > 0 && text[n - 1] == ' ') --n;
        text.resize(n);
        if (text.find('\0') != std::string::npos) throw std::invalid_argument("the text holds a NUL byte");
        if (!utf8_is_valid(text)) throw std::invalid_argument("the bytes are not valid UTF-8");
        out = Value::of_string(std::move(text));
        return true;
    }
    if (f.transform == Transform::Sixbit) {
        // Characters first to last, each one's six bits in the pack's bit order.
        std::string codes;
        for (std::uint32_t k = 0; k < len / 6; ++k)
            codes += static_cast<char>(read_bits(data, start + 6ull * k, 6, msb));
        out = decode_sixbit(codes, f.trim);
        return true;
    }
    if (const unsigned w = chars_width(f.transform)) {
        // v0.15 `chars`: character i is the w bits at bit i * w of the field.
        std::vector<std::uint8_t> codes(len / w);
        for (std::uint32_t k = 0; k < codes.size(); ++k)
            codes[k] = static_cast<std::uint8_t>(read_bits(data, start + std::uint64_t{w} * k, w, msb));
        if (f.has_stop) {
            // v0.22: the text ends at the first terminator, exactly; the rest of
            // the field is ignored. With none, the 0.15 rules (ruling 19).
            for (std::size_t k = 0; k < codes.size(); ++k)
                if (codes[k] == f.stop_code) {
                    codes.resize(k);
                    out = decode_chars_exact(f.transform, codes);
                    return true;
                }
        }
        out = decode_chars(f.transform, codes);
        return true;
    }
    if (f.transform == Transform::Hex) {
        // v0.22: digit k is the 4-bit field at bit 4k, read as `uint` reads it.
        static const char* kHex = "0123456789abcdef";
        std::string text(len / 4, '0');
        for (std::uint32_t k = 0; k < len / 4; ++k) text[k] = kHex[read_bits(data, start + 4ull * k, 4, msb) & 0xFu];
        out = Value::of_string(std::move(text));
        return true;
    }
    return false;
}

bool encode_bits_text(const FieldLine& f, const Value& v, std::string& data, std::uint64_t start, std::uint32_t len,
                      BitMode msb) {
    if (f.transform == Transform::Ascii) {
        std::string text = encode_ascii(v, len / 8);
        if (f.swap) std::reverse(text.begin(), text.end());
        for (std::uint32_t k = 0; k < len / 8; ++k)
            write_bits(data, start + 8ull * k, 8, static_cast<std::uint8_t>(text[k]), msb);
        return true;
    }
    if (f.transform == Transform::Utf8) {
        // v0.55: the text's UTF-8 bytes, NUL-padded to `len / 8`.
        FieldLine as_string;
        as_string.transform = Transform::String;
        std::string text = encode_value(as_string, v);
        if (text.find('\0') != std::string::npos) throw std::invalid_argument("the text holds U+0000");
        if (!utf8_is_valid(text)) throw std::invalid_argument("the text is not valid UTF-8");
        if (text.size() > len / 8)
            throw std::invalid_argument("text of " + std::to_string(text.size()) + " UTF-8 bytes does not fit " +
                                        std::to_string(len / 8));
        text.resize(len / 8, '\0');
        if (f.swap) std::reverse(text.begin(), text.end());
        for (std::uint32_t k = 0; k < len / 8; ++k)
            write_bits(data, start + 8ull * k, 8, static_cast<std::uint8_t>(text[k]), msb);
        return true;
    }
    if (f.transform == Transform::Sixbit) {
        const std::string codes = encode_sixbit(v, len / 6);
        for (std::uint32_t k = 0; k < len / 6; ++k)
            write_bits(data, start + 6ull * k, 6, static_cast<std::uint8_t>(codes[k]), msb);
        return true;
    }
    if (const unsigned w = chars_width(f.transform)) {
        std::vector<std::uint8_t> codes;
        if (f.has_stop) {
            // v0.22: the text, the terminator, then padding; the text leaves room
            // for the terminator and does not hold its character.
            const std::size_t count = len / w;
            codes = encode_chars_until(f.transform, v, count - 1, f.stop_code);
            codes.push_back(static_cast<std::uint8_t>(f.stop_code));
            codes.resize(count, chars_padding(f.transform));
        } else {
            codes = encode_chars(f.transform, v, len / w);
        }
        for (std::uint32_t k = 0; k < codes.size(); ++k) write_bits(data, start + std::uint64_t{w} * k, w, codes[k], msb);
        return true;
    }
    if (f.transform == Transform::Hex) {
        // v0.22: exactly `len / 4` hex digits, either case, each written as `uint`.
        FieldLine as_string;
        as_string.transform = Transform::String;
        const std::string text = encode_value(as_string, v);
        if (text.size() != len / 4)
            throw std::invalid_argument("hex text \"" + text + "\" is not exactly " + std::to_string(len / 4) + " digits");
        for (std::uint32_t k = 0; k < len / 4; ++k) {
            const char c = text[k];
            unsigned d;
            if (c >= '0' && c <= '9') d = static_cast<unsigned>(c - '0');
            else if (c >= 'a' && c <= 'f') d = static_cast<unsigned>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') d = static_cast<unsigned>(c - 'A' + 10);
            else throw std::invalid_argument("hex text \"" + text + "\" has a character that is not a hex digit");
            write_bits(data, start + 4ull * k, 4, d, msb);
        }
        return true;
    }
    return false;
}

#endif  // GT_WIRE_BITS

#if GT_WIRE_HEX
std::string bytes_to_hex(const std::string& data) {
    static const char* kHex = "0123456789abcdef";
    std::string out;
    out.reserve(data.size() * 2);
    for (unsigned char b : data) {
        out += kHex[b >> 4];
        out += kHex[b & 0xF];
    }
    return out;
}

#endif  // GT_WIRE_HEX

#if GT_WIRE_BITS || GT_WIRE_TLV || GT_WIRE_CBOR || GT_WIRE_CDR
// UTF-8 and hex text of an item's value: the `utf8` and `hex` transforms of
// tlv (0.13), of a UPER `octets` locator of bits (0.19), a text string of
// cbor (0.28), and a string of cdr (0.61).
bool utf8_is_valid(const std::string& s) {
    std::size_t i = 0;
    while (i < s.size()) {
        const unsigned char c = static_cast<unsigned char>(s[i]);
        std::size_t n;
        std::uint32_t cp;
        if (c < 0x80) {
            ++i;
            continue;
        } else if (c >= 0xC2 && c <= 0xDF) {
            n = 1;
            cp = c & 0x1Fu;
        } else if (c >= 0xE0 && c <= 0xEF) {
            n = 2;
            cp = c & 0x0Fu;
        } else if (c >= 0xF0 && c <= 0xF4) {
            n = 3;
            cp = c & 0x07u;
        } else {
            return false;
        }
        if (s.size() - i - 1 < n) return false;
        for (std::size_t k = 1; k <= n; ++k) {
            const unsigned char cc = static_cast<unsigned char>(s[i + k]);
            if ((cc & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (cc & 0x3Fu);
        }
        if ((n == 2 && cp < 0x800) || (n == 3 && cp < 0x10000) || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
            return false;
        i += n + 1;
    }
    return true;
}

// Hex text, an even number of digits in either case, to bytes.
bool hex_text_bytes(const std::string& s, std::string& out) {
    if (s.size() % 2) return false;
    out.clear();
    for (std::size_t k = 0; k < s.size(); k += 2) {
        const int hi = hex_nibble(s[k]), lo = hex_nibble(s[k + 1]);
        if (hi < 0 || lo < 0) return false;
        out += static_cast<char>((hi << 4) | lo);
    }
    return true;
}
#endif  // GT_WIRE_BITS || GT_WIRE_TLV || GT_WIRE_CBOR || GT_WIRE_CDR

#if GT_WIRE_XML || GT_WIRE_GEOJSON
namespace {

// Encode on a text wire: one slot per locator, at the place of the first line
// that names it (0.5 rulings 10 and 26). The earliest field line with a value
// fills the slot; a `when` or `const` value is written over any field.
struct TextSlots {
    struct Slot {
        const std::string* locator = nullptr;
        std::string value;
        bool has = false;
        bool sentinel = false;  // the value is a field's sentinel: a line whose key is present writes over it
        bool null = false;      // geojson: the value is the `null` of a field's `null` option (0.56), below a sentinel
        // xml: a `group` line with a list to write, one element per item.
        const GroupLine* group = nullptr;
        const std::vector<Item>* items = nullptr;
    };
    std::vector<Slot> slots;
    std::unordered_map<std::string, std::size_t> index;

    Slot& at(const std::string& locator) {
        auto it = index.find(locator);
        if (it != index.end()) return slots[it->second];
        index.emplace(locator, slots.size());
        slots.emplace_back();
        slots.back().locator = &locator;
        return slots.back();
    }
};

}  // namespace

#endif  // GT_WIRE_XML || GT_WIRE_GEOJSON

#if GT_WIRE_XML
// ---------------------------------------------------------------- xml

namespace {

// The element at `path` under the root; a name binds to its first sibling.
// Only the first `depth` names of `path` are followed.
const xml::Node* xml_find(const xml::Node& root, const std::vector<std::string>& path, std::size_t depth) {
    const xml::Node* n = &root;
    for (std::size_t k = 0; k < depth; ++k) {
        const std::string& seg = path[k];
        const xml::Node* next = nullptr;
        for (const auto& c : n->children)
            if (c.name == seg) {
                next = &c;
                break;
            }
        if (!next) return nullptr;
        n = next;
    }
    return n;
}
const xml::Node* xml_find(const xml::Node& root, const std::vector<std::string>& path) {
    return xml_find(root, path, path.size());
}

// The wire text at an attribute or #text locator; false when absent.
bool xml_value(const xml::Node& root, const XmlLocator& loc, std::string& out) {
    const xml::Node* n = xml_find(root, loc.path);
    if (!n) return false;
    if (loc.kind == XmlLocator::Kind::Attr) {
        for (const auto& a : n->attrs)
            if (a.first == loc.name) {
                out = a.second;
                return true;
            }
        return false;
    }
    if (loc.kind == XmlLocator::Kind::Text && n->has_text) {
        out = n->text;
        return true;
    }
    return false;
}

// `present`: the attribute, or the element of a #text locator, exists.
bool xml_exists(const xml::Node& root, const XmlLocator& loc) {
    const xml::Node* n = xml_find(root, loc.path);
    if (!n) return false;
    if (loc.kind != XmlLocator::Kind::Attr) return true;
    for (const auto& a : n->attrs)
        if (a.first == loc.name) return true;
    return false;
}

}  // namespace

namespace {

// v0.62: the items of an `extensions` container on xml (Decode; ruling 15).
// The first failure is kept for the end of the decode; valid items become the
// list `extensions`, which holds no item when the container has none.
void xml_decode_entries(const Pack& p, const xml::Node* container, Item& out) {
    if (!container) return;
    static const char* const members[] = {"key", "type", "value", "unit", "source", "producer"};
    const std::size_t n = container->children.size();
    std::vector<Item> entries;
    for (std::size_t i = 0; i < n; ++i) {
        if (i >= 16) {
            detail::ext_failure(p, ErrorKind::ExtensionTooLarge, i, "a 17th entry");
            return;
        }
        const xml::Node& c = container->children[i];
        detail::ExtItem in;
        if (container->text_at == i || (i == 0 && container->text_at != static_cast<std::size_t>(-1) &&
                                        container->text_at >= n))
            in.invalid = "the container holds text";
        else if (c.name != "entry")
            in.invalid = "the container holds the element <" + c.name + ">";
        else if (!c.children.empty())
            in.invalid = "the entry holds an element";
        else if (c.has_text)
            in.invalid = "the entry holds text";
        for (const auto& a : c.attrs) {
            detail::ExtItem::Member* m = nullptr;
            for (std::size_t k = 0; k < 6; ++k)
                if (a.first == members[k])
                    m = k == 0 ? &in.key : k == 1 ? &in.type : k == 2 ? &in.value : k == 3 ? &in.unit
                      : k == 4 ? &in.source : &in.producer;
            if (!m) {
                if (in.invalid.empty()) in.invalid = "the entry has the attribute '" + a.first + "'";
                continue;
            }
            m->present = true;
            m->text = a.second;
        }
        Item item;
        ErrorKind kind;
        std::string why;
        if (!detail::check_ext_item(in, item, kind, why)) {
            detail::ext_failure(p, kind, i, why);
            return;
        }
        entries.push_back(std::move(item));
    }
    if (n == 0 && container->text_at != static_cast<std::size_t>(-1)) {
        detail::ext_failure(p, ErrorKind::ExtensionInvalid, 0, "the container holds text");
        return;
    }
    if (!entries.empty()) out.lists["extensions"] = std::move(entries);
}

// One scope's lines read from `node`: the root element, or an item element.
// `mapped` (the root only) collects the locators the lines map, for residue.
void xml_decode_scope(const Pack& p, const std::vector<LineRef>& lines, const xml::Node& node, Item& out,
                      std::unordered_set<std::string>* mapped) {
    Decoder d(p, out);
    std::string text;
    for (const auto& line : lines) {
        if (mapped && line.maps()) mapped->insert(line.locator());
        if (line.group) {
            // Each child element named by the last name, under the first element
            // matched by the names before it. The list is present when an item occurs.
            const GroupLine& g = *line.group;
            XmlLocator tmp;
            const XmlLocator* loc = nullptr;
            xml_locator(p, g.locator, loc, tmp);  // validated at pack load
            if (g.ext_container) {
                xml_decode_entries(p, xml_find(node, loc->path, loc->path.size() - 1), out);
                continue;
            }
            const std::string& name = loc->path.back();
            const xml::Node* parent = xml_find(node, loc->path, loc->path.size() - 1);
            if (!parent) continue;
            std::uint64_t count = 0;
            for (const auto& c : parent->children) count += c.name == name ? 1 : 0;
            take_items(p, g.list, count);  // 0.11 ruling 7a
            std::vector<Item> items;
            std::vector<LineRef> body_tmp;
            const std::vector<LineRef>* body = nullptr;
            for (const auto& c : parent->children) {
                if (c.name != name) continue;
                if (items.empty()) body = &body_lines(p, g, body_tmp);
                items.emplace_back();
                xml_decode_scope(p, *body, c, items.back(), nullptr);
            }
            if (!items.empty()) out.lists[g.list] = std::move(items);
            continue;
        }
        if (!line.reads()) continue;
        const FieldLine& f = *line.reads();
        if (!d.wants(f)) continue;
        XmlLocator tmp;
        const XmlLocator* loc = nullptr;
        xml_locator(p, line.locator(), loc, tmp);
        if (!xml_value(node, *loc, text)) continue;
        // A sentinel is compared with the text as resolved, not trimmed (0.9 ruling 14).
        if (f.has_absent && sentinel_text(f, text)) continue;
        d.set(f, text);
    }
    d.finish();
}

}  // namespace

Entity decode_xml(const Pack& p, const std::string& bytes) {
    xml::Node root;
    try {
        root = xml::parse(bytes);
    } catch (const xml::ParseError& ex) {
        throw Error(ErrorKind::MalformedWire, p.format, "", ex.what());
    }

    // A kind is considered only when the document's root element has its name
    // (its own `root`, else the pack's), before its `when` lines (0.6). A pack
    // with no kinds requires the pack's root (missing-root); in a pack that has
    // kinds a root matching no kind is no-kind (0.6 ruling 11).
    const std::vector<std::size_t>* candidates = nullptr;
    static const std::vector<std::size_t> no_kinds;
    if (p.kinds.empty()) {
        if (root.name != p.root)
            throw Error(ErrorKind::MissingRoot, p.format, "",
                        "expected root <" + p.root + ">, found <" + root.name + ">");
    } else {
        auto it = p.kinds_by_root.find(root.name);
        candidates = it == p.kinds_by_root.end() ? &no_kinds : &it->second;
    }

    const Kind* kind = select_decode_kind(
        p,
        [&](const WhenLine& w) {
            XmlLocator tmp;
            const XmlLocator* loc = nullptr;
            xml_locator(p, w.locator, loc, tmp);  // validated at pack load
            if (w.present) return xml_exists(root, *loc);
            std::string text;
            return xml_value(root, *loc, text) && w.holds_text(text);
        },
        candidates);

    Entity e;
    std::unordered_set<std::string> mapped_tmp;
    std::vector<LineRef> lines_tmp;
    const PackPlan* plan = plan_of(p);
    xml_decode_scope(p, scope_lines(p, kind, lines_tmp), root, e, plan ? nullptr : &mapped_tmp);
    const std::unordered_set<std::string>& mapped = plan ? plan->mapped[kind_slot(p, kind)] : mapped_tmp;
    // Residue: unmapped attributes of the root element (0.1.1 ruling 6). Unmapped
    // child elements, and what they hold, are not carried.
    for (const auto& a : root.attrs)
        if (!mapped.count("@" + a.first)) e.residue.push_back({p.format, "@" + a.first, a.second});
    if (kind) e.kind = {p.format, kind->name};
    return e;
}

namespace {
xml::Node& ensure_path(xml::Node& root, const std::vector<std::string>& path, std::size_t depth) {
    xml::Node* n = &root;
    for (std::size_t k = 0; k < depth; ++k) {
        const std::string& seg = path[k];
        xml::Node* next = nullptr;
        for (auto& c : n->children)
            if (c.name == seg) {
                next = &c;
                break;
            }
        if (!next) {
            n->children.emplace_back();
            n->children.back().name = seg;
            next = &n->children.back();
        }
        n = next;
    }
    return *n;
}

void place_xml(xml::Node& root, const XmlLocator& loc, const std::string& value) {
    xml::Node& n = ensure_path(root, loc.path, loc.path.size());
    switch (loc.kind) {
        case XmlLocator::Kind::Attr:
            for (auto& a : n.attrs)
                if (a.first == loc.name) return;
            n.attrs.emplace_back(loc.name, value);
            break;
        case XmlLocator::Kind::Text:
            if (n.has_text) return;
            n.has_text = true;
            n.text = value;
            break;
        case XmlLocator::Kind::Element: break;
    }
}

// One scope's lines written into `node`: the root element, or an item element.
// `out` keeps the slots, so the caller can tell which locators were written.
// v0.18 `element` lines: each path once, at the first line of any kind that
// addresses it or a path under it (ruling 13), in that order.
// The `element` lines of a message: the common ones, then the kind's.
std::vector<const ElementLine*> message_elements(const Pack& p, const Kind* kind) {
    std::vector<const ElementLine*> elements;
    for (const auto& el : p.elements) elements.push_back(&el);
    if (kind)
        for (const auto& el : kind->elements) elements.push_back(&el);
    return elements;
}
std::vector<ElementAt> place_elements(const std::vector<LineRef>& lines, const std::vector<const ElementLine*>& els) {
    if (els.empty()) return {};
    auto under = [](const std::vector<std::string>& path, const ElementLine& el) {
        return path.size() >= el.steps.size() && std::equal(el.steps.begin(), el.steps.end(), path.begin());
    };
    std::vector<ElementAt> out;
    for (const ElementLine* el : els) {
        bool seen = false;
        for (const auto& o : out) seen = seen || o.el->path == el->path;
        if (seen) continue;  // a second line for the same path adds nothing
        std::size_t at = el->line;
        for (const ElementLine* other : els)
            if (other->line < at && under(other->steps, *el)) at = other->line;
        for (const auto& line : lines) {
            const std::size_t ln = line.field ? line.field->line : line.group ? line.group->line : line.fixed()->line;
            if (ln >= at) continue;
            if (line.fixed() && line.fixed()->present) continue;  // names no position (ruling 19)
            XmlLocator loc;
            if (parse_xml_locator(line.locator(), loc) && under(loc.path, *el)) at = ln;
        }
        out.push_back({el, at});
    }
    std::stable_sort(out.begin(), out.end(), [](const ElementAt& a, const ElementAt& b) { return a.line < b.line; });
    return out;
}

// `placed`: the `element` lines of the message, placed (place_elements).
void xml_encode_scope(const Pack& p, const std::vector<LineRef>& lines, const EncodeSource& src, xml::Node& node,
                      TextSlots& out, const std::vector<ElementAt>* placed = nullptr) {
    Value v;
    std::vector<PartGroup> parts = part_groups(p, lines);
    static const std::vector<ElementAt> no_elements;
    const std::vector<ElementAt>& els = placed ? *placed : no_elements;
    std::size_t next_el = 0;
    auto elements_before = [&](std::size_t ln) {
        for (; next_el < els.size() && els[next_el].line <= ln; ++next_el) {
            auto& slot = out.at(els[next_el].el->path);
            slot.has = true;  // written even when nothing inside it is
        }
    };
    for (const auto& line : lines) {
        elements_before(line.field ? line.field->line : line.group ? line.group->line : line.fixed()->line);
        if (line.group) {
            // The group takes its place in line order; an absent or empty list writes nothing.
            const std::vector<Item>* items = src.list(*line.group);
            if (!items || items->empty()) continue;
            out.slots.emplace_back();
            out.slots.back().group = line.group;
            out.slots.back().items = items;
            continue;
        }
        if (PartGroup* g = part_group_of(parts, line)) {
            if (g->written) continue;
            g->written = true;
            auto& slot = out.at(line.locator());  // the token's place (0.64 ruling 8)
            slot.has = part_token(src, lines, *g, slot.value);
            continue;
        }
        if (const WhenLine* w = line.fixed()) {
            if (w->present) continue;  // `present` writes nothing
            auto& slot = out.at(w->locator);
            slot.value = w->text;
            slot.has = true;
            slot.sentinel = false;
            continue;
        }
        const FieldLine& f = *line.field;
        auto& slot = out.at(f.locator);
        if (slot.has && !slot.sentinel) {
            src.check_range(f);  // 0.56 ruling 9
            continue;
        }
        if (src.suppressed(f)) continue;  // the slot keeps its place (0.18 ruling 1)
        if (src.value(f, v)) {
            slot.value = field_text(p, f, v);
            slot.has = true;
            slot.sentinel = false;
        } else if (f.writes_sentinel() && !slot.has) {
            // An absent key writes its first sentinel (0.9); a later line whose key is present wins (ruling 16).
            slot.value = f.absent_text.front();
            slot.has = true;
            slot.sentinel = true;
        }
    }
    elements_before(static_cast<std::size_t>(-1));
    for (const auto& slot : out.slots) {
        if (slot.group) {
            const GroupLine& g = *slot.group;
            XmlLocator tmp;
            const XmlLocator* loc = nullptr;
            xml_locator(p, g.locator, loc, tmp);  // validated at pack load
            const std::string& name = loc->path.back();
            xml::Node& parent = ensure_path(node, loc->path, loc->path.size() - 1);
            std::vector<LineRef> body_tmp;
            const std::vector<LineRef>& body = body_lines(p, g, body_tmp);
            parent.children.reserve(parent.children.size() + slot.items->size());
            for (const Item& item : *slot.items) {
                parent.children.emplace_back();
                xml::Node& child = parent.children.back();
                child.name = name;
                TextSlots inner;
                xml_encode_scope(p, body, EncodeSource(p, g, item), child, inner);
            }
            continue;
        }
        if (!slot.has) continue;
        XmlLocator tmp;
        const XmlLocator* loc = nullptr;
        xml_locator(p, *slot.locator, loc, tmp);  // validated at pack load
        place_xml(node, *loc, slot.value);
    }
}
}  // namespace

std::string encode_xml(const Pack& p, const Entity& e) {
    const Kind* kind = select_encode_kind(p, e);
    TextSlots out;
    xml::Node root;
    root.name = kind && !kind->root.empty() ? kind->root : p.root;
    std::vector<LineRef> lines_tmp;
    const std::vector<LineRef>& lines = scope_lines(p, kind, lines_tmp);
    std::vector<ElementAt> placed_tmp;
    const std::vector<ElementAt>* placed = nullptr;
    if (const PackPlan* plan = plan_of(p)) {
        placed = &plan->elements[kind_slot(p, kind)];
    } else {
        placed_tmp = place_elements(lines, message_elements(p, kind));
        placed = &placed_tmp;
    }
    xml_encode_scope(p, lines, EncodeSource(p, kind, e), root, out, placed);
    std::unordered_set<std::string> residue_seen;
    for (const auto& r : e.residue) {
        if (r.format != p.format) continue;
        auto it = out.index.find(r.locator);
        if (it != out.index.end() && out.slots[it->second].has) continue;
        if (!residue_seen.insert(r.locator).second) continue;
        XmlLocator loc;
        if (!parse_xml_locator(r.locator, loc)) continue;
        place_xml(root, loc, r.value);
    }
    try {
        return xml::write(root);
    } catch (const xml::WriteError& ex) {
        throw Error(ErrorKind::TransformEncode, p.format, "", ex.what());
    }
}

// 0.25: the placed `element` lines of every kind, for the plan.
void plan_xml_elements(const Pack& p, PackPlan& plan) {
    plan.elements.resize(p.kinds.size() + 1);
    plan.elements[0] = place_elements(plan.common, message_elements(p, nullptr));
    for (std::size_t k = 0; k < p.kinds.size(); ++k)
        plan.elements[k + 1] = place_elements(plan.kinds[k], message_elements(p, &p.kinds[k]));
}

#endif  // GT_WIRE_XML

#if GT_WIRE_GEOJSON
// ---------------------------------------------------------------- geojson

namespace {
// Scalar wire text of a JSON value; false for null (field absent).
bool json_text(const json::Value& v, std::string& out) {
    switch (v.kind) {
        case json::Value::Kind::Null: return false;
        case json::Value::Kind::String:
        case json::Value::Kind::Number: out = v.text; return true;
        case json::Value::Kind::Bool: out = v.b ? "true" : "false"; return true;
        default: out = json::write(v); return true;
    }
}
}  // namespace

Entity decode_geojson(const Pack& p, const std::string& bytes) {
    json::Value doc;
    try {
        doc = json::parse(bytes);
    } catch (const json::ParseError& ex) {
        throw Error(ErrorKind::MalformedWire, p.format, "", ex.what());
    }
    if (!doc.is(json::Value::Kind::Object)) throw Error(ErrorKind::MalformedWire, p.format, "", "not a JSON object");
    if (const json::Value* t = doc.find("type"))
        if (!t->is(json::Value::Kind::String) || t->text != "Feature")
            throw Error(ErrorKind::MalformedWire, p.format, "type", "not a GeoJSON Feature");

    const json::Value* coords = nullptr;
    if (const json::Value* g = doc.find("geometry")) {
        if (g->is(json::Value::Kind::Object)) {
            const json::Value* gt = g->find("type");
            if (gt && (!gt->is(json::Value::Kind::String) || gt->text != "Point"))
                throw Error(ErrorKind::MalformedWire, p.format, "geometry", "geometry is not a Point");
            coords = g->find("coordinates");
            if (coords && !coords->is(json::Value::Kind::Array))
                throw Error(ErrorKind::MalformedWire, p.format, "geometry", "coordinates is not an array");
        } else if (!g->is(json::Value::Kind::Null)) {
            throw Error(ErrorKind::MalformedWire, p.format, "geometry", "geometry is not an object");
        }
    }
    const json::Value* props = doc.find("properties");
    if (props && !props->is(json::Value::Kind::Object) && !props->is(json::Value::Kind::Null))
        throw Error(ErrorKind::MalformedWire, p.format, "properties", "properties is not an object");
    if (props && props->is(json::Value::Kind::Null)) props = nullptr;

    auto lookup = [&](const GeoLocator& loc) -> const json::Value* {
        auto slot = [&](std::size_t k) { return coords && coords->items.size() > k ? &coords->items[k] : nullptr; };
        switch (loc.kind) {
            case GeoLocator::Kind::Lon: return slot(0);
            case GeoLocator::Kind::Lat: return slot(1);
            case GeoLocator::Kind::Alt: return slot(2);
            case GeoLocator::Kind::Property: return props ? props->find(loc.name) : nullptr;
            case GeoLocator::Kind::Member: return doc.find(loc.name);
        }
        return nullptr;
    };

    const Kind* kind = select_decode_kind(p, [&](const WhenLine& w) {
        GeoLocator tmp;
        const GeoLocator* loc = nullptr;
        geo_locator(p, w.locator, loc, tmp);  // validated at pack load
        const json::Value* v = lookup(*loc);
        if (!v || v->is(json::Value::Kind::Null)) return false;
        return w.present || json_when_matches(w, *v);
    });

    Entity e;
    Decoder d(p, e);
    std::unordered_set<std::string> mapped_props, mapped_members;
    std::vector<LineRef> lines_tmp;
    for (const auto& line : scope_lines(p, kind, lines_tmp)) {
        GeoLocator tmp;
        const GeoLocator* locp = nullptr;
        geo_locator(p, line.locator(), locp, tmp);
        const GeoLocator& loc = *locp;
        if (line.maps()) {
            if (loc.kind == GeoLocator::Kind::Property) mapped_props.insert(loc.name);
            else if (loc.kind == GeoLocator::Kind::Member) mapped_members.insert(loc.name);
        }
        if (line.group) {
            // The list is present when the member exists and is an array; `null` is absent.
            const json::Value* v = lookup(loc);
            if (v && !v->is(json::Value::Kind::Null))
                e.lists[line.group->list] = json_decode_items(p, *line.group, *v, true);
            continue;
        }
        const FieldLine* read = line.reads();
        if (!read) continue;
        const json::Value* v = lookup(loc);
        std::string text;
        if (v && read->has_absent && json_raw_text(*v, text) && sentinel_text(*read, text)) continue;
        if (v && transform_is_text_scale(read->transform) && !v->is(json::Value::Kind::Null) &&
            !v->is(json::Value::Kind::Number)) {
            // scale and iscale read a number, on geojson as on json (0.15 ruling 23).
            d.fail(*read, std::string("the member is not a number, which transform '") +
                                    transform_name(read->transform) + "' reads");
            continue;
        }
        // codestr and codenum read a string (0.46 ruling 11).
        if (v && transform_is_code(read->transform) && !v->is(json::Value::Kind::Null) &&
            !v->is(json::Value::Kind::String)) {
            d.fail(*read, std::string("the member is not a string, which transform '") +
                                    transform_name(read->transform) + "' reads");
            continue;
        }
        if (v && v->is(json::Value::Kind::Number)) d.set_json_number(*read, v->text);
        else if (v && json_text(*v, text)) d.set(*read, text);
    }
    // Residue keeps its 0.1 form (0.5 ruling 28, 0.6 ruling 13): a string or a
    // number keeps its text as written and encode writes it back as a string;
    // an array or an object comes back as it was; `null` is dropped. Of two
    // members with one name, the last value is used at the first position.
    auto residue_of = [&](const json::Value& obj, const std::string& prefix,
                          const std::unordered_set<std::string>& mapped, bool top) {
        std::unordered_map<std::string, std::size_t> last;
        for (std::size_t k = 0; k < obj.keys.size(); ++k) last[obj.keys[k]] = k;
        std::unordered_set<std::string> seen;
        for (std::size_t k = 0; k < obj.keys.size(); ++k) {
            const std::string& name = obj.keys[k];
            if (top && (name == "type" || name == "geometry" || name == "properties")) continue;
            if (mapped.count(name) || !seen.insert(name).second) continue;
            const json::Value& v = obj.items[last[name]];
            const bool structured = v.is(json::Value::Kind::Array) || v.is(json::Value::Kind::Object);
            std::string text;
            if (structured) text = json::write_as_written(v);
            else if (!json_text(v, text)) continue;
            e.residue.push_back({p.format, prefix + name, text, structured});
        }
    };
    if (props) residue_of(*props, "properties.", mapped_props, false);
    residue_of(doc, "", mapped_members, true);
    d.finish();
    if (kind) e.kind = {p.format, kind->name};
    return e;
}

std::string encode_geojson(const Pack& p, const Entity& e) {
    const Kind* kind = select_encode_kind(p, e);
    const EncodeSource src(p, kind, e);
    std::string lon, lat, alt;
    bool has_lon = false, has_lat = false, has_alt = false;
    // A coordinate holding a sentinel: a later line whose key is present writes over it.
    bool sen_lon = false, sen_lat = false, sen_alt = false;
    TextSlots props, members;  // locator -> JSON text
    Value v;

    std::vector<LineRef> lines_tmp;
    const std::vector<LineRef>& lines = scope_lines(p, kind, lines_tmp);
    std::vector<PartGroup> parts = part_groups(p, lines);
    for (const auto& line : lines) {
        GeoLocator tmp;
        const GeoLocator* locp = nullptr;
        geo_locator(p, line.locator(), locp, tmp);  // validated at pack load
        const GeoLocator& loc = *locp;
        if (PartGroup* g = part_group_of(parts, line)) {
            if (g->written) continue;
            g->written = true;
            auto& slot = (loc.kind == GeoLocator::Kind::Property ? props : members).at(line.locator());
            std::string token;
            slot.has = part_token(src, lines, *g, token);
            slot.value = json::quote(token);
            continue;
        }
        if (const WhenLine* w = line.fixed()) {
            if (w->present) continue;  // a property or a member, checked at load
            auto& slot = (loc.kind == GeoLocator::Kind::Property ? props : members).at(w->locator);
            slot.value = json_when_text(*w);
            slot.has = true;
            slot.sentinel = false;
            slot.null = false;
            continue;
        }
        if (line.group) {
            // An array at the member; an empty list writes `[]`, an absent one nothing.
            auto& slot = (loc.kind == GeoLocator::Kind::Property ? props : members).at(line.group->locator);
            const std::vector<Item>* items = src.list(*line.group);
            if ((slot.has && !slot.sentinel) || !items) continue;
            slot.value = json_encode_items(p, *line.group, *items, true);
            slot.has = true;
            slot.sentinel = false;
            slot.null = false;
            continue;
        }
        const FieldLine& f = *line.field;
        TextSlots::Slot* slot = nullptr;
        bool taken = false, sentinel = false, null_here = false;
        switch (loc.kind) {
            case GeoLocator::Kind::Lon: taken = has_lon; sentinel = sen_lon; break;
            case GeoLocator::Kind::Lat: taken = has_lat; sentinel = sen_lat; break;
            case GeoLocator::Kind::Alt: taken = has_alt; sentinel = sen_alt; break;
            case GeoLocator::Kind::Property:
            case GeoLocator::Kind::Member:
                slot = &(loc.kind == GeoLocator::Kind::Property ? props : members).at(f.locator);
                taken = slot->has;
                sentinel = slot->sentinel;
                null_here = slot->null;
                break;
        }
        if (taken && !sentinel) {
            src.check_range(f);  // 0.56 ruling 9
            continue;
        }
        if (src.suppressed(f)) continue;  // the member keeps its place (0.18 ruling 1)
        std::string jv;
        bool writes_sentinel = false;
        if (src.value(f, v)) {
            std::string text = field_text(p, f, v);
            jv = transform_is_textual(f.transform) ? json::quote(text) : text;
        } else if (f.writes_sentinel() && (!taken || null_here)) {
            // The first sentinel, typed as a `when` value is (0.9). On `lon` and
            // `lat` it counts as a value, so `geometry` is written (ruling 10).
            jv = f.absent_json;
            writes_sentinel = true;
        } else if (f.null_member && !taken && slot) {
            // v0.56: no line has written a value here; a later line may still (ruling 1).
            slot->value = "null";
            slot->has = true;
            slot->sentinel = true;
            slot->null = true;
            continue;
        } else {
            continue;
        }
        switch (loc.kind) {
            case GeoLocator::Kind::Lon: lon = jv; has_lon = true; sen_lon = writes_sentinel; break;
            case GeoLocator::Kind::Lat: lat = jv; has_lat = true; sen_lat = writes_sentinel; break;
            case GeoLocator::Kind::Alt: alt = jv; has_alt = true; sen_alt = writes_sentinel; break;
            default:
                slot->value = std::move(jv);
                slot->has = true;
                slot->sentinel = writes_sentinel;
                slot->null = false;
                break;
        }
    }
    // Residue of this format, in input order, after the mapped members.
    std::vector<std::pair<std::string, std::string>> rprops, rmembers;
    std::unordered_set<std::string> residue_seen;
    for (const auto& r : e.residue) {
        if (r.format != p.format) continue;
        GeoLocator loc;
        if (!parse_geo_locator(r.locator, loc)) continue;
        if (loc.kind != GeoLocator::Kind::Property && loc.kind != GeoLocator::Kind::Member) continue;
        TextSlots& in = loc.kind == GeoLocator::Kind::Property ? props : members;
        auto it = in.index.find(r.locator);
        if (it != in.index.end() && in.slots[it->second].has) continue;
        if (!residue_seen.insert(r.locator).second) continue;
        (loc.kind == GeoLocator::Kind::Property ? rprops : rmembers)
            .emplace_back(loc.name, r.structured ? r.value : json::quote(r.value));
    }
    auto name_of = [&p](const std::string& locator) {
        GeoLocator tmp;
        const GeoLocator* loc = nullptr;
        geo_locator(p, locator, loc, tmp);
        return loc->name;
    };

    std::string out = "{\"type\":\"Feature\",\"geometry\":";
    if (has_lon && has_lat) {
        out += "{\"type\":\"Point\",\"coordinates\":[" + lon + "," + lat;
        if (has_alt) out += "," + alt;
        out += "]}";
    } else {
        out += "null";
    }
    out += ",\"properties\":{";
    bool first = true;
    for (const auto& slot : props.slots) {
        if (!slot.has) continue;
        if (!first) out += ',';
        first = false;
        out += json::quote(name_of(*slot.locator)) + ":" + slot.value;
    }
    for (const auto& kv : rprops) {
        if (!first) out += ',';
        first = false;
        out += json::quote(kv.first) + ":" + kv.second;
    }
    out += "}";
    for (const auto& slot : members.slots)
        if (slot.has) out += "," + json::quote(name_of(*slot.locator)) + ":" + slot.value;
    for (const auto& kv : rmembers) out += "," + json::quote(kv.first) + ":" + kv.second;
    out += "}";
    return out;
}

#endif  // GT_WIRE_GEOJSON

#if GT_WIRE_BITS
// ---------------------------------------------------------------- bits

namespace {

struct BitRange {
    std::uint64_t start = 0;  // bit offset in the message
    std::uint32_t len = 0;
    std::uint64_t end() const { return start + len; }
};

// <word>:<pos>:<len> addresses `len` bits from bit word * word_bytes * 8 + pos of
// the message; the field may run past its word (0.5).
BitRange bit_range(const Pack& p, const std::string& locator) {
    BitsLocator tmp;
    const BitsLocator* loc = nullptr;
    bits_locator(p, locator, loc, tmp);  // validated at pack load
    BitRange r;
    r.start = static_cast<std::uint64_t>(loc->word) * p.word_bytes * 8 + loc->pos;
    r.len = loc->len;
    return r;
}

}  // namespace

// lsb: bit i is bit (i mod 8) of byte (i div 8), a value's low bit first.
// msb: bit i is bit 7 - (i mod 8) of byte (i div 8), a value's high bit first.
std::uint64_t read_bits(const std::string& data, std::uint64_t start, std::uint32_t len, BitMode msb) {
    std::uint64_t raw = 0;
    for (std::uint32_t k = 0; k < len; ++k) {
        const std::uint64_t g = start + k;
        const std::uint8_t byte = static_cast<std::uint8_t>(data[static_cast<std::size_t>(g / 8)]);
        const std::uint64_t bit = (byte >> (msb.pos_msb ? 7 - g % 8 : g % 8)) & 1u;
        if (msb.val_msb) raw = (raw << 1) | bit;
        else raw |= bit << k;
    }
    return raw;
}

void write_bits(std::string& data, std::uint64_t start, std::uint32_t len, std::uint64_t raw, BitMode msb) {
    for (std::uint32_t k = 0; k < len; ++k) {
        const std::uint64_t g = start + k;
        char& byte = data[static_cast<std::size_t>(g / 8)];
        const std::uint8_t mask = static_cast<std::uint8_t>(1u << (msb.pos_msb ? 7 - g % 8 : g % 8));
        const bool bit = ((raw >> (msb.val_msb ? len - 1 - k : k)) & 1u) != 0;
        byte = static_cast<char>(bit ? (static_cast<std::uint8_t>(byte) | mask)
                                     : (static_cast<std::uint8_t>(byte) & static_cast<std::uint8_t>(~mask)));
    }
}

// `swap`: the bytes of a `len`-bit value (len a multiple of 8) in reverse order.
std::uint64_t swap_bytes(std::uint64_t raw, std::uint32_t len) {
    std::uint64_t out = 0;
    for (std::uint32_t k = 0; k < len / 8; ++k) out = (out << 8) | ((raw >> (8 * k)) & 0xFFu);
    return out;
}

namespace {

// v0.17: the gate block a line belongs to (-1 outside any). Only `field` and
// `const` lines may stand in a block.
int line_gate(const LineRef& line) {
    return line.field ? line.field->gate : line.konst ? line.konst->gate : -1;
}

// Is a line of gate block `gate` part of the scope as `held` says?
bool gate_on(int gate, const std::vector<char>* held) {
    return gate < 0 || (held && (*held)[static_cast<std::size_t>(gate)] != 0);
}

// The furthest bit one scope's own lines reach, counted from the scope's first
// bit: every `field`, `when` and `const`, and the count locator of every group.
// On decode an `optional` field does not count: the input need not reach it.
// The lines of a gate block count only when it holds; on encode the locator of
// a held gate counts too (0.17).
std::uint64_t fixed_extent(const Pack& p, const std::vector<LineRef>& lines, bool decode,
                           const std::vector<char>* held = nullptr, const std::vector<int>* gates = nullptr) {
    std::uint64_t end = 0;
    for (const auto& line : lines) {
        if (line.group) {
            if (!line.group->count_fixed) end = std::max(end, line.group->count_start + line.group->count_len);
            continue;
        }
        if (!gate_on(line_gate(line), held)) continue;
        if (decode && line.field && line.field->optional) continue;
        end = std::max(end, bit_range(p, line.locator()).end());
    }
    if (gates && held)
        for (int id : *gates)
            if ((*held)[static_cast<std::size_t>(id)]) {
                const GateBlock& b = p.gates[static_cast<std::size_t>(id)];
                end = std::max(end, b.start + b.len);
            }
    return end;
}

std::size_t whole_words(const Pack& p, std::uint64_t bits) {
    const std::uint64_t word_bits = static_cast<std::uint64_t>(p.word_bytes) * 8;
    return static_cast<std::size_t>((bits + word_bits - 1) / word_bits * p.word_bytes);
}

// Evaluate the gate blocks `gates` (line order, so an enclosing block comes
// before the blocks nested in it) of a scope at bit `base` of `data`. A nested
// block holds only when its enclosing block does. A gate any of whose bits lies
// beyond `data` does not hold, or, with `beyond_zero` (encode, step 4), reads
// those bits as 0.
void eval_gates(const Pack& p, const std::string& data, BitMode msb, std::uint64_t base, const std::vector<int>& gates,
                bool beyond_zero, std::vector<char>& held, std::uint64_t have_bits = ~std::uint64_t{0}) {
    // The input's bits: the whole bytes, or under armor (0.14) the 6 bits a character.
    const std::uint64_t have = std::min<std::uint64_t>(static_cast<std::uint64_t>(data.size()) * 8, have_bits);
    for (int id : gates) {
        const GateBlock& b = p.gates[static_cast<std::size_t>(id)];
        char& h = held[static_cast<std::size_t>(id)];
        h = 0;
        if (b.parent >= 0 && !held[static_cast<std::size_t>(b.parent)]) continue;
        const std::uint64_t start = base + b.start;
        std::uint64_t raw = 0;
        if (start + b.len <= have) {
            raw = read_bits(data, start, b.len, msb);
        } else {
            if (!beyond_zero) continue;
            for (std::uint32_t k = 0; k < b.len; ++k) {
                const std::uint64_t g = start + k;
                std::uint64_t bit = 0;
                if (g < have) bit = (static_cast<std::uint8_t>(data[static_cast<std::size_t>(g / 8)]) >> (msb.pos_msb ? 7 - g % 8 : g % 8)) & 1u;
                if (msb.val_msb) raw = (raw << 1) | bit;
                else raw |= bit << k;
            }
        }
        h = b.matches(raw) ? 1 : 0;
    }
}

struct BitsIn {
    const Pack& p;
    const std::string& data;
    BitMode msb;
    std::uint64_t have;  // bits of input
    // The first transform failure. It is kept until the whole message has been
    // walked, so that input too short for its items is malformed-wire first.
    bool failed = false;
    std::string fail_locator, fail_detail;

    [[noreturn]] void too_short(const std::string& what, std::uint64_t need) const {
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    what + " needs " + std::to_string((need + 7) / 8) + " bytes, got " + std::to_string(data.size()));
    }
};

// One scope's lines read from bit `base` of the message: the message itself
// (base 0) or one item. Returns the bit after the furthest one the scope
// requires, which for an item whose last group is counted by a locator is where
// the next item starts. `gates`: the scope's gate blocks (0.17).
std::uint64_t bits_decode_scope(BitsIn& in, const std::vector<LineRef>& lines, const std::vector<int>& gates,
                                std::uint64_t base, Item& out, const std::string& what) {
    const Pack& p = in.p;
    // A gate is read like a `when`: it does not count toward the length, and a
    // line of a block that does not hold is a line whose locator is absent.
    std::vector<char> held(gates.empty() ? 0 : p.gates.size(), 0);
    if (!gates.empty()) eval_gates(p, in.data, in.msb, base, gates, false, held, in.have);
    std::uint64_t end = base + fixed_extent(p, lines, true, &held);
    if (end > in.have) in.too_short(what, end);

    Decoder d(p, out);
    for (const auto& line : lines) {
        if (!line.field) continue;
        const FieldLine& f = *line.field;
        if (!gate_on(f.gate, &held)) continue;
        if (!d.wants(f)) continue;
        BitRange r = bit_range(p, f.locator);
        r.start += base;
        if (r.end() > in.have) continue;  // an `optional` field beyond the input is absent
        if (f.has_absent) {
            // The raw value after `swap`, before `trim`, a table and the transform (0.9 ruling 2).
            std::uint64_t raw = read_bits(in.data, r.start, r.len, in.msb);
            if (f.swap) raw = swap_bytes(raw, r.len);
            if (sentinel_num(f, raw)) continue;
        }
        try {
            Value text;
            if (decode_bits_text(f, in.data, r.start, r.len, in.msb, text)) {
                d.put(f, text);
            } else {
                std::uint64_t raw = read_bits(in.data, r.start, r.len, in.msb);
                if (f.swap) raw = swap_bytes(raw, r.len);
                d.put(f, decode_bits_value(f, raw, r.len));
            }
        } catch (const std::invalid_argument& ex) {
            d.fail(f, ex.what());
        }
    }

    // The groups, in line order: `count` items back to back. The list is always present.
    for (const auto& line : lines) {
        if (!line.group) continue;
        const GroupLine& g = *line.group;
        const std::uint64_t count =
            g.count_fixed ? g.count_n : read_bits(in.data, base + g.count_start, g.count_len, in.msb);
        const DiscardGuard discarded(out, g.list);  // v0.34: a list a layered decode discards
        std::vector<Item>& items = out.lists[g.list];
        give_back_items(count_items(items));
        items.clear();
        // 0.11 ruling 7d: the count is compared with the limit before any item is
        // read. A count the pack states is not read from the wire, so a
        // discarded list is not compared by it (ruling 7 of 0.34).
        take_items(p, g.list, count, !g.count_fixed);
        std::vector<LineRef> body_tmp;
        const std::vector<LineRef>& body = body_lines(p, g, body_tmp);
        const std::string item_what = "an item of the group '" + g.list + "'";
        std::uint64_t at = base + g.bits_start;
        for (std::uint64_t k = 0; k < count; ++k) {
            if (at + g.item_bits > in.have) in.too_short(item_what, at + g.item_bits);
            items.emplace_back();
            const std::uint64_t used = bits_decode_scope(in, body, g.gates, at, items.back(), item_what);
            at = std::max(at + g.item_bits, used);
        }
        // 0.52 ruling 18: a group with no items extends the message to its start.
        if (at > in.have) in.too_short("the start of the group '" + g.list + "'", at);
        end = std::max(end, at);
    }

    try {
        d.finish();
    } catch (const Error& ex) {
        if (!in.failed) {
            in.failed = true;
            in.fail_locator = ex.locator();
            in.fail_detail = ex.detail();
        }
    }
    return end;
}

// Step 6 of a gated scope (0.17), checked once on the final output.
struct GateCheck {
    std::uint64_t base = 0;
    const std::vector<int>* gates = nullptr;
    std::vector<char> held;  // the held blocks of step 4
};

struct BitsOut {
    const Pack& p;
    std::string data;
    BitMode msb;
    // v0.14: the length L of armored output, one more than the highest bit of
    // any line written, an `optional` field with no value aside.
    std::uint64_t armor_end = 0;
    std::vector<GateCheck> checks;  // v0.17

    void reach(std::uint64_t bits) {
        const std::size_t bytes = static_cast<std::size_t>((bits + 7) / 8);
        if (data.size() < bytes) data.resize(bytes, '\0');
    }
};

bool overlaps(const std::vector<BitRange>& ranges, std::uint64_t start, std::uint64_t len) {
    for (const auto& r : ranges)
        if (r.start < start + len && start < r.end()) return true;
    return false;
}

// The sentinels and the `field` lines of a scope written into `data` from bit
// `base`; a line of a gate block is written when `held` says the block holds.
// `present`, when given, receives the ranges of the lines whose key is present.
void write_field_lines(const Pack& p, std::string& data, BitMode msb, const std::vector<LineRef>& lines,
                       std::uint64_t base, const EncodeSource& src, const std::vector<char>* held,
                       std::vector<BitRange>* present) {
    // An absent key with `absent` writes its first sentinel; a line whose key is
    // present wins over a sentinel whatever their order (0.9 ruling 16), so the
    // sentinels are written first.
    Value mv;
    for (auto it = lines.rbegin(); it != lines.rend(); ++it) {
        if (!it->field || !it->field->writes_sentinel() || !gate_on(it->field->gate, held)) continue;
        const FieldLine& f = *it->field;
        if (src.suppressed(f) || src.has_value(f)) continue;
        BitRange r = bit_range(p, f.locator);
        r.start += base;
        std::uint64_t raw = f.absent_num.front();
        if (f.swap) raw = swap_bytes(raw, r.len);
        write_bits(data, r.start, r.len, raw, msb);
    }
    // Where two present fields cover the same bits the earlier line's value holds
    // (0.5 ruling 5): write the lines last to first. Absent fields without
    // `absent` leave zero bits.
    for (auto it = lines.rbegin(); it != lines.rend(); ++it) {
        if (!it->field || !gate_on(it->field->gate, held)) continue;
        const FieldLine& f = *it->field;
        if (src.suppressed(f) || !src.value(f, mv)) continue;  // zero bits (0.18 ruling 1)
        BitRange r = bit_range(p, f.locator);
        r.start += base;
        if (present && src.e.fields.count(f.key)) present->push_back(r);
        try {
            if (!encode_bits_text(f, mv, data, r.start, r.len, msb)) {
                std::uint64_t raw = encode_bits_value(f, mv, r.len);
                if (f.swap) raw = swap_bytes(raw, r.len);
                write_bits(data, r.start, r.len, raw, msb);
            }
        } catch (const std::invalid_argument& ex) {
            throw Error(ErrorKind::TransformEncode, p.format, f.locator, f.key + ": " + ex.what());
        }
    }
}

// `when` and `const` values are written over any field, so the output decodes
// as the same kind. `written`, when given, receives their ranges.
// v0.20 ruling 3: a `when` keeps the value of a field line with a present key
// that covers exactly its bits when that value matches it; otherwise its first
// value is written.
void write_fixed_lines(const Pack& p, std::string& data, BitMode msb, const std::vector<LineRef>& lines,
                       std::uint64_t base, const std::vector<char>* held, std::vector<BitRange>* written,
                       const EncodeSource& src) {
    for (const auto& line : lines) {
        const WhenLine* w = line.fixed();
        if (!w || !gate_on(line_gate(line), held)) continue;
        BitRange r = bit_range(p, w->locator);
        r.start += base;
        if (line.when) {
            bool keep = false;
            for (const auto& other : lines) {
                if (!other.field || !gate_on(other.field->gate, held) || !src.e.fields.count(other.field->key) ||
                    src.suppressed(*other.field))
                    continue;
                BitRange fr = bit_range(p, other.field->locator);
                fr.start += base;
                if (fr.start == r.start && fr.len == r.len) {
                    keep = w->holds_number(read_bits(data, r.start, r.len, msb));
                    break;
                }
            }
            if (keep) {
                if (written) written->push_back(r);
                continue;
            }
        }
        write_bits(data, r.start, r.len, w->number, msb);
        if (written) written->push_back(r);
    }
}

// The gate value step 3 gives a block: the first listed value, or for `!` the
// smallest value not listed. False when the list names every value.
bool gate_value(const GateBlock& b, std::uint64_t& out) {
    if (!b.negated) {
        out = b.values.front();
        return true;
    }
    const std::uint64_t max = b.len >= 64 ? ~std::uint64_t{0} : (std::uint64_t{1} << b.len) - 1;
    for (std::uint64_t v = 0;; ++v) {
        if (std::find(b.values.begin(), b.values.end(), v) == b.values.end()) {
            out = v;
            return true;
        }
        if (v == max) return false;
    }
}

// v0.14: a scope's contribution to the length L of armored output: every
// `field`, `when` and `const` line written (an `optional` field whose key is
// absent aside, unless a sentinel is written for it: 0.14 ruling 12), the
// count of a locator-counted group, and, with gate blocks (0.17), only the
// lines outside any block and those of held blocks, with the held blocks'
// gate locators.
std::uint64_t armor_extent(const Pack& p, const std::vector<LineRef>& lines, const std::vector<int>& gates,
                           std::uint64_t base, const EncodeSource& src, const std::vector<char>* held) {
    std::uint64_t end = 0;
    for (const auto& line : lines) {
        if (line.group) {
            if (!line.group->count_fixed) end = std::max(end, base + line.group->count_start + line.group->count_len);
            continue;
        }
        if (!gate_on(line_gate(line), held)) continue;
        // An `optional` field counts only when it is written (0.17 ruling 14); one
        // suppressed by `with` writes nothing, not even its sentinel (0.18 ruling 1).
        if (line.field && line.field->optional &&
            (src.suppressed(*line.field) || (!line.field->writes_sentinel() && !src.has_value(*line.field))))
            continue;
        end = std::max(end, base + bit_range(p, line.locator()).end());
    }
    if (held)
        for (int id : gates)
            if ((*held)[static_cast<std::size_t>(id)]) {
                const GateBlock& b = p.gates[static_cast<std::size_t>(id)];
                end = std::max(end, base + b.start + b.len);
            }
    return end;
}

// One scope's lines written from bit `base`. Returns the bit after the furthest
// one written or left zero by the scope. `gates`: the scope's gate blocks (0.17).
std::uint64_t bits_encode_scope(BitsOut& out, const std::vector<LineRef>& lines, const std::vector<int>& gates,
                                std::uint64_t base, const EncodeSource& src) {
    const Pack& p = out.p;
    std::vector<char> held_store;
    const std::vector<char>* held = nullptr;
    std::vector<std::uint64_t> gv;    // step 3: the gate value of each block that got one
    std::vector<char> has_gv;
    std::vector<BitRange> present;    // step 5: the bits a line with a present key covers
    if (!gates.empty()) {
        const std::size_t n = p.gates.size();
        // Step 1: a block is open when one of its `field` lines, or a line of a
        // nested open block, maps a key the entity (or the item) holds.
        std::vector<char> open(n, 0);
        for (const auto& line : lines)
            if (line.field && line.field->gate >= 0 && src.e.fields.count(line.field->key) &&
                !src.suppressed(*line.field))
                for (int g = line.field->gate; g >= 0 && !open[static_cast<std::size_t>(g)];
                     g = p.gates[static_cast<std::size_t>(g)].parent)
                    open[static_cast<std::size_t>(g)] = 1;
        // Step 2: the lines outside any block. A line with a present key, a
        // `const`, a `when` or a group count writes its bits; a `default` or a
        // sentinel does not (ruling 11: the union of the ranges).
        std::string bits = out.data;
        const std::vector<char> outside(n, 0);
        std::vector<BitRange> written;
        const std::size_t need = static_cast<std::size_t>((base + fixed_extent(p, lines, false, &outside) + 7) / 8);
        if (bits.size() < need) bits.resize(need, '\0');
        write_field_lines(p, bits, out.msb, lines, base, src, &outside, &written);
        write_fixed_lines(p, bits, out.msb, lines, base, &outside, &written, src);
        for (const auto& line : lines)
            if (line.group && !line.group->count_fixed)
                written.push_back({base + line.group->count_start, line.group->count_len});
        // Step 3: in line order, each open block none of whose gate bits is
        // written gets its gate value, and those bits are then written.
        gv.assign(n, 0);
        has_gv.assign(n, 0);
        std::uint64_t gate_end = 0;
        for (int id : gates) {
            const GateBlock& b = p.gates[static_cast<std::size_t>(id)];
            gate_end = std::max(gate_end, base + b.start + b.len);
            if (!open[static_cast<std::size_t>(id)] || overlaps(written, base + b.start, b.len)) continue;
            std::uint64_t v = 0;
            if (!gate_value(b, v)) continue;
            gv[static_cast<std::size_t>(id)] = v;
            has_gv[static_cast<std::size_t>(id)] = 1;
            const std::size_t bytes = static_cast<std::size_t>((base + b.start + b.len + 7) / 8);
            if (bits.size() < bytes) bits.resize(bytes, '\0');
            write_bits(bits, base + b.start, b.len, v, out.msb);
            written.push_back({base + b.start, b.len});
        }
        // Step 4: each block evaluated on those bits, as decode evaluates it;
        // bits nothing wrote read as 0.
        held_store.assign(n, 0);
        eval_gates(p, bits, out.msb, base, gates, true, held_store);
        held = &held_store;
        // Step 6, second half: a key the entity holds mapped only by lines of
        // blocks that are not held.
        for (const auto& line : lines) {
            // A line suppressed by `with` does not map its key (0.18 ruling 1).
            if (!line.field || !src.e.fields.count(line.field->key) || src.suppressed(*line.field)) continue;
            bool mapped = false;
            for (const auto& other : lines)
                if (other.field && other.field->key == line.field->key && gate_on(other.field->gate, held) &&
                    !src.suppressed(*other.field)) {
                    mapped = true;
                    break;
                }
            if (!mapped)
                throw Error(ErrorKind::TransformEncode, p.format, line.field->locator,
                            line.field->key + ": every line that maps the key is in a gate block that does not hold");
        }
    }

    std::uint64_t end = base + fixed_extent(p, lines, false, held, held ? &gates : nullptr);
    out.reach(end);
    if (p.armor_sixbit) out.armor_end = std::max(out.armor_end, armor_extent(p, lines, gates, base, src, held));

    // Step 5: the lines outside any block and those of the held blocks; a held
    // block's gate value over the bits of a `default` or a sentinel and under
    // those of a line with a present key, a `const` or a `when` (ruling 7).
    write_field_lines(p, out.data, out.msb, lines, base, src, held, held ? &present : nullptr);
    if (held) {
        for (int id : gates) {
            const std::size_t i = static_cast<std::size_t>(id);
            if (!held_store[i] || !has_gv[i]) continue;
            const GateBlock& b = p.gates[i];
            for (std::uint32_t k = 0; k < b.len; ++k) {
                const std::uint64_t bit = base + b.start + k;
                if (overlaps(present, bit, 1)) continue;
                const std::uint64_t one = (gv[i] >> (out.msb.val_msb ? b.len - 1 - k : k)) & 1u;
                write_bits(out.data, bit, 1, one, out.msb);
            }
        }
    }
    write_fixed_lines(p, out.data, out.msb, lines, base, held, nullptr, src);

    // The groups, in line order: the count over any field on its bits, then the
    // items back to back.
    for (const auto& line : lines) {
        if (!line.group) continue;
        const GroupLine& g = *line.group;
        const std::vector<Item>* items = src.list(g);
        const std::uint64_t n = items ? items->size() : 0;
        if (g.count_fixed) {
            if (!items)
                throw Error(ErrorKind::TransformEncode, p.format, g.locator,
                            "the list '" + g.list + "' is absent and the group has the fixed count " +
                                std::to_string(g.count_n));
            if (n != g.count_n)
                throw Error(ErrorKind::TransformEncode, p.format, g.locator,
                            "the list '" + g.list + "' has " + std::to_string(n) +
                                " items and the group has the fixed count " + std::to_string(g.count_n));
        } else {
            if (g.count_len < 64 && (n >> g.count_len) != 0)
                throw Error(ErrorKind::TransformEncode, p.format, g.count_locator,
                            "the list '" + g.list + "' has " + std::to_string(n) + " items, which does not fit the " +
                                std::to_string(g.count_len) + " bits of its count");
            write_bits(out.data, base + g.count_start, g.count_len, n, out.msb);
        }
        std::uint64_t at = base + g.bits_start;
        if (items) {
            std::vector<LineRef> body_tmp;
            const std::vector<LineRef>& body = body_lines(p, g, body_tmp);
            for (const Item& item : *items) {
                out.reach(at + g.item_bits);
                out.armor_end = std::max(out.armor_end, at + g.item_bits);
                const std::uint64_t used = bits_encode_scope(out, body, g.gates, at, EncodeSource(p, g, item));
                at = std::max(at + g.item_bits, used);
            }
        }
        out.armor_end = std::max(out.armor_end, at);  // 0.52 ruling 18: at least the group's start
        end = std::max(end, at);
    }
    if (held) out.checks.push_back({base, &gates, std::move(held_store)});
    return end;
}

}  // namespace

// The gate blocks of the message: the common ones, then the selected kind's.
std::vector<int> message_gates(const Pack& p, const Kind* kind) {
    std::vector<int> out = p.common_gates;
    if (kind) out.insert(out.end(), kind->gates.begin(), kind->gates.end());
    return out;
}

namespace {
// message_gates from the plan; `tmp` holds them when there is none.
const std::vector<int>& plan_gates(const Pack& p, const Kind* kind, std::vector<int>& tmp) {
    if (const PackPlan* plan = plan_of(p)) return plan->gates[kind_slot(p, kind)];
    tmp = message_gates(p, kind);
    return tmp;
}
}  // namespace

Entity decode_bits(const Pack& p, const std::string& bytes, bool exact) {
    // Hex text in, whitespace ignored, even nibble count (engine-spec.md, I/O);
    // or, under `armor sixbit`, six bits a character (0.14), every one checked here.
    std::uint64_t armored = 0;
    const std::string data = p.armor_sixbit ? armor_to_bytes(p, bytes, armored) : hex_to_bytes(p, bytes);
    BitsIn in{p, data, bit_mode(p.bit_order),
              p.armor_sixbit ? armored : static_cast<std::uint64_t>(data.size()) * 8, false, {}, {}};

    // A `when` any of whose bits lies beyond the input does not hold.
    const Kind* kind = select_decode_kind(p, [&](const WhenLine& w) {
        const BitRange r = bit_range(p, w.locator);
        return r.end() <= in.have && w.holds_number(read_bits(data, r.start, r.len, in.msb));
    });

    // The message is as many whole words as the furthest required bit reaches,
    // the items of its groups included. Longer input is accepted and the extra
    // bytes ignored; shorter is malformed.
    const std::string what = "the message" + (kind ? " of kind '" + kind->name + "'" : std::string());
    Entity e;
    begin_message(e);  // v0.34: the inner message of a layered decode
    std::vector<LineRef> lines_tmp;
    std::vector<int> gates_tmp;
    const std::vector<LineRef>& lines = scope_lines(p, kind, lines_tmp);
    const std::vector<int>& gates = plan_gates(p, kind, gates_tmp);
    const std::uint64_t end = bits_decode_scope(in, lines, gates, 0, e, what);
    // Under armor the message is any number of bits: whole words are not required.
    const std::size_t need = p.armor_sixbit ? 0 : whole_words(p, end);
    if (data.size() < need)
        throw Error(ErrorKind::MalformedWire, p.format, "",
                    what + " is " + std::to_string(need) + " bytes, got " + std::to_string(data.size()));
    if (exact) {
        // v0.34 ruling 14: the furthest bit of the lines that count, an `optional`
        // line and the gates of held blocks included; the groups are in `end`.
        std::vector<char> held(gates.empty() ? 0 : p.gates.size(), 0);
        if (!gates.empty()) eval_gates(p, data, in.msb, 0, gates, false, held, in.have);
        const std::size_t stop =
            whole_words(p, std::max(end, fixed_extent(p, lines, false, &held, &gates)));
        if (data.size() > stop)
            throw Error(ErrorKind::MalformedWire, p.format, "",
                        what + " ends at byte " + std::to_string(stop) + " of " + std::to_string(data.size()) +
                            " of an 'inner' line without 'partial'");
    }
    if (in.failed) throw Error(ErrorKind::TransformDecode, p.format, in.fail_locator, in.fail_detail);
    if (kind) e.kind = {p.format, kind->name};
    return e;
}

std::string encode_bits(const Pack& p, const Entity& e) {
    const Kind* kind = select_encode_kind(p, e);
    BitsOut out{p, std::string(), bit_mode(p.bit_order), 0, {}};
    std::vector<LineRef> lines_tmp;
    std::vector<int> gates_tmp;
    const std::vector<int>& gates = plan_gates(p, kind, gates_tmp);
    const std::uint64_t end = bits_encode_scope(out, scope_lines(p, kind, lines_tmp), gates, 0, EncodeSource(p, kind, e));
    // Under armor (0.14) the output is the first L bits; step 6 reads it as decode
    // would, so a gate past L does not hold.
    std::string armored;
    std::uint64_t have_bits = ~std::uint64_t{0};
    if (p.armor_sixbit) {
        armored = bytes_to_armor(out.data, out.armor_end);
        out.data = armor_to_bytes(p, armored, have_bits);
    } else {
        out.data.resize(whole_words(p, end), '\0');
    }
    // Step 6 (0.17): the output decodes to the same choice, every scope and item.
    std::vector<char> now(p.gates.size(), 0);
    for (const auto& c : out.checks) {
        eval_gates(p, out.data, out.msb, c.base, *c.gates, false, now, have_bits);
        for (int id : *c.gates)
            if (now[static_cast<std::size_t>(id)] != c.held[static_cast<std::size_t>(id)]) {
                const GateBlock& b = p.gates[static_cast<std::size_t>(id)];
                throw Error(ErrorKind::TransformEncode, p.format, b.locator,
                            "the gate 'if " + std::string(b.negated ? "!" : "") + b.locator + "' " +
                                (c.held[static_cast<std::size_t>(id)] ? "held when encoded and does not hold"
                                                                      : "did not hold when encoded and holds") +
                                " on the output");
            }
    }
    return p.armor_sixbit ? armored : bytes_to_hex(out.data);
}

#endif  // GT_WIRE_BITS

// ---------------------------------------------------------------- the plan (0.25)

#if GT_WIRE_XML
void plan_xml_elements(const Pack& p, PackPlan& plan);
#endif

namespace {
void plan_bodies(PackPlan& plan, const std::vector<LineRef>& lines) {
    for (const auto& line : lines) {
        if (!line.group || plan.bodies.count(line.group)) continue;
        std::vector<LineRef>& body = plan.bodies[line.group];
        body = group_lines(*line.group);
        plan_bodies(plan, body);  // `body` stays where it is: the map's nodes do not move
    }
}

// Each locator text of the lines, parsed once by the grammar of the wire. A
// text that does not parse is left out, so its readers parse it, and fail, as
// before.
template <class Loc, class Parse>
void plan_locator(std::unordered_map<const std::string*, Loc>& into, const std::string& text, Parse parse) {
    if (into.count(&text)) return;
    Loc loc;
    if (parse(text, loc)) into.emplace(&text, std::move(loc));
}

template <class Loc>
bool find_locator(const PackPlan* plan, const std::unordered_map<const std::string*, Loc> PackPlan::*map,
                  const std::string& text, const Loc*& out, Loc& tmp, bool (*parse)(const std::string&, Loc&)) {
    if (plan) {
        const auto& m = plan->*map;
        auto it = m.find(&text);
        if (it != m.end()) {
            out = &it->second;
            return true;
        }
    }
    out = &tmp;
    return parse(text, tmp);
}
}  // namespace

std::shared_ptr<const PackPlan> build_plan(const Pack& p) {
    auto plan = std::make_shared<PackPlan>();
    plan->owner = &p;
    if (p.sequential) {
#if GT_WIRE_BITS
        plan->seq_cases = seq_cases_by_id(p);
#endif
        return plan;
    }
    plan->common = active_lines(p, nullptr);
    plan->kinds.reserve(p.kinds.size());
    for (const auto& k : p.kinds) plan->kinds.push_back(active_lines(p, &k));
    for (std::size_t k = 0; k < p.kinds.size(); ++k) plan->kind_by_name.emplace(p.kinds[k].name, k);
    plan_bodies(*plan, plan->common);
    for (const auto& lines : plan->kinds) plan_bodies(*plan, lines);

    // Every line of every scope, each text once.
    std::vector<const std::vector<LineRef>*> scopes{&plan->common};
    for (const auto& lines : plan->kinds) scopes.push_back(&lines);
    for (const auto& kv : plan->bodies) scopes.push_back(&kv.second);
    auto each_locator = [&](auto add) {
        for (const auto* lines : scopes)
            for (const auto& line : *lines) add(line.locator());
    };
    if (p.wire == Wire::Xml || p.wire == Wire::Json) {
        plan->mapped.resize(p.kinds.size() + 1);
        for (std::size_t k = 0; k <= p.kinds.size(); ++k)
            for (const auto& line : k == 0 ? plan->common : plan->kinds[k - 1])
                if (line.maps()) plan->mapped[k].insert(line.locator());
    }
    switch (p.wire) {
        case Wire::Xml:
            each_locator([&](const std::string& t) { plan_locator(plan->xml, t, parse_xml_locator); });
            for (const auto& el : p.elements) plan_locator(plan->xml, el.path, parse_xml_locator);
            for (const auto& k : p.kinds)
                for (const auto& el : k.elements) plan_locator(plan->xml, el.path, parse_xml_locator);
#if GT_WIRE_XML
            plan_xml_elements(p, *plan);
#endif
            break;
        case Wire::GeoJson:
            each_locator([&](const std::string& t) { plan_locator(plan->geo, t, parse_geo_locator); });
            break;
        case Wire::Bits:
            each_locator([&](const std::string& t) { plan_locator(plan->bits, t, parse_bits_locator); });
            plan->gates.reserve(p.kinds.size() + 1);
            plan->gates.push_back(p.common_gates);
            for (const auto& k : p.kinds) {
                std::vector<int> g = p.common_gates;
                g.insert(g.end(), k.gates.begin(), k.gates.end());
                plan->gates.push_back(std::move(g));
            }
            break;
        case Wire::Protobuf:
            each_locator([&](const std::string& t) { plan_locator(plan->protobuf, t, parse_protobuf_locator); });
            break;
        case Wire::Json:
            each_locator([&](const std::string& t) { plan_locator(plan->json, t, parse_json_locator); });
            break;
        case Wire::Text:  // locators parsed when the pack was read (parse_text_locators)
        case Wire::Tlv:   // likewise (check_tlv_pack)
        case Wire::Cbor:  // paths checked when the pack was read (check_cbor_pack)
        case Wire::Cdr:   // a field's place is its position (check_cdr_pack)
            break;
    }
    return plan;
}

const std::vector<LineRef>& scope_lines(const Pack& p, const Kind* kind, std::vector<LineRef>& tmp) {
    if (const PackPlan* plan = plan_of(p)) return kind ? plan->kinds[kind_slot(p, kind) - 1] : plan->common;
    tmp = active_lines(p, kind);
    return tmp;
}

const std::vector<LineRef>& body_lines(const Pack& p, const GroupLine& g, std::vector<LineRef>& tmp) {
    if (const PackPlan* plan = plan_of(p)) {
        auto it = plan->bodies.find(&g);
        if (it != plan->bodies.end()) return it->second;
    }
    tmp = group_lines(g);
    return tmp;
}

bool xml_locator(const Pack& p, const std::string& loc, const XmlLocator*& out, XmlLocator& tmp) {
    return find_locator(plan_of(p), &PackPlan::xml, loc, out, tmp, parse_xml_locator);
}
bool geo_locator(const Pack& p, const std::string& loc, const GeoLocator*& out, GeoLocator& tmp) {
    return find_locator(plan_of(p), &PackPlan::geo, loc, out, tmp, parse_geo_locator);
}
bool bits_locator(const Pack& p, const std::string& loc, const BitsLocator*& out, BitsLocator& tmp) {
    return find_locator(plan_of(p), &PackPlan::bits, loc, out, tmp, parse_bits_locator);
}
bool protobuf_locator(const Pack& p, const std::string& loc, const ProtobufLocator*& out, ProtobufLocator& tmp) {
    return find_locator(plan_of(p), &PackPlan::protobuf, loc, out, tmp, parse_protobuf_locator);
}
bool json_locator(const Pack& p, const std::string& loc, const std::vector<std::string>*& out,
                  std::vector<std::string>& tmp) {
    return find_locator(plan_of(p), &PackPlan::json, loc, out, tmp, parse_json_locator);
}

}  // namespace goat_transformers::detail

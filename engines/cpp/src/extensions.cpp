// Extension entries (engine-spec.md, Version 0.62).
#include "extensions.hpp"

#include <cmath>
#include <iterator>
#include <stdexcept>

#include "codecs.hpp"
#include "linecheck.hpp"
#include "transforms.hpp"

namespace goat_transformers::detail {

namespace {

const char* const kEntryKeys[] = {"ext_key", "ext_type",   "ext_text",   "ext_int",
                                  "ext_float", "ext_unit", "ext_source", "ext_producer"};

const char* type_word(KeyType t) {
    return t == KeyType::Int ? "int" : t == KeyType::Float ? "float" : "text";
}

std::string entry_name(std::size_t entry) { return "entry " + std::to_string(entry + 1); }

}  // namespace

bool is_entry_name(const std::string& name, bool with_list) {
    const std::string bare = name.compare(0, 5, "core.") == 0 ? name.substr(5) : name;
    if (with_list && bare == "extensions") return true;
    for (const char* k : kEntryKeys)
        if (bare == k) return true;
    return false;
}

bool check_ext_item(const ExtItem& in, Item& out, ErrorKind& kind, std::string& why) {
    kind = ErrorKind::ExtensionInvalid;
    auto bad = [&](const std::string& w) {
        why = w;
        return false;
    };
    if (!in.invalid.empty()) return bad(in.invalid);
    const std::pair<const char*, const ExtItem::Member*> required[] = {
        {"key", &in.key}, {"type", &in.type}, {"value", &in.value}, {"source", &in.source}, {"producer", &in.producer}};
    for (const auto& r : required)
        if (!r.second->present) return bad(std::string("the member '") + r.first + "' is missing");
    if (in.json) {
        const std::pair<const char*, const ExtItem::Member*> strings[] = {
            {"key", &in.key}, {"type", &in.type}, {"unit", &in.unit}, {"source", &in.source}, {"producer", &in.producer}};
        for (const auto& s : strings)
            if (s.second->present && !s.second->is_string)
                return bad(std::string("the member '") + s.first + "' is not a string");
    }
    if (!ext_key_valid(in.key.text)) return bad("the key '" + in.key.text + "' is not [a-z][a-z0-9_]* of at most 48 bytes");
    const std::string& t = in.type.text;
    if (t != "text" && t != "int" && t != "float") return bad("the type '" + t + "' is not text, int or float");
    Value v;
    if (t == "text") {
        if (in.json && !in.value.is_string) return bad("the value of a text entry is not a string");
        v = Value::of_string(in.value.text);
    } else {
        FieldLine f;
        f.transform = t == "int" ? Transform::Int : Transform::Float;
        f.key_type = t == "int" ? KeyType::Int : KeyType::Float;
        if (in.json && !in.value.is_number) return bad("the value of an " + t + " entry is not a number");
        try {
            v = in.json ? decode_json_number(f, in.value.text) : decode_value(f, in.value.text);
        } catch (const std::invalid_argument& ex) {
            return bad("the value '" + in.value.text + "' is not " + t + ": " + ex.what());
        }
        if (t == "float" && (v.kind != Value::Kind::Float || !std::isfinite(v.f)))
            return bad("the value '" + in.value.text + "' is not a finite float");
        if (t == "int" && v.kind != Value::Kind::Int) return bad("the value '" + in.value.text + "' is not an int");
    }
    if (in.unit.present && in.unit.text.empty()) return bad("the unit is empty");
    if (in.source.text.empty()) return bad("the source is empty");
    if (in.producer.text.empty()) return bad("the producer is empty");
    kind = ErrorKind::ExtensionTooLarge;
    if (in.unit.present && in.unit.text.size() > 32) return bad("the unit is over 32 bytes");
    if (in.source.text.size() > 128) return bad("the source is over 128 bytes");
    if (in.producer.text.size() > 64) return bad("the producer is over 64 bytes");
    if (t == "text" && v.s.size() > 256) return bad("the text value is over 256 bytes");
    out = Item{};
    out.fields["ext_key"] = Value::of_string(in.key.text);
    out.fields["ext_type"] = Value::of_string(t);
    out.fields[t == "text" ? "ext_text" : t == "int" ? "ext_int" : "ext_float"] = std::move(v);
    if (in.unit.present) out.fields["ext_unit"] = Value::of_string(in.unit.text);
    out.fields["ext_source"] = Value::of_string(in.source.text);
    out.fields["ext_producer"] = Value::of_string(in.producer.text);
    return true;
}

void ext_failure(const Pack& p, ErrorKind kind, std::size_t entry, const std::string& why) {
    const std::string detail = "the 'extensions' container, " + entry_name(entry) + ": " + why;
    if (DecodeScope* s = current_decode()) {
        if (!s->ext_failed) {
            s->ext_failed = true;
            s->ext_kind = kind;
            s->ext_format = p.format;
            s->ext_detail = detail;
        }
        return;
    }
    throw Error(kind, p.format, "", detail);
}

void finish_entries(const Pack& p, Entity& e) {
    if (DecodeScope* s = current_decode()) {
        if (s->ext_failed) {
            s->ext_failed = false;
            throw Error(s->ext_kind, s->ext_format, "", s->ext_detail);
        }
    }
    if (!p.has_extend) return;
    const Kind* kind = nullptr;
    if (e.kind.first == p.format)
        for (const auto& k : p.kinds)
            if (k.name == e.kind.second) kind = &k;
    std::vector<Item> entries;
    if (auto it = e.lists.find("extensions"); it != e.lists.end()) entries = it->second;
    std::string failure;
    ErrorKind fail_kind = ErrorKind::ExtensionTooLarge;
    auto take = [&](const std::vector<FieldLine>& fields) {
        for (const auto& f : fields) {
            if (!f.extend) continue;
            auto it = e.fields.find(f.key);
            if (it == e.fields.end()) continue;
            Value v = std::move(it->second);
            e.fields.erase(it);
            if (!failure.empty()) continue;
            if (entries.size() >= 16) {
                failure = "extend '" + f.ext_key + "' gives a 17th entry";
                continue;
            }
            if (f.ext_type == KeyType::String && v.s.size() > 256) {
                failure = "extend '" + f.ext_key + "' gives a text value over 256 bytes";
                continue;
            }
            Item entry;
            entry.fields["ext_key"] = Value::of_string(f.ext_key);
            entry.fields["ext_type"] = Value::of_string(type_word(f.ext_type));
            entry.fields[f.ext_type == KeyType::String ? "ext_text"
                         : f.ext_type == KeyType::Int  ? "ext_int"
                                                       : "ext_float"] = std::move(v);
            if (f.ext_has_unit) entry.fields["ext_unit"] = Value::of_string(f.ext_unit);
            entry.fields["ext_source"] =
                Value::of_string(p.format + "/" + (kind ? kind->name + "/" : std::string()) + f.locator);
            entry.fields["ext_producer"] = Value::of_string(p.format + "@" + p.version);
            entries.push_back(std::move(entry));
        }
    };
    take(p.fields);
    if (kind) take(kind->fields);
    // No hidden key of an `extend` line stays in the entity.
    for (auto it = e.fields.begin(); it != e.fields.end();)
        it = !it->first.empty() && it->first[0] == '\x01' ? e.fields.erase(it) : std::next(it);
    if (!failure.empty()) throw Error(fail_kind, p.format, "", failure);
    if (!entries.empty()) e.lists["extensions"] = std::move(entries);
}

bool check_entries(const Entity& e, ErrorKind& kind, std::string& why) {
    auto it = e.lists.find("extensions");
    if (it == e.lists.end()) return true;
    const std::vector<Item>& items = it->second;
    for (std::size_t i = 0; i < items.size(); ++i) {
        const Item& item = items[i];
        auto fail = [&](ErrorKind k, const std::string& w) {
            kind = k;
            why = entry_name(i) + ": " + w;
            return false;
        };
        if (i >= 16) return fail(ErrorKind::ExtensionTooLarge, "a 17th entry");
        if (!item.lists.empty()) return fail(ErrorKind::ExtensionInvalid, "the entry holds a list");
        for (const auto& kv : item.fields)
            if (!is_entry_name(kv.first, false) || kv.first.compare(0, 5, "core.") == 0)
                return fail(ErrorKind::ExtensionInvalid, "the entry holds the key '" + kv.first + "'");
        auto str = [&](const char* k) -> const Value* {
            auto f = item.fields.find(k);
            return f == item.fields.end() ? nullptr : &f->second;
        };
        ExtItem in;
        auto member = [&](ExtItem::Member& m, const char* k) -> bool {
            const Value* v = str(k);
            if (!v) return true;
            if (v->kind != Value::Kind::String) return false;
            m.present = true;
            m.text = v->s;
            return true;
        };
        if (!member(in.key, "ext_key") || !member(in.type, "ext_type") || !member(in.unit, "ext_unit") ||
            !member(in.source, "ext_source") || !member(in.producer, "ext_producer"))
            return fail(ErrorKind::ExtensionInvalid, "a key of the entry is not text");
        const char* value_key = in.type.text == "text" ? "ext_text" : in.type.text == "int" ? "ext_int" : "ext_float";
        int values = 0;
        for (const char* k : {"ext_text", "ext_int", "ext_float"}) values += str(k) ? 1 : 0;
        const Value* v = str(value_key);
        if (in.type.present && (in.type.text == "text" || in.type.text == "int" || in.type.text == "float")) {
            if (!v) return fail(ErrorKind::ExtensionInvalid, std::string("the entry has no ") + value_key);
            if (values > 1) return fail(ErrorKind::ExtensionInvalid, "the entry holds more than one value key");
        }
        // The value as its wire text, so that check_ext_item judges it once.
        Item out;
        ErrorKind k;
        std::string w;
        if (v && in.type.text == "text") {
            if (v->kind != Value::Kind::String) return fail(ErrorKind::ExtensionInvalid, "ext_text is not text");
            in.value = {true, true, false, v->s};
        } else if (v && in.type.text == "int") {
            if (v->kind != Value::Kind::Int) return fail(ErrorKind::ExtensionInvalid, "ext_int is not an int");
            in.value = {true, true, false, std::to_string(v->i)};
        } else if (v) {
            if (v->kind != Value::Kind::Float && v->kind != Value::Kind::Int)
                return fail(ErrorKind::ExtensionInvalid, "ext_float is not a float");
            const double d = v->kind == Value::Kind::Int ? static_cast<double>(v->i) : v->f;
            if (!std::isfinite(d)) return fail(ErrorKind::ExtensionInvalid, "ext_float is not finite");
            in.value = {true, true, false, "0"};  // checked here; any float is valid
        }
        if (!check_ext_item(in, out, k, w)) return fail(k, w);
    }
    return true;
}

}  // namespace goat_transformers::detail

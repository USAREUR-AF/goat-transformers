// Extension entries (engine-spec.md, Version 0.62): the list `extensions` of
// `core`, written by `extend` lines and carried by an `extensions` container.
#pragma once

#include <cstddef>
#include <string>

#include "goat_transformers/engine.hpp"

namespace goat_transformers::detail {

// Does a line or a context key name an entry key of `core` (`ext_key` ...
// `ext_producer`), or, with `with_list`, the list `extensions`?
bool is_entry_name(const std::string& name, bool with_list);

// One container item as its wire found it, for the checks of Decode.
struct ExtItem {
    std::string invalid;  // a failure of the item's form the wire found (extension-invalid)
    struct Member {
        bool present = false;
        bool is_string = true;  // json: the member is a string
        bool is_number = false; // json: the member is a number
        std::string text;       // the attribute text, the string, or the number's lexeme
    };
    Member key, type, value, unit, source, producer;
    bool json = false;
};

// The checks of Decode on one item: extension-invalid before
// extension-too-large. True with the entry in `out`; false with `kind` and `why`.
bool check_ext_item(const ExtItem& in, Item& out, ErrorKind& kind, std::string& why);

// A failure of entry `entry` (0-based) of the container: kept by the decode
// that is running and raised once its other lines are read (0.62), or thrown.
void ext_failure(const Pack& p, ErrorKind kind, std::size_t entry, const std::string& why);

// The end of a decode of `p`: a failure of the container, then one entry per
// `extend` line that gave a value, common lines before the kind's.
void finish_entries(const Pack& p, Entity& e);

// The checks of Decode on the entries an entity holds, before encode writes
// them (0.62, Encode; rulings 5 and 9). False with `kind` and `why`.
bool check_entries(const Entity& e, ErrorKind& kind, std::string& why);

}  // namespace goat_transformers::detail

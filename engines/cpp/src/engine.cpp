#include "goat_transformers/engine.hpp"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <sstream>
#include <unordered_map>
#include <unordered_set>

#include "codecs.hpp"
#include "derive.hpp"
#include "extensions.hpp"
#include "licences.hpp"
#include "sequential.hpp"
#include "transforms.hpp"
#include "util.hpp"
#include "wires.hpp"

namespace goat_transformers {

namespace fs = std::filesystem;

namespace {
std::string read_text(const fs::path& p) {
    std::ifstream in(p, std::ios::binary);
    if (!in) throw Error(ErrorKind::Io, "", "", "cannot read " + p.string());
    // One read of the whole file: pack files run to megabytes.
    in.seekg(0, std::ios::end);
    const std::streamoff size = in.tellg();
    if (size > 0) {
        std::string text(static_cast<std::size_t>(size), '\0');
        in.seekg(0, std::ios::beg);
        in.read(&text[0], size);
        text.resize(static_cast<std::size_t>(in.gcount()));
        return text;
    }
    in.clear();
    in.seekg(0, std::ios::beg);
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

// The `*.def` files of a model directory in byte order of file name, with
// `core.def` first, whatever its name sorts as: a `derive` line of another
// module may name a key of `core` (0.6 ruling 9).
std::vector<std::string> model_files(const fs::path& mdir) {
    std::error_code ec;
    std::vector<std::string> names;
    for (const auto& ent : fs::directory_iterator(mdir, ec))
        if (ent.is_regular_file() && ent.path().extension() == ".def") names.push_back(ent.path().filename().string());
    if (ec) throw Error(ErrorKind::Io, "", "", "cannot list " + mdir.string() + ": " + ec.message());
    std::sort(names.begin(), names.end());
    auto core = std::find(names.begin(), names.end(), "core.def");
    if (core != names.end()) std::rotate(names.begin(), core, core + 1);
    return names;
}

// Load parsed modules in the order given, each after the modules it uses
// (0.8); a cycle is bad-directive. A used module that no file defines is left
// to the load, which fails with unknown-module. With `wanted`, only the
// modules it names and the modules those use are loaded.
void load_modules(Engine& eng, std::vector<Module>& parsed, const std::vector<std::string>* wanted) {
    std::unordered_map<std::string, std::size_t> by_name;
    for (std::size_t i = 0; i < parsed.size(); ++i) by_name.emplace(parsed[i].name, i);  // the first file of a name
    std::vector<int> state(parsed.size(), 0);  // 0 not loaded, 1 loading the modules it uses, 2 loaded
    struct Loader {
        Engine& eng;
        std::vector<Module>& parsed;
        std::unordered_map<std::string, std::size_t>& by_name;
        std::vector<int>& state;
        void operator()(std::size_t i) {
            if (state[i] == 2) return;
            if (state[i] == 1)
                throw Error(ErrorKind::BadDirective, "", "",
                            "the 'uses' lines of the modules form a cycle through '" + parsed[i].name + "' (" +
                                parsed[i].origin + ")");
            state[i] = 1;
            const std::vector<std::string> uses = parsed[i].uses;
            for (const auto& u : uses) {
                auto it = by_name.find(u);
                if (it != by_name.end()) (*this)(it->second);
            }
            state[i] = 2;
            eng.add_model(std::move(parsed[i]));
        }
    } loader{eng, parsed, by_name, state};
    if (!wanted) {
        for (std::size_t i = 0; i < parsed.size(); ++i) loader(i);
        return;
    }
    for (const auto& w : *wanted) {
        auto it = by_name.find(w);
        if (it != by_name.end()) loader(it->second);
    }
}
}  // namespace

Engine Engine::load(const std::string& packs_dir, const std::string& models_dir, Distribution max_distribution) {
    Engine eng;
    eng.set_max_distribution(max_distribution);
    std::error_code ec;
    if (!fs::is_directory(packs_dir, ec))
        throw Error(ErrorKind::Io, "", "", "packs directory not found: " + packs_dir);

    // Modules first: model/*.def in byte order of file name. A named directory must
    // exist; the default one may be absent, and then no pack can load (unknown-module).
    const fs::path mdir = models_dir.empty() ? fs::path(packs_dir) / ".." / "model" : fs::path(models_dir);
    if (fs::is_directory(mdir, ec)) {
        const std::vector<std::string> names = model_files(mdir);
        std::vector<Module> parsed;
        parsed.reserve(names.size());
        for (const auto& n : names)
            parsed.push_back(detail::parse_model_unchecked(read_text(mdir / n), (mdir / n).string()));
        load_modules(eng, parsed, nullptr);
    } else if (!models_dir.empty()) {
        throw Error(ErrorKind::Io, "", "", "models directory not found: " + models_dir);
    }
    std::vector<fs::path> dirs;
    for (const auto& ent : fs::directory_iterator(packs_dir, ec))
        if (ent.is_directory() && fs::is_regular_file(ent.path() / "pack.def")) dirs.push_back(ent.path());
    if (ec) throw Error(ErrorKind::Io, "", "", "cannot list " + packs_dir + ": " + ec.message());
    std::sort(dirs.begin(), dirs.end());
    for (const auto& d : dirs) {
        fs::path def = d / "pack.def";
        eng.add_pack(parse_pack(read_text(def), def.string()));
    }
    return eng;
}

Engine Engine::load_packs(const std::string& packs_dir, const std::vector<std::string>& names,
                          const std::string& models_dir, Distribution max_distribution) {
    Engine eng;
    eng.set_max_distribution(max_distribution);
    std::error_code ec;
    if (!fs::is_directory(packs_dir, ec))
        throw Error(ErrorKind::Io, "", "", "packs directory not found: " + packs_dir);

    // The named packs, each once, in the order given. A name is a directory of
    // `packs_dir`, not a path.
    std::vector<Pack> packs;
    std::vector<std::string> seen;
    for (const auto& n : names) {
        if (std::find(seen.begin(), seen.end(), n) != seen.end()) continue;
        seen.push_back(n);
        const fs::path def = fs::path(packs_dir) / n / "pack.def";
        if (n.empty() || n == "." || n == ".." || n.find('/') != std::string::npos ||
            n.find('\\') != std::string::npos || !fs::is_regular_file(def, ec))
            throw Error(ErrorKind::Io, "", "", "no pack '" + n + "' in " + packs_dir);
        packs.push_back(parse_pack(read_text(def), def.string()));
    }

    // The modules they need: `core`, every module a pack uses, and every
    // module one of those uses. Module files are found by the name their
    // `module` line states, so every file of the directory is parsed; only the
    // needed ones are checked against the engine and loaded. A needed module
    // that no file defines is left to the load, which fails with
    // unknown-module.
    const fs::path mdir = models_dir.empty() ? fs::path(packs_dir) / ".." / "model" : fs::path(models_dir);
    if (fs::is_directory(mdir, ec)) {
        std::vector<std::string> files = model_files(mdir);
        std::vector<Module> parsed;
        parsed.reserve(files.size());
        for (const auto& n : files)
            parsed.push_back(detail::parse_model_unchecked(read_text(mdir / n), (mdir / n).string()));
        std::vector<std::string> wanted{"core"};
        for (const auto& p : packs)
            for (const auto& u : p.uses)
                if (std::find(wanted.begin(), wanted.end(), u) == wanted.end()) wanted.push_back(u);
        load_modules(eng, parsed, &wanted);
    } else if (!models_dir.empty()) {
        throw Error(ErrorKind::Io, "", "", "models directory not found: " + models_dir);
    }
    for (auto& p : packs) eng.add_pack(std::move(p));
    return eng;
}

bool Engine::is_profile(const std::string& name) { return detail::profile_rank(name) >= 0; }

Engine Engine::load_tool(const std::string& packs_dir, const std::string& models_dir,
                         const std::vector<std::string>* names, Distribution max_distribution,
                         const std::optional<std::string>& profile, bool read_licences) {
    Engine eng;
    eng.set_max_distribution(max_distribution);
    eng.load_tool_into(packs_dir, models_dir, names, profile, read_licences);
    return eng;
}

void Engine::load_tool_into(const std::string& packs_dir, const std::string& models_dir,
                            const std::vector<std::string>* names, const std::optional<std::string>& profile,
                            bool read_licences) {
    Engine& eng = *this;
    // 0.29 ruling 3a: a profile that is not one of the three is refused before
    // anything is read, the limit unchanged (0.93 ruling 6).
    int held = detail::kProfileNone;  // with no profile every module and pack is held
    if (profile) {
        held = detail::profile_rank(*profile);
        if (held < 0)
            throw Error(ErrorKind::BadLicence, "", "",
                        "'" + *profile + "' is not a profile: open, open+copyleft or everything");
        // 0.93 ruling 6: an instance that already holds a controlled module or
        // pack is refused before anything is read; then the limit is public,
        // and stays so when the load fails later (ruling 5).
        for (const auto& kv : modules_)
            if (kv.second.distribution == Distribution::Controlled)
                throw Error(ErrorKind::DistributionRefused, "", "",
                            "a load with the profile " + *profile + " on an engine that holds the controlled module '" +
                                kv.first + "'");
        for (const auto& kv : packs_)
            if (kv.second->distribution == Distribution::Controlled)
                throw Error(ErrorKind::DistributionRefused, kv.first, "",
                            "a load with the profile " + *profile + " on an engine that holds the controlled pack '" +
                                kv.first + "'");
        profile_limit_ = true;
    }
    const bool licences = profile.has_value() || read_licences;
    std::error_code ec;

    // 0.29 ruling 3b: the table first, `<packs>/../licences.toml` as given.
    detail::LicenceTable table;
    if (licences) table = detail::read_licence_table(packs_dir + "/../licences.toml");

    // 1. Modules, before packs_dir is read at all, so a failing module is the
    // error even when packs_dir cannot be read. A file named exactly `.def` ends in `.def` too, so the name is
    // compared as text, not by its extension.
    const fs::path mdir(models_dir);
    std::map<std::string, int> module_rank;  // 0.29 ruling 2b: a module name's profile, the widest of its files
    if (fs::is_directory(mdir, ec)) {
        std::vector<std::string> files;
        for (fs::directory_iterator it(mdir, ec), end; !ec && it != end; it.increment(ec)) {
            const std::string n = it->path().filename().string();
            std::error_code fe;
            if (n.size() >= 4 && n.compare(n.size() - 4, 4, ".def") == 0 && it->is_regular_file(fe)) files.push_back(n);
        }
        if (ec) throw Error(ErrorKind::Io, "", "", "cannot list " + mdir.string() + ": " + ec.message());
        std::sort(files.begin(), files.end());
        auto core = std::find(files.begin(), files.end(), "core.def");
        if (core != files.end()) std::rotate(files.begin(), core, core + 1);

        // 0.29 ruling 3b: each module file's licence and its `module` and
        // `uses` lines, in this order, before any module is loaded; then the
        // profile of every module (2b), its licence's and those of the
        // modules it uses, directly or through others, to a fixed point.
        std::vector<int> rank(files.size(), detail::kProfileNone);
        std::vector<detail::DefFile> defs;  // with licences: each file, read once
        if (licences) {
            std::vector<detail::DefLines> lines;
            lines.reserve(files.size());
            defs.reserve(files.size());
            for (std::size_t i = 0; i < files.size(); ++i) {
                rank[i] = detail::licence_rank(table, detail::read_module_licence((mdir / (files[i] + ".license")).string()));
                defs.push_back(detail::read_def_file((mdir / files[i]).string()));
                lines.push_back(defs.back().lines);
                // 0.93 ruling 2: a file that is not shown public is in none.
                if (!defs.back().shown_public) rank[i] = detail::kProfileNone;
                // 0.93 ruling 2: with a profile, a module file that 2b gives no
                // name is not loaded (fail closed), shown public or not.
                if (profile && !defs.back().lines.has_module) rank[i] = detail::kProfileNone;
            }
            for (bool changed = true; changed;) {
                changed = false;
                for (std::size_t i = 0; i < files.size(); ++i)
                    if (lines[i].has_module) {
                        int& r = module_rank.try_emplace(lines[i].module, rank[i]).first->second;
                        if (rank[i] > r) {
                            r = rank[i];
                            changed = true;
                        }
                    }
                for (std::size_t i = 0; i < files.size(); ++i)
                    for (const auto& u : lines[i].uses) {
                        const auto it = module_rank.find(u);
                        if (it != module_rank.end() && it->second > rank[i]) {
                            rank[i] = it->second;
                            changed = true;
                        }
                    }
            }
        }

        // 0.29 ruling 3c: a module the profile does not hold is not loaded,
        // nor parsed; the others load as before, in the same order.
        std::vector<Module> parsed;
        parsed.reserve(files.size());
        for (std::size_t i = 0; i < files.size(); ++i)
            if (rank[i] <= held) {
                const fs::path file = mdir / files[i];
                // The text whose lines gave the profile is the text parsed (0.93
                // ruling 5); a file that could not be read fails as before.
                const bool once = licences && defs[i].read;
                if (once && detail::def_text_hook) detail::def_text_hook(file.string(), defs[i].text);
                parsed.push_back(detail::parse_model_unchecked(once ? std::move(defs[i].text) : read_text(file), file.string()));
            }
        load_modules(eng, parsed, nullptr);
    }

    // 0.29 ruling 3d: a pack reached is held, or skipped unread, by its
    // licence, `core` and the modules its `uses` lines name (2c).
    std::vector<PackLicence> found;
    auto load_pack = [&](const std::string& n, const fs::path& dir) {
        PackLicence lic;
        const fs::path def = dir / "pack.def";
        detail::DefFile file;
        if (licences) {
            lic.dir = n;
            lic.licence = detail::read_pack_licence((dir / "REUSE.toml").string());
            int r = detail::licence_rank(table, lic.licence);
            const auto core_rank = module_rank.find("core");
            if (core_rank != module_rank.end()) r = std::max(r, core_rank->second);
            file = detail::read_def_file(def.string());
            for (const auto& u : file.lines.uses) {
                const auto it = module_rank.find(u);
                if (it != module_rank.end()) r = std::max(r, it->second);
            }
            if (!file.shown_public) r = detail::kProfileNone;  // 0.93 ruling 2
            if (r > held) return;
            lic.profile = detail::profile_name(r);
        }
        // Read once (0.93 ruling 5): the text that gave the profile is parsed.
        if (licences && file.read && detail::def_text_hook) detail::def_text_hook(def.string(), file.text);
        Pack p = parse_pack(licences && file.read ? std::move(file.text) : read_text(def), def.string());
        lic.format = p.format;
        eng.add_pack(std::move(p));
        if (licences) found.push_back(std::move(lic));
    };
    auto finish = [&]() {
        std::stable_sort(found.begin(), found.end(),
                         [](const PackLicence& a, const PackLicence& b) { return a.dir < b.dir; });
        eng.pack_licences_ = std::move(found);
    };

    // 2. Packs, each parsed and added in turn, so the first failure stops the load.
    if (names) {
        for (const auto& n : *names) {
            const fs::path dir = fs::path(packs_dir) / n;
            std::error_code pe;
            if (n.empty() || n == "." || n == ".." || n.find('/') != std::string::npos ||
                n.find('\\') != std::string::npos || !fs::is_directory(dir, pe) ||
                !fs::is_regular_file(dir / "pack.def", pe))
                throw Error(ErrorKind::UnknownFormat, "", "", "'" + n + "' is not a pack directory of " + packs_dir);
            load_pack(n, dir);
        }
        finish();
        return;
    }
    // Without names packs_dir is listed; with names each is looked up in it,
    // so a packs_dir that does not exist makes the first name unknown-format.
    if (!fs::is_directory(packs_dir, ec))
        throw Error(ErrorKind::Io, "", "", "the packs directory " + packs_dir + " does not exist or is not a directory");
    std::vector<std::string> dirs;
    for (fs::directory_iterator it(packs_dir, ec), end; !ec && it != end; it.increment(ec)) {
        const std::string n = it->path().filename().string();
        std::error_code de;
        if (n.empty() || n[0] == '.') continue;
        if (it->is_directory(de) && fs::is_regular_file(it->path() / "pack.def", de)) dirs.push_back(n);
    }
    if (ec) throw Error(ErrorKind::Io, "", "", "cannot list " + packs_dir + ": " + ec.message());
    std::sort(dirs.begin(), dirs.end());
    for (const auto& n : dirs) load_pack(n, fs::path(packs_dir) / n);
    finish();
}

void Engine::load_model(const std::string& text, const std::string& origin) {
    add_model(detail::parse_model_unchecked(text, origin));
}

// The checks of a module after its parse, in the order of 0.8 ruling 29.
void Engine::add_model(Module module) {
    const auto loaded = [this](const std::string& name) -> const Module* {
        auto it = modules_.find(name);
        return it == modules_.end() ? nullptr : &it->second;
    };
    if (module.distribution == Distribution::Controlled && max_distribution() == Distribution::Public)
        throw Error(ErrorKind::DistributionRefused, "", "",
                    "module '" + module.name + "' is controlled and the engine limit is public (" + module.origin + ")");
    // v0.8: every used module is loaded, and a public module uses only public modules.
    for (const auto& u : module.uses)
        if (!loaded(u))
            throw Error(ErrorKind::UnknownModule, "", "",
                        "module '" + module.name + "' uses module '" + u + "', which is not loaded (" + module.origin + ")");
    if (module.distribution == Distribution::Public)
        for (const auto& u : module.uses)
            if (loaded(u)->distribution != Distribution::Public)
                throw Error(ErrorKind::DistributionViolation, "", "",
                            "public module '" + module.name + "' uses controlled module '" + u + "' (" + module.origin + ")");
    // `derive` lines: the target is a declared key of `core` or of the module,
    // every argument one of `core`, of the module or of a module it uses, and
    // the types fit the function (bad-directive).
    if (!module.derives.empty()) detail::check_derives(module, loaded, true);
    // v0.62: no `derive` line reads or writes an entry key (the list is bad-directive above).
    for (const auto& d : module.derives) {
        std::vector<std::string> names = d.args;
        names.insert(names.begin(), d.target);
        for (const auto& n : names)
            if (detail::is_entry_name(n, false))
                throw Error(ErrorKind::ExtensionRead, "", "",
                            "a 'derive' line of module '" + module.name + "' names '" + n +
                                "': only 'extend' and 'extensions' touch the list of entries (" + module.origin + ")");
    }
    if (modules_.count(module.name))
        throw Error(ErrorKind::DuplicateModule, "", "",
                    "module '" + module.name + "' is already loaded (" + module.origin + ")");
    std::string name = module.name;
    modules_.emplace(std::move(name), std::move(module));
}

bool Engine::has_module(const std::string& name) const { return modules_.count(name) != 0; }

std::vector<std::string> Engine::modules() const {
    std::vector<std::string> out;
    for (const auto& kv : modules_) out.push_back(kv.first);
    return out;
}

namespace {
// A model key with no '.' is a key of `core`; otherwise the text before the first
// '.' is the module name and the rest is the key name.
void split_model_key(const std::string& key, std::string& module, std::string& name) {
    std::size_t dot = key.find('.');
    if (dot == std::string::npos) {
        module = "core";
        name = key;
    } else {
        module = key.substr(0, dot);
        name = key.substr(dot + 1);
    }
}
}  // namespace

// The v0.4 load checks, each over every `field` line of every kind (and, for the
// key checks, every `requires` key), in the spec's order.
namespace {
// v0.62 ruling 1 (ordered by ruling 19): `core` declares the list `extensions`
// and the eight entry keys with their types.
void check_extension_model(const Pack& pack, const Module& core) {
    static const std::pair<const char*, KeyType> keys[] = {
        {"ext_key", KeyType::String},  {"ext_type", KeyType::String},   {"ext_text", KeyType::String},
        {"ext_int", KeyType::Int},     {"ext_float", KeyType::Float},   {"ext_unit", KeyType::String},
        {"ext_source", KeyType::String}, {"ext_producer", KeyType::String}};
    const std::string why = " (a pack with 'extend' or 'extensions' needs it in core, " + pack.source + ")";
    if (!core.find_list("extensions") && !core.find("extensions"))
        throw Error(ErrorKind::UndeclaredKey, pack.format, "", "core declares no list 'extensions'" + why);
    for (const auto& k : keys)
        if (!core.find(k.first) && !core.find_list(k.first))
            throw Error(ErrorKind::UndeclaredKey, pack.format, "", std::string("core declares no key '") + k.first + "'" + why);
    if (!core.find_list("extensions"))
        throw Error(ErrorKind::KeyTypeMismatch, pack.format, "", "core's 'extensions' is a key, not a list" + why);
    for (const auto& k : keys) {
        const ModelKey* m = core.find(k.first);
        if (!m || m->type != k.second)
            throw Error(ErrorKind::KeyTypeMismatch, pack.format, "",
                        std::string("core's '") + k.first + "' is not " + key_type_name(k.second) + why);
    }
}

// v0.62: extension-shadows-key, extension-limit, duplicate-extension, each over every line.
void check_extension_lines(const Pack& pack, const Module& core) {
    if (!pack.has_extend) return;
    std::vector<const FieldLine*> lines;
    std::vector<std::size_t> scope;  // 0 common, k + 1 kind k
    for (const auto& f : pack.fields)
        if (f.extend) lines.push_back(&f), scope.push_back(0);
    for (std::size_t k = 0; k < pack.kinds.size(); ++k)
        for (const auto& f : pack.kinds[k].fields)
            if (f.extend) lines.push_back(&f), scope.push_back(k + 1);
    for (const FieldLine* f : lines)
        if (core.find(f->ext_key) || core.find_list(f->ext_key))
            throw Error(ErrorKind::ExtensionShadowsKey, pack.format, f->locator,
                        "extend '" + f->ext_key + "' names a key or list of core: map it with 'field' (" +
                            pack.source + ":" + std::to_string(f->line) + ")");
    if (lines.size() > 16)
        throw Error(ErrorKind::ExtensionLimit, pack.format, "",
                    "the pack has " + std::to_string(lines.size()) + " 'extend' lines, more than 16 (" + pack.source + ")");
    std::size_t longest = 0;
    for (const auto& k : pack.kinds) longest = std::max(longest, k.name.size());
    const std::string producer = pack.format + "@" + pack.version;
    for (std::size_t i = 0; i < lines.size(); ++i) {
        const std::size_t kind_len =
            scope[i] ? pack.kinds[scope[i] - 1].name.size() + 1 : pack.kinds.empty() ? 0 : longest + 1;
        const std::size_t source = pack.format.size() + 1 + kind_len + lines[i]->locator.size();
        if (source > 128)
            throw Error(ErrorKind::ExtensionLimit, pack.format, lines[i]->locator,
                        "the ext_source of extend '" + lines[i]->ext_key + "' is " + std::to_string(source) +
                            " bytes, over 128 (" + pack.source + ")");
    }
    if (!lines.empty() && producer.size() > 64)
        throw Error(ErrorKind::ExtensionLimit, pack.format, "",
                    "the ext_producer '" + producer + "' is over 64 bytes (" + pack.source + ")");
    for (std::size_t i = 0; i < lines.size(); ++i)
        for (std::size_t j = 0; j < i; ++j)
            if (lines[j]->ext_key == lines[i]->ext_key && (scope[j] == 0 || scope[j] == scope[i]))
                throw Error(ErrorKind::DuplicateExtension, pack.format, lines[i]->locator,
                            "extend '" + lines[i]->ext_key + "' appears twice among the common lines and one kind (" +
                                pack.source + ":" + std::to_string(lines[i]->line) + ")");
}
}  // namespace

void Engine::add_pack(Pack pack) {
    if (pack.distribution == Distribution::Controlled && max_distribution() == Distribution::Public)
        throw Error(ErrorKind::DistributionRefused, pack.format, "",
                    "pack is controlled and the engine limit is public (" + pack.source + ")");

    std::vector<std::string> used{"core"};
    for (const auto& u : pack.uses)
        if (std::find(used.begin(), used.end(), u) == used.end()) used.push_back(u);
    for (const auto& u : used)
        if (!modules_.count(u))
            throw Error(ErrorKind::UnknownModule, pack.format, "", "module '" + u + "' is not loaded (" + pack.source + ")");

    if (pack.distribution == Distribution::Public)
        for (const auto& u : used)
            if (modules_.at(u).distribution != Distribution::Public)
                throw Error(ErrorKind::DistributionViolation, pack.format, "",
                            "public pack uses controlled module '" + u + "' (" + pack.source + ")");

    // The type of each table's model side, computed once.
    std::vector<KeyType> table_types;
    table_types.reserve(pack.tables.size());
    for (const auto& t : pack.tables) table_types.push_back(detail::table_model_type(t));

    // Every `field` line of the common lines, of every kind and of every group
    // body; every `requires` key and every `default` key (checked like a mapped
    // key, but with no transform); and the list of every `group`.
    enum class What { Field, Requires, Default, Group };
    struct Mapped {
        const std::string* key;
        const std::string* locator;
        const FieldLine* field;  // null for a `requires` key, a `default` key and a group's list
        What what;
    };
    static const std::string no_locator;
    std::vector<Mapped> mapped;
    struct Collect {
        std::vector<Mapped>& mapped;
        void fields(const std::vector<FieldLine>& fs) {
            for (const auto& f : fs) {
                mapped.push_back({&f.key, &f.locator, &f, What::Field});
                // v0.18: a `with` key is checked as a `requires` key is.
                if (!f.with.empty()) mapped.push_back({&f.with, &f.locator, nullptr, What::Requires});
            }
        }
        void defaults(const std::vector<DefaultLine>& ds) {
            for (const auto& d : ds) mapped.push_back({&d.key, &no_locator, nullptr, What::Default});
        }
        void groups(const std::vector<GroupLine>& gs) {
            for (const auto& g : gs) {
                if (g.ext_container) continue;  // v0.62: checked by ruling 1
                mapped.push_back({&g.list, &g.locator, nullptr, What::Group});
                fields(g.fields);
                defaults(g.defaults);
                groups(g.groups);
            }
        }
    } collect{mapped};
    collect.fields(pack.fields);
    collect.groups(pack.groups);
    for (const auto& k : pack.kinds) {
        for (const auto& r : k.requires_keys) mapped.push_back({&r, &no_locator, nullptr, What::Requires});
        collect.fields(k.fields);
        collect.groups(k.groups);
    }
    collect.defaults(pack.defaults);
    for (const auto& k : pack.kinds) collect.defaults(k.defaults);
    // A sequential pack (0.8): every `field` and `also`, every group's list and
    // every `requires` key in file order, then every `default`.
    if (pack.sequential) {
        std::vector<Mapped> defaults;
        detail::SeqVisitor v;
        v.field = [&](FieldLine& f) {
            mapped.push_back({&f.key, &f.locator, &f, What::Field});
            if (!f.with.empty()) mapped.push_back({&f.with, &f.locator, nullptr, What::Requires});
        };
        v.group = [&](SeqNode& g) { mapped.push_back({&g.list, &no_locator, nullptr, What::Group}); };
        v.requires_key = [&](std::string& r) { mapped.push_back({&r, &no_locator, nullptr, What::Requires}); };
        v.default_line = [&](DefaultLine& d) { defaults.push_back({&d.key, &no_locator, nullptr, What::Default}); };
        detail::seq_visit(pack.seq, v);
        mapped.insert(mapped.end(), defaults.begin(), defaults.end());
    }

    // v0.62 ruling 1: a pack that touches the list needs it, and its keys, in `core`.
    if (pack.has_extend || pack.has_extensions) check_extension_model(pack, modules_.at("core"));

    // The module of each name, resolved once.
    std::vector<const Module*> owner(mapped.size(), nullptr);
    std::string mod, name;
    std::unordered_map<std::string, const Module*> used_modules;
    for (const auto& u : used) used_modules.emplace(u, &modules_.at(u));
    for (std::size_t i = 0; i < mapped.size(); ++i) {
        const Mapped& m = mapped[i];
        if (m.field && m.field->extend) continue;  // v0.62: reads into no model key
        split_model_key(*m.key, mod, name);
        auto it = used_modules.find(mod);
        if (it == used_modules.end())
            throw Error(ErrorKind::ModuleNotUsed, pack.format, *m.locator,
                        "key '" + *m.key + "' is of module '" + mod + "', which no 'uses' line names");
        owner[i] = it->second;
    }
    for (std::size_t i = 0; i < mapped.size(); ++i) {
        const Mapped& m = mapped[i];
        if (!owner[i]) continue;  // an `extend` line
        split_model_key(*m.key, mod, name);
        if (!owner[i]->find(name) && !owner[i]->find_list(name))
            throw Error(ErrorKind::UndeclaredKey, pack.format, *m.locator,
                        "module '" + mod + "' declares no key or list '" + name + "'");
    }
    // v0.20: the `requires` terms with `=`, line order within each kind. A list
    // key with `=` is bad-directive, after every undeclared key (rulings 4 and 19).
    std::vector<RequiresTerm*> valued_terms;
    std::vector<SeqNode*> switches;
    for (auto& k : pack.kinds)
        for (auto& t : k.requires_terms)
            if (t.has_values) valued_terms.push_back(&t);
    if (pack.sequential) {
        detail::SeqVisitor v;
        v.kind = [&](SeqKind& k) {
            for (auto& t : k.requires_terms)
                if (t.has_values) valued_terms.push_back(&t);
        };
        v.switch_node = [&](SeqNode& n) { switches.push_back(&n); };
        detail::seq_visit(pack.seq, v);
    }
    for (const RequiresTerm* t : valued_terms) {
        split_model_key(t->key, mod, name);
        const Module& m = modules_.at(mod);
        if (!m.find(name))
            throw Error(ErrorKind::BadDirective, pack.format, "",
                        "'requires " + t->key + "=…' names a list; '=' takes a key (" + pack.source + ":" +
                            std::to_string(t->line) + ")");
    }
    for (std::size_t i = 0; i < mapped.size(); ++i) {
        const Mapped& m = mapped[i];
        if (!owner[i]) {
            // v0.62: an `extend` line's transform yields the type the line names,
            // found in line order among the `field` lines (ruling 8).
            const KeyType got = transform_yields(m.field->transform);
            if (got != m.field->ext_type)
                throw Error(ErrorKind::KeyTypeMismatch, pack.format, *m.locator,
                            "extend '" + m.field->ext_key + "' is " + key_type_name(m.field->ext_type) +
                                " but transform '" + transform_name(m.field->transform) + "' yields " +
                                key_type_name(got));
            continue;
        }
        split_model_key(*m.key, mod, name);
        const ModelKey* key = owner[i]->find(name);
        // A `group` names a list; a `field` and a `default` name a scalar key (0.7).
        if (m.what == What::Group) {
            if (key)
                throw Error(ErrorKind::KeyTypeMismatch, pack.format, *m.locator,
                            "'group' names '" + *m.key + "', which is a key, not a list");
            continue;
        }
        if (!key) {
            if (m.what == What::Requires) continue;  // `requires <list>`
            throw Error(ErrorKind::KeyTypeMismatch, pack.format, *m.locator,
                        std::string(m.what == What::Field ? "'field'" : "'default'") + " names '" + *m.key +
                            "', which is a list, not a key");
        }
        if (!m.field) continue;
        const KeyType want = key->type;
        // v0.56: the checks of `range` that need the key's type, right after the
        // key-type-mismatch check of the same line.
        auto check_range = [&]() {
            std::string why;
            if (!detail::check_range(*m.field, want, why))
                throw Error(ErrorKind::BadDirective, pack.format, *m.locator,
                            pack.source + ":" + std::to_string(m.field->line) + ": " + why + " (key '" + *m.key +
                                "' is " + key_type_name(want) + ")");
        };
        if (m.field->table >= 0) {
            // A field with `via`: the key's type against the type of the table's model side.
            // An all-integer table on a `float` key is accepted (0.6 ruling 4).
            const MapTable& table = pack.tables[static_cast<std::size_t>(m.field->table)];
            const KeyType got = table_types[static_cast<std::size_t>(m.field->table)];
            if (got != want && !(got == KeyType::Int && want == KeyType::Float))
                throw Error(ErrorKind::KeyTypeMismatch, pack.format, *m.locator,
                            "key '" + *m.key + "' is " + key_type_name(want) + " but the model side of table '" +
                                table.name + "' is " + key_type_name(got));
            check_range();
            continue;
        }
        const KeyType got = transform_yields(m.field->transform);
        if (got != want)
            throw Error(ErrorKind::KeyTypeMismatch, pack.format, *m.locator,
                        "key '" + *m.key + "' is " + key_type_name(want) + " but transform '" +
                            transform_name(m.field->transform) + "' yields " + key_type_name(got));
        check_range();
    }

    // Settle what the codecs need: each field's declared key type, each default
    // read as its key's type, and the kinds an xml root element selects among.
    auto settle_fields = [&](std::vector<FieldLine>& fields) {
        for (auto& f : fields) {
            if (f.extend) {
                f.key_type = f.ext_type;
                continue;
            }
            split_model_key(f.key, mod, name);
            f.key_type = modules_.at(mod).find(name)->type;
        }
    };
    auto settle_defaults = [&](std::vector<DefaultLine>& defaults) {
        for (auto& d : defaults) {
            split_model_key(d.key, mod, name);
            const KeyType type = modules_.at(mod).find(name)->type;
            try {
                d.value = detail::read_as(d.text, type, true);
            } catch (const std::invalid_argument&) {
                throw Error(ErrorKind::KeyTypeMismatch, pack.format, "",
                            "default '" + d.text + "' cannot be read as key '" + d.key + "', which is " +
                                key_type_name(type) + " (" + pack.source + ":" + std::to_string(d.line) + ")");
            }
        }
    };
    struct SettleGroups {
        decltype(settle_fields)& fields;
        decltype(settle_defaults)& defaults;
        void operator()(std::vector<GroupLine>& gs) {
            for (auto& g : gs) {
                fields(g.fields);
                defaults(g.defaults);
                (*this)(g.groups);
            }
        }
    } settle_groups{settle_fields, settle_defaults};
    settle_fields(pack.fields);
    settle_defaults(pack.defaults);
    settle_groups(pack.groups);
    if (pack.sequential) {
        std::vector<DefaultLine> one(1);
        detail::SeqVisitor v;
        v.field = [&](FieldLine& f) {
            split_model_key(f.key, mod, name);
            f.key_type = modules_.at(mod).find(name)->type;
        };
        v.default_line = [&](DefaultLine& d) {
            one[0] = d;
            settle_defaults(one);
            d = one[0];
        };
        detail::seq_visit(pack.seq, v);
    }
    // v0.20: the `requires =` and `case` values read as their key's type, then
    // the duplicates of a switch, in line order (ruling 19).
    {
        struct Check {
            std::size_t line;
            RequiresTerm* term;
            SeqNode* sw;
            std::size_t c;  // the case of `sw`
        };
        std::vector<Check> checks;
        for (RequiresTerm* t : valued_terms) checks.push_back({t->line, t, nullptr, 0});
        for (SeqNode* n : switches)
            for (std::size_t c = 0; c < n->cases.size(); ++c) checks.push_back({n->cases[c].line, nullptr, n, c});
        std::stable_sort(checks.begin(), checks.end(), [](const Check& a, const Check& b) { return a.line < b.line; });
        auto type_of = [&](const std::string& key) {
            split_model_key(key, mod, name);
            return modules_.at(mod).find(name)->type;
        };
        for (const Check& ch : checks) {
            const std::string& key = ch.term ? ch.term->key : ch.sw->field.key;
            const KeyType type = type_of(key);
            std::vector<std::string>& values = ch.term ? ch.term->values : ch.sw->cases[ch.c].values;
            std::vector<std::string>& canon = ch.term ? ch.term->canon : ch.sw->cases[ch.c].canon;
            canon.clear();
            for (const auto& v : values) {
                std::string text;
                if (!detail::canonical_value_text(v, type, text))
                    throw Error(ErrorKind::KeyTypeMismatch, pack.format, "",
                                "the value '" + v + "' cannot be read as key '" + key + "', which is " +
                                    key_type_name(type) + " (" + pack.source + ":" + std::to_string(ch.line) + ")");
                canon.push_back(std::move(text));
            }
            if (!ch.sw) continue;
            // A value listed twice in one case, or in two cases of the switch (ruling 18).
            for (std::size_t i = 0; i < canon.size(); ++i) {
                bool dup = std::find(canon.begin(), canon.begin() + static_cast<std::ptrdiff_t>(i), canon[i]) !=
                           canon.begin() + static_cast<std::ptrdiff_t>(i);
                for (std::size_t c = 0; c < ch.c && !dup; ++c) {
                    const auto& other = ch.sw->cases[c].canon;
                    dup = std::find(other.begin(), other.end(), canon[i]) != other.end();
                }
                if (dup)
                    throw Error(ErrorKind::BadDirective, pack.format, "",
                                "the value '" + values[i] + "' is listed twice in the switch on '" + key + "' (" +
                                    pack.source + ":" + std::to_string(ch.line) + ")");
            }
        }
    }
    // v0.62: the load kinds of extension entries, each over every line before
    // the next, after key-type-mismatch and before the `at` checks.
    check_extension_lines(pack, modules_.at("core"));
    {
        for (const auto& m : mapped) {
            if (m.field && m.field->extend) continue;
            const std::string what = m.what == What::Group ? "group" : m.what == What::Requires ? "requires/with"
                                     : m.what == What::Default ? "default" : "field";
            if (detail::is_entry_name(*m.key, m.what == What::Group || m.what == What::Requires))
                throw Error(ErrorKind::ExtensionRead, pack.format, *m.locator,
                            "a '" + what + "' line names '" + *m.key +
                                "': only 'extend' and 'extensions' touch the list of entries (" + pack.source + ")");
        }
    }
    // v0.33: the `at` errors, after every module check (rulings 10, 14 and 25):
    // the form first, then the fixed-window check.
    if (!pack.at_error.empty()) throw Error(ErrorKind::BadDirective, pack.format, "", pack.at_error);
    if (!pack.window_error.empty()) throw Error(ErrorKind::BadDirective, pack.format, "", pack.window_error);
    pack.kinds_by_root.clear();
    for (std::size_t k = 0; k < pack.kinds.size(); ++k) {
        settle_fields(pack.kinds[k].fields);
        settle_defaults(pack.kinds[k].defaults);
        settle_groups(pack.kinds[k].groups);
        if (pack.wire == Wire::Xml)
            pack.kinds_by_root[pack.kinds[k].root.empty() ? pack.root : pack.kinds[k].root].push_back(k);
    }

    if (packs_.count(pack.format))
        throw Error(ErrorKind::DuplicateFormat, pack.format, "",
                    "a pack of this format name is already loaded (" + pack.source + ")");
    // 0.25 ruling 1: the pack goes to the place it keeps for the life of the
    // engine, then its layouts are computed once, against that place.
    auto kept = std::make_shared<Pack>(std::move(pack));
    kept->plan = detail::build_plan(*kept);
    std::string format = kept->format;
    packs_.emplace(std::move(format), std::move(kept));
    held_cache_ = std::make_shared<HeldCache>();  // the keys of an inner pack may change (0.94)
}

bool Engine::has_format(const std::string& format) const { return packs_.count(format) != 0; }

const Pack& Engine::pack(const std::string& format) const {
    auto it = packs_.find(format);
    if (it == packs_.end()) throw Error(ErrorKind::UnknownFormat, format, "", "no loaded pack defines this format");
    return *it->second;
}

std::vector<std::string> Engine::formats() const {
    std::vector<std::string> out;
    for (const auto& kv : packs_) out.push_back(kv.first);
    return out;
}

namespace {
// `exact` (v0.34, an inner message): input after the message's end is malformed-wire.
Entity decode_wire(const Pack& p, const std::string& bytes, const detail::InnerHost* host, bool exact = false) {
#if GT_WIRE_BITS
    if (p.sequential) return detail::decode_seq(p, bytes, host, exact);
#else
    (void)host;
    (void)exact;
#endif
    switch (p.wire) {
        case Wire::Xml:
#if GT_WIRE_XML
            return detail::decode_xml(p, bytes);
#else
            break;
#endif
        case Wire::GeoJson:
#if GT_WIRE_GEOJSON
            return detail::decode_geojson(p, bytes);
#else
            break;
#endif
        case Wire::Bits:
#if GT_WIRE_BITS
            return detail::decode_bits(p, bytes, exact);
#else
            break;
#endif
        case Wire::Protobuf:
#if GT_WIRE_PROTOBUF
            return detail::decode_protobuf(p, bytes);
#else
            break;
#endif
        case Wire::Json:
#if GT_WIRE_JSON
            return detail::decode_json(p, bytes);
#else
            break;
#endif
        case Wire::Text:
#if GT_WIRE_TEXT
            return detail::decode_text(p, bytes);
#else
            break;
#endif
        case Wire::Tlv:
#if GT_WIRE_TLV
            return detail::decode_tlv(p, bytes);
#else
            break;
#endif
        case Wire::Cbor:
#if GT_WIRE_CBOR
            return detail::decode_cbor(p, bytes);
#else
            break;
#endif
        case Wire::Cdr:
#if GT_WIRE_CDR
            return detail::decode_cdr(p, bytes);
#else
            break;
#endif
    }
    throw Error(ErrorKind::UnknownWire, p.format, "", "no codec for this wire");
}

std::string encode_wire(const Pack& p, const Entity& entity, const detail::InnerHost* host) {
#if GT_WIRE_BITS
    if (p.sequential) return detail::encode_seq(p, entity, host);
#else
    (void)host;
#endif
    switch (p.wire) {
        case Wire::Xml:
#if GT_WIRE_XML
            return detail::encode_xml(p, entity);
#else
            break;
#endif
        case Wire::GeoJson:
#if GT_WIRE_GEOJSON
            return detail::encode_geojson(p, entity);
#else
            break;
#endif
        case Wire::Bits:
#if GT_WIRE_BITS
            return detail::encode_bits(p, entity);
#else
            break;
#endif
        case Wire::Protobuf:
#if GT_WIRE_PROTOBUF
            return detail::encode_protobuf(p, entity);
#else
            break;
#endif
        case Wire::Json:
#if GT_WIRE_JSON
            return detail::encode_json(p, entity);
#else
            break;
#endif
        case Wire::Text:
#if GT_WIRE_TEXT
            return detail::encode_text(p, entity);
#else
            break;
#endif
        case Wire::Tlv:
#if GT_WIRE_TLV
            return detail::encode_tlv(p, entity);
#else
            break;
#endif
        case Wire::Cbor:
#if GT_WIRE_CBOR
            return detail::encode_cbor(p, entity);
#else
            break;
#endif
        case Wire::Cdr:
#if GT_WIRE_CDR
            return detail::encode_cdr(p, entity);
#else
            break;
#endif
    }
    throw Error(ErrorKind::UnknownWire, p.format, "", "no codec for this wire");
}

// v0.34: the engine as the `inner` lines of its sequential packs see it.
class Host final : public detail::InnerHost {
public:
    // `sink`, `source`: the run operations of 0.92.
    explicit Host(const Engine& engine, detail::RunSink* sink = nullptr, const detail::RunSource* source = nullptr)
        : eng_(engine), sink_(sink), source_(source) {}
    detail::RunSink* sink() const override { return sink_; }
    const detail::RunSource* source() const override { return source_; }

    // The checks made where an `inner` line is reached, in their order.
    const Pack& reach(const Pack& outer, const std::string& format, bool run = false) const override {
        if (!eng_.has_format(format))
            throw Error(ErrorKind::UnknownFormat, format, "",
                        "the 'inner' line of " + outer.format + " names a format no loaded pack defines");
        const Pack& inner = eng_.pack(format);
        if (inner.wire != Wire::Bits || inner.armor_sixbit || inner.uper)
            throw Error(ErrorKind::BadDirective, outer.format, "",
                        "the inner pack " + format + " of an 'inner' line is not on wire bits, or has 'armor sixbit' or "
                        "'encoding uper'");
        if (run && !(inner.sequential && inner.framing_self))  // 0.92 ruling 16
            throw Error(ErrorKind::BadDirective, outer.format, "",
                        "the inner pack " + format + " of an 'inner ... run' line is not 'layout sequential' or has no "
                        "'framing self' line");
        if (!inner.inner_formats.empty() || inner.format == outer.format)
            throw Error(ErrorKind::BadDirective, outer.format, "",
                        "the inner pack " + format + " of an 'inner' line " +
                            (inner.format == outer.format ? std::string("is the outer pack itself")
                                                          : std::string("has an 'inner' line of its own")) +
                            " (one layer only)");
        if (outer.distribution == Distribution::Public && inner.distribution != Distribution::Public)
            throw Error(ErrorKind::DistributionViolation, outer.format, "",
                        "the public pack's 'inner' line names " + format + ", whose distribution is " +
                            distribution_name(inner.distribution));
        return inner;
    }
    std::vector<std::string> model_keys(const Pack& inner) const override { return eng_.model_keys(inner.format); }
    // Within the decode that is running: its limit and its failed fields.
    Entity decode(const Pack& inner, const std::string& hex, bool partial) const override {
        Entity e = decode_wire(inner, hex, nullptr, !partial);
        if (inner.has_extend) detail::finish_entries(inner, e);  // v0.62 ruling 18
        return e;
    }
    // The inner kind: Entity.inner_kind when it names the format, then
    // Entity.kind (the codecs select by it only when it names the format),
    // then `requires`.
    std::string encode(const Pack& inner, const Entity& entity) const override {
        if (entity.inner_kind.first == inner.format && entity.kind != entity.inner_kind) {
            Entity named = entity;
            named.kind = entity.inner_kind;
            return encode_wire(inner, named, nullptr);
        }
        return encode_wire(inner, entity, nullptr);
    }

private:
    const Engine& eng_;
    detail::RunSink* sink_;
    const detail::RunSource* source_;
};
}  // namespace

// One decode counts its list items against the limit (0.11 ruling 7). A failed
// field is kept while the decode goes on; a failure of the wire found later,
// going over the limit among them, wins over it (7f). Any other error found
// later does not: the field's failure comes first, as it would without the limit.
Entity Engine::decode(const std::string& format, const std::string& bytes) const {
    const Pack& p = pack(format);
    detail::DecodeScope scope(max_items_);
    Entity e;
    const Host host(*this);
    try {
        e = decode_wire(p, bytes, &host);
    } catch (const Error& ex) {
        // v0.34: in a pack with an `inner` line every error that stops the decode
        // is reported ahead of a transform-decode read before it, in either pack.
        const bool first = ex.kind() == ErrorKind::MalformedWire ||
                           (!p.inner_formats.empty() && ex.kind() != ErrorKind::TransformDecode);
        if (!first) scope.raise_failure();
        throw;
    }
    scope.raise_failure();
    detail::finish_entries(p, e);  // v0.62: entries after every other line
    return e;
}

std::string Engine::encode(const std::string& format, const Entity& entity) const {
    const Pack& p = pack(format);
    // v0.62: the entries are checked before they are written; a failing one is
    // reported after every other line of the encode (ruling 17).
    if (p.has_extensions && entity.lists.count("extensions")) {
        ErrorKind kind;
        std::string why;
        if (!detail::check_entries(entity, kind, why)) {
            Entity rest = entity;
            rest.lists.erase("extensions");
            (void)encode(format, rest);
            throw Error(kind, p.format, "", "the 'extensions' entries, " + why);
        }
    }
    const Host host(*this);
    // v0.34: at the top level the kind is selected by Entity.kind when it names
    // the format, then by Entity.inner_kind when it names the format.
    if (entity.kind.first != format && entity.inner_kind.first == format) {
        Entity named = entity;
        named.kind = entity.inner_kind;
        return encode_wire(p, named, &host);
    }
    return encode_wire(p, entity, &host);
}

std::string Engine::convert(const std::string& from, const std::string& to, const std::string& bytes) const {
    return convert_impl(from, to, bytes, nullptr, nullptr);
}

std::string Engine::convert(const std::string& from, const std::string& to, const std::string& bytes,
                            const Context& context) const {
    return convert_impl(from, to, bytes, &context, nullptr);
}

std::string Engine::convert_text(const std::string& from, const std::string& to, const std::string& bytes,
                                 const std::map<std::string, std::string>& context) const {
    return convert_impl(from, to, bytes, nullptr, &context);
}

// engine-spec.md 0.6, Order inside `convert`.
std::string Engine::convert_impl(const std::string& from, const std::string& to, const std::string& bytes,
                                 const Context* context, const std::map<std::string, std::string>* text,
                                 const TextContext* ordered) const {
    // unknown-format: `from`, then `to`, before the input is read (0.11 ruling 5).
    (void)pack(from);
    const Pack& target = pack(to);
    Entity e = decode(from, bytes);
    clear_kinds(e, from, target);
    // A same-format conversion with no context skips both steps, so it stays byte-exact.
    // An empty context counts as given.
    if (from != to || context || text || ordered) {
        if (text) apply_context(e, context_from_text(*text));
        if (ordered) apply_context(e, context_from_text_in_order(*ordered));
        if (context) apply_context(e, *context);
        complete(e);
    }
    if (from != to) check_held(target, e);
    return encode(to, e);
}

void Engine::clear_kinds(Entity& e, const std::string& from, const Pack& target) const {
    if (from == target.format) return;
    // A cross-format conversion chooses the target kind by `requires`,
    // unless the record names a format `to` holds as a layer (v0.34):
    // Entity.kind kept when an `inner` line of `to` names its format,
    // Entity.inner_kind when it names `to` or such a format.
    auto layer = [&](const std::string& format) {
        return std::find(target.inner_formats.begin(), target.inner_formats.end(), format) != target.inner_formats.end();
    };
    if (!layer(e.kind.first)) e.kind = {};
    if (e.inner_kind.first != target.format && !layer(e.inner_kind.first)) e.inner_kind = {};
}

std::string Engine::finish_convert(Entity e, const std::string& from, const std::string& to,
                                   const Context* context) const {
    const Pack& target = pack(to);
    clear_kinds(e, from, target);
    if (from != to || context) {
        if (context) apply_context(e, *context);
        complete(e);
    }
    if (from != to) check_held(target, e);
    return encode(to, e);
}

// ---------------------------------------------------------------- the keys a conversion holds (0.94)

std::shared_ptr<const Engine::HeldKeys> Engine::held_keys(const Pack& p, const void* kind) const {
    const std::shared_ptr<HeldCache> cache = held_cache_;
    {
        std::lock_guard<std::mutex> lock(cache->m);
        auto it = cache->by_kind.find(kind);
        if (it != cache->by_kind.end()) return it->second;
    }
    auto out = std::make_shared<HeldKeys>();
    auto add = [&](const std::string& key) { out->keys.insert(key); };
    // 6a to 6c of 0.11 and ruling 24 of 0.30 over the common lines and the
    // kind's: every line whether or not it is written; a list by its entry,
    // not by its items' keys; a key named only by `switch`, a gate, a count or
    // a presence is not one.
    auto requires_of = [&](const std::vector<RequiresTerm>& terms, const std::vector<std::string>& keys) {
        for (const auto& t : terms) add(t.key);
        for (const auto& k : keys) add(k);
    };
    if (p.sequential) {
        using T = SeqNode::Type;
        const std::function<void(const std::vector<SeqNode>&)> walk = [&](const std::vector<SeqNode>& lines) {
            for (const auto& n : lines) {
                if (n.type == T::Field) {
                    add(n.field.key);
                    for (const auto& a : n.also) add(a.key);
                } else if (n.type == T::When) {
                    if (n.has_as) add(n.field.key);
                } else if (n.type == T::Group) {
                    add(n.list + "[]");
                } else if (n.type == T::Inner) {
                    out->inner.push_back(n.inner_format);
                } else {
                    walk(n.inner.lines);
                    for (const auto& c : n.cases) walk(c.body.lines);
                }
            }
        };
        const auto* k = static_cast<const SeqKind*>(kind);
        walk(p.seq.lines);
        walk(k->lines);
        requires_of(k->requires_terms, k->requires_keys);
    } else {
        const auto* k = static_cast<const Kind*>(kind);
        for (const auto& line : detail::active_lines(p, k)) {
            if (line.field && !line.field->extend) add(line.field->key);
            if (line.group) add(line.group->list + "[]");
        }
        requires_of(k->requires_terms, k->requires_keys);
    }
    // The model_keys of each `inner` line's pack that passes 0.34's checks 1 to 4.
    const Host host(*this);
    for (const auto& f : out->inner) {
        const Pack* in = nullptr;
        try {
            in = &host.reach(p, f);
        } catch (const Error&) {
            continue;
        }
        for (const auto& key : model_keys(in->format)) add(key);
    }
    std::lock_guard<std::mutex> lock(cache->m);
    return cache->by_kind.emplace(kind, std::move(out)).first->second;
}

void Engine::check_held(const Pack& p, const Entity& e, const void* kind, bool chosen, const Entity* kept) const {
    // Ruling 6: a pack without message kinds is not checked.
    if (p.sequential ? p.seq.kinds.empty() : p.kinds.empty()) return;
    if (!chosen) {
        // The kind encode chooses (0.5, 0.20, 0.34: Entity.inner_kind when
        // Entity.kind does not name the format); its no-kind comes first.
        const Entity* view = &e;
        Entity named;
        if (e.kind.first != p.format && e.inner_kind.first == p.format) {
            named = e;
            named.kind = e.inner_kind;
            view = &named;
        }
        if (p.sequential) {
#if GT_WIRE_BITS
            kind = detail::seq_run_line(p, *view).kind;
#else
            return;  // a sequential pack does not load in this build
#endif
        } else {
            kind = detail::select_encode_kind(p, *view);
        }
    }
    if (!kind) return;
    const std::shared_ptr<const HeldKeys> keys = held_keys(p, kind);
    // Ruling 4: a kept kind is not checked.
    const Entity& record = kept ? *kept : e;
    auto keeps = [&](const std::string& format) {
        return !format.empty() &&
               (format == p.format || std::find(keys->inner.begin(), keys->inner.end(), format) != keys->inner.end());
    };
    if (keeps(record.kind.first) || keeps(record.inner_kind.first)) return;
    // Held: a value of the entity (decode, context, derivation); a list with
    // at least one item, by its entry or as a `requires` key.
    for (const auto& kv : e.fields)
        if (keys->keys.count(kv.first)) return;
    for (const auto& kv : e.lists)
        if (!kv.second.empty() && (keys->keys.count(kv.first + "[]") || keys->keys.count(kv.first))) return;
    const std::string name =
        p.sequential ? static_cast<const SeqKind*>(kind)->name : static_cast<const Kind*>(kind)->name;
    throw Error(ErrorKind::NoKind, p.format, "",
                "the entity holds no key of the kind '" + name + "' (a conversion into a kind holds one of its keys)");
}

// ---------------------------------------------------------------- a run of inner messages (0.92)

namespace {
// Step 4 of 0.34's Decode: the message's keys join those of the outer lines.
Entity join_message(const Entity& outer, const Entity& message) {
    Entity e = outer;
    for (const auto& kv : message.fields) e.fields.emplace(kv.first, kv.second);
    for (const auto& kv : message.lists) e.lists.emplace(kv.first, kv.second);
    e.inner_kind = {};
    if (!message.kind.second.empty()) e.inner_kind = message.kind;
    return e;
}

// What the run operations read: the outer lines and the messages of a carrier.
struct RunRead {
    Entity outer;
    detail::RunSink sink;
    std::optional<Error> stopped;  // the error that stopped the outer lines
    std::optional<Error> failed;   // an outer transform-decode
    std::optional<Error> over;     // the items of all joined entities beyond max_items (ruling 5)
};
detail::RunLine run_line(const Pack& p, const Entity& e) {
#if GT_WIRE_BITS
    return detail::seq_run_line(p, e);
#else
    (void)p;  // a carrier pack is on `bits`
    (void)e;
    return {};
#endif
}

RunRead read_run(const Engine& eng, const Pack& p, const std::string& bytes) {
    RunRead r;
    r.sink.max_items = eng.max_items();
    const Host host(eng, &r.sink);
    detail::DecodeScope scope(eng.max_items());
    try {
        r.outer = decode_wire(p, bytes, &host);
    } catch (const Error& ex) {
        r.stopped = ex;
        return r;
    }
    try {
        scope.raise_failure();
        detail::finish_entries(p, r.outer);  // v0.62
    } catch (const Error& ex) {
        r.failed = ex;
    }
    // Ruling 5: over the messages whose decode came to its end, the outer
    // entity's items once for each and each message's own items, summed. The
    // outer lines count into this scope, each message into its own.
    if (r.sink.reached) {
        const std::uint64_t limit = eng.max_items();
        std::uint64_t sum = 0;
        bool beyond = false;
        for (const auto& m : r.sink.messages) {
            if (m.stopped) continue;
            const std::uint64_t add = scope.held;
            if (add > limit - sum || m.items > limit - sum - add) {
                beyond = true;
                break;
            }
            sum += add + m.items;
        }
        if (beyond)
            r.over = Error(ErrorKind::MalformedWire, p.format, "",
                           "the entities of the run of " + r.sink.inner_format + " hold more than " +
                               std::to_string(limit) + " items together");
    }
    return r;
}
}  // namespace

Engine::RunDecode Engine::decode_run(const std::string& format, const std::string& bytes) const {
    const Pack& p = pack(format);
    RunDecode out;
    if (!p.carrier) {
        // An ordinary message: its error is its one result (ruling 4).
        RunEntity one;
        try {
            one.entity = decode(format, bytes);
            out.outer = one.entity;
        } catch (const Error& ex) {
            one.error = ex;
        }
        out.messages.push_back(std::move(one));
        return out;
    }
    RunRead r = read_run(*this, p, bytes);
    if (!r.sink.reached && (r.sink.passed || !r.stopped)) {
        RunEntity one;
        if (r.stopped) one.error = r.stopped;
        else if (r.failed) one.error = r.failed;
        else one.entity = r.outer;
        out.outer = r.outer;
        out.messages.push_back(std::move(one));
        return out;
    }
    if (r.stopped) throw *r.stopped;
    if (r.failed) throw *r.failed;
    if (r.over) throw *r.over;
    for (const auto& m : r.sink.messages) {
        RunEntity one;
        if (m.error) one.error = m.error;
        else one.entity = join_message(r.outer, m.entity);
        out.messages.push_back(std::move(one));
    }
    out.outer = std::move(r.outer);
    return out;
}

std::vector<Engine::RunResult> Engine::convert_run(const std::string& from, const std::string& to,
                                                   const std::string& bytes,
                                                   const std::map<std::string, std::string>* context) const {
    const Pack& source = pack(from);
    const Pack& target = pack(to);
    std::vector<RunResult> out;
    auto result = [&](const std::function<std::string()>& make) {
        RunResult one;
        try {
            one.output = make();
        } catch (const Error& ex) {
            if (target.carrier) throw;  // to a carrier pack every error fails the call
            one.error = ex;
        }
        out.push_back(std::move(one));
    };
    // Keys of the context are read and checked once, after the decode errors.
    Context ctx;
    auto read_context = [&]() {
        if (!context) return;
        ctx = context_from_text(*context);
    };
    const Context* given = context ? &ctx : nullptr;

    // An ordinary message (ruling 4): one result.
    auto ordinary = [&](const Entity* e, const std::optional<Error>& failed) {
        if (failed) {
            if (target.carrier) throw *failed;
            out.push_back(RunResult{std::string(), failed});
            return;
        }
        read_context();
        result([&] { return finish_convert(*e, from, to, given); });
    };
    if (!source.carrier) {
        Entity e;
        std::optional<Error> failed;
        try {
            e = decode(from, bytes);
        } catch (const Error& ex) {
            failed = ex;
        }
        ordinary(&e, failed);
        return out;
    }

    const RunRead r = read_run(*this, source, bytes);
    if (!r.sink.reached && (r.sink.passed || !r.stopped)) {
        ordinary(&r.outer, r.stopped ? r.stopped : r.failed);
        return out;
    }
    const std::vector<detail::RunMessage>& messages = r.sink.messages;
    // The errors of the call, in phases (ruling 4): those that stop a decode,
    // in reading order, then the other decode errors.
    if (target.carrier)
        for (const auto& m : messages)
            if (m.stopped) throw *m.error;
    if (r.stopped) throw *r.stopped;
    if (r.failed) throw *r.failed;
    if (target.carrier)
        for (const auto& m : messages)
            if (m.error) throw *m.error;
    if (r.over) throw *r.over;  // ruling 5: after every other decode error, before context
    read_context();

    if (!target.carrier) {
        for (const auto& m : messages) {
            if (m.error) out.push_back(RunResult{std::string(), m.error});
            else result([&] { return finish_convert(join_message(r.outer, m.entity), from, to, given); });
        }
        return out;
    }

    // Carrier pack to carrier pack (ruling 6): the outer lines from the outer entity alone.
    Entity outer = r.outer;
    if (from != to) outer.kind = {};
    if (from != to || given) {
        if (given) apply_context(outer, *given);
        complete(outer);
    }
    const detail::RunLine run = run_line(target, outer);
    if (!run.line) {
        // A kind without a `run` line takes exactly one message.
        if (messages.size() != 1)
            throw Error(ErrorKind::MessageCount, to, "",
                        "the kind '" + (run.kind ? run.kind->name : std::string()) + "' has no 'inner ... run' line and "
                        "takes exactly one message, not " + std::to_string(messages.size()));
        Entity e = join_message(r.outer, messages.front().entity);
        clear_kinds(e, from, target);
        if (from != to || given) {
            if (given) apply_context(e, *given);
            complete(e);
        }
        // 0.94 ruling 7: the joined entity is checked as `convert`, ruling 4
        // included, so the kind the message records can be a kept kind.
        if (from != to) check_held(target, e, run.kind, true);
        if (run.kind) e.kind = {to, run.kind->name};
        out.push_back(RunResult{encode(to, e), std::nullopt});
        return out;
    }
    if (from != to) {
        // The outer entity joined with the first message, or alone when the run is empty.
        Entity e = messages.empty() ? r.outer : join_message(r.outer, messages.front().entity);
        clear_kinds(e, from, target);
        if (given) apply_context(e, *given);
        complete(e);
        // 0.94 ruling 7: with a `run` line the kind the first message records
        // is not a kept kind; only the outer entity's record can keep one.
        Entity kept = r.outer;
        clear_kinds(kept, from, target);
        check_held(target, e, run.kind, true, &kept);
    }
    std::vector<std::string> written(messages.size());
    std::vector<char> done(messages.size(), 0);
    detail::RunSource messages_of;
    messages_of.count = messages.size();
    messages_of.hex = [&](const Pack& inner, std::size_t k) {
        if (done[k]) return written[k];  // the outer lines may be encoded more than once (0.20 ruling 33)
        Entity e = join_message(r.outer, messages[k].entity);
        clear_kinds(e, from, target);
        if (given) apply_context(e, *given);
        if (given || inner.format != r.sink.inner_format) complete(e);
        written[k] = Host(*this).encode(inner, e);
        done[k] = 1;
        return written[k];
    };
    const Host host(*this, nullptr, &messages_of);
    out.push_back(RunResult{encode_wire(target, outer, &host), std::nullopt});
    return out;
}

const ModelKey* Engine::find_key(const std::string& key) const {
    std::string mod, name;
    split_model_key(key, mod, name);
    auto it = modules_.find(mod);
    return it == modules_.end() ? nullptr : it->second.find(name);
}

std::string Engine::convert_text_in_order(const std::string& from, const std::string& to, const std::string& bytes,
                                          const TextContext& context) const {
    return convert_impl(from, to, bytes, nullptr, nullptr, &context);
}

Engine::Context Engine::context_from_text(const std::map<std::string, std::string>& text) const {
    return context_from_text_in_order(TextContext(text.begin(), text.end()));
}

Engine::Context Engine::context_from_text_in_order(const TextContext& text) const {
    Context out;
    for (const auto& kv : text) {
        const ModelKey* k = find_key(kv.first);
        // A list where a scalar key is expected (0.7 ruling 18).
        if (!k && is_list(kv.first))
            throw Error(ErrorKind::KeyTypeMismatch, "", "", "context key '" + kv.first + "' is a list, not a key");
        if (!k) throw Error(ErrorKind::UndeclaredKey, "", "", "no loaded module declares context key '" + kv.first + "'");
        if (detail::is_entry_name(kv.first, false))  // v0.62
            throw Error(ErrorKind::ExtensionRead, "", "",
                        "context key '" + kv.first + "' is a key of the entries of 'extensions', which no context sets");
        try {
            out[kv.first] = detail::read_as(kv.second, k->type);
        } catch (const std::invalid_argument&) {
            throw Error(ErrorKind::KeyTypeMismatch, "", "",
                        "context value '" + kv.second + "' cannot be read as key '" + kv.first + "', which is " +
                            key_type_name(k->type));
        }
    }
    return out;
}

void Engine::apply_context(Entity& entity, const Context& context) const {
    for (const auto& kv : context) {
        const ModelKey* k = find_key(kv.first);
        if (!k && is_list(kv.first))
            throw Error(ErrorKind::KeyTypeMismatch, "", "", "context key '" + kv.first + "' is a list, not a key");
        if (!k) throw Error(ErrorKind::UndeclaredKey, "", "", "no loaded module declares context key '" + kv.first + "'");
        if (detail::is_entry_name(kv.first, false))  // v0.62
            throw Error(ErrorKind::ExtensionRead, "", "",
                        "context key '" + kv.first + "' is a key of the entries of 'extensions', which no context sets");
        const bool fits = (k->type == KeyType::String && kv.second.kind == Value::Kind::String) ||
                          (k->type == KeyType::Float && kv.second.kind == Value::Kind::Float) ||
                          (k->type == KeyType::Int && kv.second.kind == Value::Kind::Int);
        if (!fits)
            throw Error(ErrorKind::KeyTypeMismatch, "", "",
                        "context key '" + kv.first + "' is " + key_type_name(k->type) +
                            " and the value supplied is not");
    }
    for (const auto& kv : context) entity.fields.emplace(kv.first, kv.second);  // only the keys the entity lacks
}

void Engine::complete(Entity& entity) const {
    for (int pass = 0; pass < 8; ++pass) {
        bool set = false;
        for (const auto& m : modules_)
            for (const auto& d : m.second.derives)
                if (detail::apply_derive(d, entity)) set = true;
        if (!set) break;
    }
}

bool Engine::is_list(const std::string& list) const {
    std::string mod, name;
    split_model_key(list, mod, name);
    auto it = modules_.find(mod);
    return it != modules_.end() && it->second.find_list(name) != nullptr;
}

Capability Engine::capability(const std::string& from, const std::string& to) const {
    // 6f: `from`, then `to`.
    const std::vector<std::string> source = model_keys(from);
    const std::vector<std::string> target = model_keys(to);
    std::unordered_set<std::string> in_target(target.begin(), target.end());
    // v0.62: only a pack with an `extensions` line is a target for the list;
    // `extend` writes nothing.
    if (!pack(to).has_extensions) in_target.erase("extensions[]");
    Capability c;
    // 6d: entries compared as exact text, in the order of model_keys(from).
    for (const auto& k : source) (in_target.count(k) ? c.carried : c.dropped).push_back(k);
    // 6e: none when nothing is carried, else full when nothing is dropped.
    c.grade = c.carried.empty() ? "none" : c.dropped.empty() ? "full" : "partial";
    return c;
}

std::vector<std::string> Engine::model_keys(const std::string& format) const {
    const Pack& p = pack(format);
    std::vector<std::string> out;
    std::unordered_set<std::string> seen;
    // A list is `<list>[]` and an item key `<list>[].<key>`, nested lists likewise.
    struct Walk {
        std::vector<std::string>& out;
        std::unordered_set<std::string>& seen;
        void add(const std::string& key) {
            if (seen.insert(key).second) out.push_back(key);
        }
        void lines(const std::vector<detail::LineRef>& ls, const std::string& prefix) {
            for (const auto& line : ls) {
                // v0.62: `extend` and `extensions` add the entry `extensions[]` at their place.
                if (line.field && line.field->extend) add(prefix + "extensions[]");
                else if (line.field) add(prefix + line.field->key);
                if (!line.group) continue;
                const std::string list = prefix + line.group->list + "[]";
                add(list);
                if (line.group->ext_container) continue;
                lines(detail::group_lines(*line.group), list + ".");
            }
        }
    } walk{out, seen};
    if (p.sequential) {
        // v0.34: each `inner` line on its own; one whose pack does not pass
        // the checks made where the line is reached adds nothing.
        const Host host(*this);
        const std::function<void(const std::string&)> inner = [&](const std::string& name) {
            const Pack* in = nullptr;
            try {
                in = &host.reach(p, name);
            } catch (const Error&) {
                return;
            }
            for (const auto& key : model_keys(in->format)) walk.add(key);
        };
        detail::seq_model_keys(p.seq, "", [&](const std::string& key) { walk.add(key); }, &inner);
        return out;
    }
    walk.lines(detail::active_lines(p, nullptr), "");
    const Pack none;  // the lines of each kind alone, in line order
    for (const auto& k : p.kinds) walk.lines(detail::active_lines(none, &k), "");
    return out;
}

}  // namespace goat_transformers

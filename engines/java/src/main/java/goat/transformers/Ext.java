package goat.transformers;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Extension entries (engine-spec 0.62): the list {@code extensions} of {@code core}, its eight keys, the checks of
 * an entry, and the entries of one decode.
 */
final class Ext {
    private Ext() {}

    static final String LIST = "extensions";
    /** The keys of an entry, in the order of Model additions. */
    static final List<String> KEYS = List.of("ext_key", "ext_type", "ext_text", "ext_int", "ext_float", "ext_unit",
            "ext_source", "ext_producer");
    /** The declared type of each of {@link #KEYS}. */
    static final List<String> KEY_TYPES = List.of("string", "string", "string", "int", "float", "string", "string", "string");
    /** The members of a container item, in the order they are written. */
    static final List<String> MEMBERS = List.of("key", "type", "value", "unit", "source", "producer");
    static final Pattern KEY = Pattern.compile("[a-z][a-z0-9_]*");
    static final int MAX_ENTRIES = 16, MAX_KEY = 48, MAX_UNIT = 32, MAX_SOURCE = 128, MAX_PRODUCER = 64, MAX_TEXT = 256;

    /** One {@code extend} line (engine-spec 0.62), held by the {@link Pack.Field} that reads its locator. */
    static final class Extend {
        final String key;
        /** {@code text}, {@code int} or {@code float}. */
        final String type;
        final String unit;
        /** The kind the line stands in, or null for a common line. */
        final String kind;

        Extend(String key, String type, String unit, String kind) {
            this.key = key;
            this.type = type;
            this.unit = unit;
            this.kind = kind;
        }
    }

    /** True when a model key, as a line writes it, is one of the eight keys of an entry (a key of {@code core}). */
    static boolean isExtKey(String modelKey) {
        return modelKey != null && ModelModule.moduleOf(modelKey).equals(ModelModule.CORE)
                && modelKey.indexOf('.') < 0 && KEYS.contains(modelKey);
    }

    /** True when a model key names the list {@code extensions} or one of the eight keys. */
    static boolean namesEntries(String modelKey) {
        return modelKey != null && (modelKey.equals(LIST) || isExtKey(modelKey));
    }

    static int bytes(String s) { return s.getBytes(StandardCharsets.UTF_8).length; }

    static boolean validKey(String k) { return KEY.matcher(k).matches() && bytes(k) <= MAX_KEY; }

    static boolean validType(String t) { return t.equals("text") || t.equals("int") || t.equals("float"); }

    /** The model type a type word names. */
    static String modelType(String type) { return type.equals("text") ? "string" : type; }

    /** The key that holds an entry's value. */
    static String valueKey(String type) { return "ext_" + type; }

    static GtException invalid(String format, String why) {
        return new GtException(GtException.Code.EXTENSION_INVALID, format, null, why);
    }

    static GtException tooLarge(String format, String why) {
        return new GtException(GtException.Code.EXTENSION_TOO_LARGE, format, null, why);
    }

    static GtException seventeenth(String format) {
        return tooLarge(format, "entry " + (MAX_ENTRIES + 1) + ": an entity holds at most " + MAX_ENTRIES + " entries");
    }

    /**
     * A container item read from the wire as its members' texts (xml attributes): the entry, or the error of the item.
     * {@code value} is read in the grammar of the {@code int} and {@code float} transforms. {@code n} counts from 1.
     */
    static Object fromTexts(Map<String, String> members, int n, String format) {
        String at = "entry " + n + ": ";
        for (String m : members.keySet()) {
            if (!MEMBERS.contains(m)) return invalid(format, at + "\"" + m + "\" is not a member of an entry");
        }
        for (String m : MEMBERS) {
            if (!m.equals("unit") && members.get(m) == null) return invalid(format, at + "the member " + m + " is missing");
        }
        String type = members.get("type");
        if (!validType(type)) return invalid(format, at + "type \"" + type + "\" is not text, int or float");
        Object v;
        String text = members.get("value");
        if (type.equals("text")) {
            v = text;
        } else {
            try {
                v = (type.equals("int") ? Transform.INT : Transform.FLOAT).decode(text);
            } catch (IllegalArgumentException ex) {
                return invalid(format, at + "value \"" + text + "\" is not " + type + ": " + ex.getMessage());
            }
        }
        return entry(members.get("key"), type, v, members.get("unit"), members.get("source"), members.get("producer"), n, format);
    }

    /** An entry from its parts, checked by the rules of Decode: the entry, or its error. */
    static Object entry(String key, String type, Object value, String unit, String source, String producer, int n, String format) {
        String at = "entry " + n + ": ";
        if (!validKey(key)) return invalid(format, at + "key \"" + key + "\" is not [a-z][a-z0-9_]* of at most 48 bytes");
        if (unit != null && unit.isEmpty()) return invalid(format, at + "an empty unit");
        if (source.isEmpty()) return invalid(format, at + "an empty source");
        if (producer.isEmpty()) return invalid(format, at + "an empty producer");
        if (unit != null && bytes(unit) > MAX_UNIT) return tooLarge(format, at + "the unit is over " + MAX_UNIT + " bytes");
        if (bytes(source) > MAX_SOURCE) return tooLarge(format, at + "the source is over " + MAX_SOURCE + " bytes");
        if (bytes(producer) > MAX_PRODUCER) return tooLarge(format, at + "the producer is over " + MAX_PRODUCER + " bytes");
        if (value instanceof String && bytes((String) value) > MAX_TEXT) {
            return tooLarge(format, at + "the text value is over " + MAX_TEXT + " bytes");
        }
        Entity e = new Entity();
        e.put("ext_key", key);
        e.put("ext_type", type);
        e.put(valueKey(type), value);
        if (unit != null) e.put("ext_unit", unit);
        e.put("ext_source", source);
        e.put("ext_producer", producer);
        return e;
    }

    /** Check one entry of an entity before encode writes it (Encode, rulings 5 and 9): null, or its error. */
    static GtException check(Entity entry, int n, String format) {
        String at = "entry " + n + ": ";
        if (!entry.lists().isEmpty()) return invalid(format, at + "an entry holds no list");
        for (String k : entry.fields().keySet()) {
            if (!KEYS.contains(k)) return invalid(format, at + "\"" + k + "\" is not a key of an entry");
        }
        Object key = entry.get("ext_key"), type = entry.get("ext_type");
        Object unit = entry.get("ext_unit"), source = entry.get("ext_source"), producer = entry.get("ext_producer");
        if (!(key instanceof String)) return invalid(format, at + "ext_key is missing");
        if (!(type instanceof String) || !validType((String) type)) return invalid(format, at + "ext_type is not text, int or float");
        if (!(source instanceof String)) return invalid(format, at + "ext_source is missing");
        if (!(producer instanceof String)) return invalid(format, at + "ext_producer is missing");
        if (unit != null && !(unit instanceof String)) return invalid(format, at + "ext_unit is not text");
        String vk = valueKey((String) type);
        Object v = entry.get(vk);
        for (String other : List.of("ext_text", "ext_int", "ext_float")) {
            if (!other.equals(vk) && entry.get(other) != null) {
                return invalid(format, at + "ext_type is " + type + " and the entry also holds " + other);
            }
        }
        boolean typed = type.equals("text") ? v instanceof String : type.equals("int") ? v instanceof Long
                : v instanceof Double && Double.isFinite((Double) v);
        if (!typed) return invalid(format, at + "ext_type is " + type + " and " + vk + " is " + (v == null ? "absent" : "not " + type));
        Object r = entry((String) key, (String) type, v, (String) unit, (String) source, (String) producer, n, format);
        return r instanceof GtException ? (GtException) r : null;
    }

    /** Every entry of the entity, checked before encode writes them: the 17th is too large. Throws the first error. */
    static void checkAll(List<Entity> entries, String format) {
        for (int i = 0; i < entries.size(); i++) {
            if (i >= MAX_ENTRIES) throw seventeenth(format);
            GtException ex = check(entries.get(i), i + 1, format);
            if (ex != null) throw ex;
        }
    }

    /** The value text an xml item writes: as is for text, as the {@code int} and {@code float} transforms write. */
    static String valueText(Entity entry) {
        Object type = entry.get("ext_type");
        if ("int".equals(type) && entry.get("ext_int") instanceof Long) return Transform.INT.encode(entry.get("ext_int"));
        if ("float".equals(type) && entry.get("ext_float") instanceof Double) return Transform.FLOAT.encode(entry.get("ext_float"));
        Object v = type instanceof String ? entry.get(valueKey((String) type)) : null;
        return v == null ? "" : v.toString();
    }

    /**
     * The entries of one decode (engine-spec 0.62, The entries of one decode), after every other line was read: the
     * container items the codec left on the entity, then one entry per {@code extend} line that gave a value, in line
     * order. Moves the values of the {@code extend} lines out of the entity and sets the list when there is an entry.
     */
    static void finishDecode(Pack pack, Pack.Kind kind, Entity e) {
        List<Object> items = e.extItems;
        e.extItems = null;
        if (items == null && !pack.hasExtend) return;
        List<Entity> out = new ArrayList<>();
        if (items != null) {
            for (Object it : items) {
                if (out.size() >= MAX_ENTRIES) throw seventeenth(pack.format);
                if (it instanceof GtException) throw (GtException) it;
                out.add((Entity) it);
            }
        }
        if (pack.hasExtend) {
            List<Pack.Field> lines = new ArrayList<>();
            extendLines(kind.lines, lines);
            for (Pack.Field f : lines) {
                Object v = e.fields().remove(f.key);
                if (v == null) continue;
                if (out.size() >= MAX_ENTRIES) throw seventeenth(pack.format);
                Extend x = f.ext;
                String kindName = !pack.hasKinds ? null : x.kind != null ? x.kind : kind.name;
                String source = pack.format + "/" + (kindName == null ? "" : kindName + "/") + f.locator;
                Object r = entry(x.key, x.type, v, x.unit, source, pack.format + "@" + pack.version, out.size() + 1, pack.format);
                if (r instanceof GtException) throw (GtException) r;
                out.add((Entity) r);
            }
        }
        if (!out.isEmpty()) e.putList(LIST, out);
    }

    /** The {@code extend} lines among {@code lines} and in their gate blocks, in line order. */
    static void extendLines(List<Pack.Line> lines, List<Pack.Field> out) {
        for (Pack.Line l : lines) {
            if (l instanceof Pack.Field && ((Pack.Field) l).ext != null) out.add((Pack.Field) l);
            else if (l instanceof Pack.Gate) extendLines(((Pack.Gate) l).body.lines, out);
        }
    }
}

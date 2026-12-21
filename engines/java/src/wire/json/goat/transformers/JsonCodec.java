package goat.transformers;

import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * The {@code json} wire: the message is one JSON object. A locator is one or more member names separated by
 * {@code .}; each name but the last addresses a nested object. Residue is every unmapped scalar member at any
 * depth of nested objects, keyed by its path, holding its canonical JSON text.
 */
final class JsonCodec extends JsonTree<Map<String, Object>> {
    JsonCodec(Pack pack) {
        super(pack);
        for (Pack.Kind k : pack.kinds) prepare(k.scope);
    }

    @Override
    @SuppressWarnings("unchecked")
    Map<String, Object> parse(String text) {
        Object doc;
        try {
            doc = Json.parse(text);
        } catch (Json.ParseException ex) {
            throw malformed(ex.getMessage());
        }
        if (!(doc instanceof Map)) throw malformed("top level is not a JSON object");
        return (Map<String, Object>) doc;
    }

    @Override
    boolean holds(Map<String, Object> top, Pack.When when) {
        return Json.holds(member(top, (String[]) when.loc), when);
    }

    @Override
    Entity decodeKind(Map<String, Object> top, Pack.Kind kind) {
        Entity e = new Entity();
        Failures fails = new Failures(pack.format);
        Set<String> mapped = new HashSet<>();
        decodeScope(top, kind.scope, e, fails, mapped);
        if (kind.scope.extLocator != null) {
            // engine-spec 0.62: the container is not residue, and its numbers are checked as entries
            Object c = member(top, kind.scope.extLocator.split("\\.", -1));
            if (c != null) {
                fails.read.put(c, Boolean.TRUE);
                e.extItems = containerItems(c);
            }
        }
        unreadOverflow(top, fails.read);
        residue(top, "", mapped, kind.scope.extLocator, e);
        finishDecode(e, fails);
        return e;
    }

    /**
     * A number outside the double range that no field reads, anywhere in the document (arrays, members of group
     * items and when members included), is malformed-wire (ruling 27 of 0.15).
     */
    @SuppressWarnings("unchecked")
    private void unreadOverflow(Object v, java.util.Map<Object, Boolean> read) {
        if (v instanceof Map) {
            if (read.containsKey(v)) return;   // an extensions container that is an object (engine-spec 0.62)
            for (Object c : ((Map<String, Object>) v).values()) unreadOverflow(c, read);
        } else if (v instanceof List) {
            if (read.containsKey(v)) return;   // an extensions container (engine-spec 0.62)
            for (Object c : (List<Object>) v) unreadOverflow(c, read);
        } else if (v instanceof Json.Num && !read.containsKey(v)) {
            String t = ((Json.Num) v).text;
            if (Double.isInfinite(Double.parseDouble(t))) throw malformed("number out of range: " + t);
        }
    }

    @SuppressWarnings("unchecked")
    private void residue(Map<String, Object> obj, String prefix, Set<String> mapped, String ext, Entity e) {
        for (Map.Entry<String, Object> m : obj.entrySet()) {
            String name = m.getKey();
            if (name.indexOf('.') >= 0) continue;        // not addressable: dropped
            String path = prefix.isEmpty() ? name : prefix + "." + name;
            Object v = m.getValue();
            if (path.equals(ext)) continue;   // a container of entries is not residue (engine-spec 0.62)
            if (v instanceof Map) {
                residue((Map<String, Object>) v, path, mapped, ext, e);
            } else if (v instanceof String || v instanceof Boolean) {
                if (!mapped.contains(path)) e.putResidue(pack.format, path, Json.write(v));
            } else if (v instanceof Json.Num) {
                if (!mapped.contains(path)) {
                    String text;
                    try {
                        text = Json.canonNumber(((Json.Num) v).text);
                    } catch (IllegalArgumentException ex) {
                        throw malformed(ex.getMessage());
                    }
                    e.putResidue(pack.format, path, text);
                }
            }
            // arrays and null members are not carried
        }
    }

    /**
     * The items of an {@code extensions} container (engine-spec 0.62): each array element the entry or its error. A
     * container that is not an array is the error of entry 1.
     */
    @SuppressWarnings("unchecked")
    private List<Object> containerItems(Object c) {
        List<Object> out = new java.util.ArrayList<>();
        if (!(c instanceof List)) {
            out.add(Ext.invalid(pack.format, "entry 1: the container is " + typeName(c) + ", not an array"));
            return out;
        }
        List<Object> arr = (List<Object>) c;
        for (int i = 0; i < arr.size(); i++) out.add(containerItem(arr.get(i), i + 1));
        return out;
    }

    @SuppressWarnings("unchecked")
    private Object containerItem(Object v, int n) {
        String at = "entry " + n + ": ";
        if (!(v instanceof Map)) return Ext.invalid(pack.format, at + "the item is " + (v == Json.NULL ? "null" : typeName(v)) + ", not an object");
        Map<String, Object> m = (Map<String, Object>) v;
        for (String k : m.keySet()) {
            if (!Ext.MEMBERS.contains(k)) return Ext.invalid(pack.format, at + "\"" + k + "\" is not a member of an entry");
        }
        for (String k : Ext.MEMBERS) {
            if (!m.containsKey(k)) {
                if (k.equals("unit")) continue;
                return Ext.invalid(pack.format, at + "the member " + k + " is missing");
            }
            if (!k.equals("value") && !(m.get(k) instanceof String)) {
                return Ext.invalid(pack.format, at + "the member " + k + " is not a string");
            }
        }
        String type = (String) m.get("type");
        if (!Ext.validType(type)) return Ext.invalid(pack.format, at + "type \"" + type + "\" is not text, int or float");
        Object raw = m.get("value"), value;
        if (type.equals("text")) {
            if (!(raw instanceof String)) return Ext.invalid(pack.format, at + "a text value is a JSON string");
            value = raw;
        } else {
            if (!(raw instanceof Json.Num)) return Ext.invalid(pack.format, at + "an " + type + " value is a JSON number");
            try {
                value = decodeValue(type.equals("int") ? Transform.INT : Transform.FLOAT, raw);
            } catch (IllegalArgumentException ex) {
                return Ext.invalid(pack.format, at + ex.getMessage());
            }
        }
        return Ext.entry((String) m.get("key"), type, value, (String) m.get("unit"), (String) m.get("source"),
                (String) m.get("producer"), n, pack.format);
    }

    @Override
    String encodeKind(Entity e, Pack.Kind kind) {
        LinkedHashMap<String, Object> top = new LinkedHashMap<>();
        encodeScope(top, kind.scope, e);
        for (Map.Entry<String, String> r : e.residue(pack.format).entrySet()) {
            String[] path = r.getKey().split("\\.", -1);
            Map<String, Object> obj = parent(top, path);
            if (obj == null) continue;
            String last = path[path.length - 1];
            Object have = obj.get(last);
            if (have == null) obj.put(last, new Json.Raw(r.getValue()));
        }
        unplace(top);
        prune(top);
        return Json.write(top);
    }
}

package goat.transformers;

import java.math.BigDecimal;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * JSON objects read and written through the lines of a scope: the {@code json} wire's message, and the items of a
 * {@code json} or {@code geojson} group. Both the {@code json} and the {@code geojson} wire carry this class, so a
 * build with {@code geojson} has what its groups need and nothing of the {@code json} wire (ruling 1d of 0.24).
 */
abstract class JsonTree<W> extends Codec<W> {
    JsonTree(Pack pack) { super(pack); }

    /** One JSON value to the model value of a field: as the {@code json} wire reads it, unless overridden. */
    Object readValue(Transform t, Object v) { return decodeValue(t, v); }

    private static final String[] ITSELF = new String[0];

    /** Split every locator of the scope into its member names; {@code .} (the item itself) is the empty path. */
    static void prepare(Pack.Scope scope) {
        for (Pack.Line l : scope.lines) {
            if (l.loc != null) continue;                 // a common line, already done for another kind
            l.loc = l.locator.equals(".") ? ITSELF : l.locator.split("\\.", -1);
            if (l instanceof Pack.Group) prepare(((Pack.Group) l).body);
        }
    }

    /** The value at a path, or null when a member on the way is absent, {@code null} or not an object. */
    @SuppressWarnings("unchecked")
    static Object member(Map<String, Object> top, String[] path) {
        Map<String, Object> cur = top;
        for (int i = 0; i < path.length; i++) {
            Object v = cur.get(path[i]);
            if (v == null || v == Json.NULL) return null;
            if (i == path.length - 1) return v;
            if (!(v instanceof Map)) return null;
            cur = (Map<String, Object>) v;
        }
        return null;
    }

    static String typeName(Object v) {
        if (v instanceof String) return "a string";
        if (v instanceof Json.Num) return "a number";
        if (v instanceof Boolean) return "a boolean";
        if (v instanceof Map) return "an object";
        return "an array";
    }

    /** One JSON value to its model value. Throws IllegalArgumentException on the wrong JSON type or a bad value. */
    static Object decodeValue(Transform t, Object v) {
        switch (t) {
            case STRING:
                if (v instanceof String) return v;
                throw new IllegalArgumentException("string needs a JSON string, found " + typeName(v));
            case FLOAT:
                if (v instanceof Json.Num) {
                    double d = Double.parseDouble(((Json.Num) v).text);
                    if (!Double.isFinite(d)) throw new IllegalArgumentException("number out of range: " + v);
                    return d;
                }
                throw new IllegalArgumentException("float needs a JSON number, found " + typeName(v));
            case INT:
                if (v instanceof Json.Num) {
                    try {
                        return new BigDecimal(((Json.Num) v).text).longValueExact();
                    } catch (ArithmeticException | NumberFormatException ex) {
                        throw new IllegalArgumentException("not an integer in 64-bit range: " + v);
                    }
                }
                throw new IllegalArgumentException("int needs a JSON number, found " + typeName(v));
            case ISO8601_MS:
            case ISO8601_SHORT:
            case ISO8601_S:
            case ISO8601_SI:
                if (v instanceof String) return Transform.parseIso((String) v);
                throw new IllegalArgumentException(t.wireName() + " needs a JSON string, found " + typeName(v));
            case BOOL:
                if (v instanceof Boolean) return ((Boolean) v) ? 1L : 0L;
                throw new IllegalArgumentException("bool needs true or false, found " + typeName(v));
            default:
                throw new IllegalStateException(t.name());
        }
    }

    /** {@code codestr} and {@code codenum}: the member must be a string, on geojson too (ruling 11 of 0.46). */
    static Object decodeCodes(Pack.Field f, Object v) {
        if (!(v instanceof String)) throw new IllegalArgumentException(f.codesName + " needs a JSON string, found " + typeName(v));
        return f.codes.decodeText((String) v);
    }

    /**
     * Decode the lines of one scope from a JSON value into {@code e}: the message object, or one array element of
     * a group ({@code mapped} is then null: items carry no residue). The items of a {@code geojson} group read
     * their values as that wire reads them (ruling 7 of 0.7), through {@link #readValue}.
     */
    @SuppressWarnings("unchecked")
    void decodeScope(Object el, Pack.Scope scope, Entity e, Failures fails, Set<String> mapped) {
        Map<String, Object> obj = el instanceof Map ? (Map<String, Object>) el : null;
        for (Pack.Line l : scope.lines) {
            String[] path = (String[]) l.loc;
            if (l instanceof Pack.Group) {
                if (mapped != null) mapped.add(l.locator);
                Pack.Group g = (Pack.Group) l;
                Object v = obj == null ? null : member(obj, path);
                if (v == null) continue;                    // absent or null: the list is absent
                e.putList(g.list, decodeItems(g, v, fails));
                continue;
            }
            if (l instanceof Part.Const) {
                if (mapped != null) mapped.add(l.locator);
                Object token = obj == null ? null : member(obj, path);
                if (token != null) checkConst((Part.Const) l, token, e, fails);
                continue;
            }
            if (!(l instanceof Pack.Field)) {
                // `when <locator> present` does not map the member (ruling 27 of 0.5); a value or a const does.
                if (mapped != null && !((Pack.When) l).present) mapped.add(l.locator);
                continue;
            }
            if (mapped != null) mapped.add(l.locator);
            Pack.Field f = (Pack.Field) l;
            Object v = path.length == 0 ? (el == Json.NULL ? null : el) : obj == null ? null : member(obj, path);
            if (v instanceof Json.Num) fails.read.put(v, Boolean.TRUE);  // a field maps it (ruling 27 of 0.15)
            if (settled(f, e)) continue;         // an earlier line already gave the key its value
            if (path.length == 0) {
                if (v instanceof Map || v instanceof List) {
                    fails.add(f, "the item is " + typeName(v) + ", not a scalar", e);
                    continue;
                }
            }
            if (v == null) continue;                    // absent or null: the key is absent
            // a string's text, or a number's or boolean's canonical text: a sentinel yields no value (Version 0.9)
            if (f.absent != null && f.absent.matches(Sentinels.jsonRaw(v))) continue;
            Object d;
            try {
                if (f.scale != null) {
                    // scale and iscale need a number, on geojson too (ruling 23 of 0.15); iscale reads its text as written
                    if (!(v instanceof Json.Num)) throw new IllegalArgumentException(f.scale.wireName() + " needs a JSON number, found " + typeName(v));
                    d = f.scale.decode(((Json.Num) v).text);
                } else if (f.codes != null) {
                    d = decodeCodes(f, v);
                } else {
                    d = readValue(f.transform, v);
                    if (f.part != null) d = f.part.of((String) d);
                }
            } catch (IllegalArgumentException ex) {
                fails.add(f, ex.getMessage(), e);
                continue;
            }
            putDecoded(f, d, e, fails);
        }
    }

    /** A {@code const ... part} line against a member; one {@code string} cannot read fails it too (ruling 4 of 0.64). */
    private void checkConst(Part.Const c, Object v, Entity e, Failures fails) {
        String token;
        try {
            token = (String) readValue(Transform.STRING, v);
        } catch (IllegalArgumentException ex) {
            fails.add(c.report, ex.getMessage(), e, true);
            return;
        }
        checkConst(c, token, e, fails);
    }

    /** The items of a group from the value at its locator: one item per array element, in order. */
    @SuppressWarnings("unchecked")
    List<Entity> decodeItems(Pack.Group g, Object v, Failures fails) {
        if (!(v instanceof List)) throw malformed("the member at " + g.locator + " is " + typeName(v) + ", not an array");
        List<Object> arr = (List<Object>) v;
        List<Entity> items = new ArrayList<>(arr.size());
        takeItems(arr.size());   // the array is parsed already; its items are counted before any is read
        for (Object el : arr) {
            Entity item = new Entity();
            decodeScope(el, g.body, item, fails, null);
            items.add(item);
        }
        return items;
    }

    /** A model value to its JSON value. */
    static Object encodeValue(Transform t, Object v) {
        switch (t) {
            case STRING:
            case ISO8601_MS:
            case ISO8601_SHORT:
            case ISO8601_S:
            case ISO8601_SI:
                return t.encode(v);
            case FLOAT:
            case INT:
                return new Json.Num(t.encode(v));
            case BOOL:
                return t.encode(v).equals("true") ? Boolean.TRUE : Boolean.FALSE;
            default:
                throw new IllegalStateException(t.name());
        }
    }

    /**
     * The object that holds the last name of {@code path}, creating the nested objects on the way so each takes
     * the position of the first line that addresses into it. Null when a member on the way already holds a scalar.
     */
    @SuppressWarnings("unchecked")
    static Map<String, Object> parent(Map<String, Object> top, String[] path) {
        Map<String, Object> cur = top;
        for (int i = 0; i < path.length - 1; i++) {
            Object v = cur.get(path[i]);
            if (v == null || v == RESERVED || v == NULLED) {
                v = new LinkedHashMap<String, Object>();
                cur.put(path[i], v);
            } else if (!(v instanceof Map)) {
                return null;
            }
            cur = (Map<String, Object>) v;
        }
        return cur;
    }

    static boolean isEmptyObject(Object v) { return v instanceof Map && ((Map<?, ?>) v).isEmpty(); }

    /** A sentinel written for an absent key: a later line whose key is present writes over it (ruling 16 of 0.9). */
    static final class Placed {
        final Object v;
        Placed(Object v) { this.v = v; }
    }

    /**
     * The place of a member the first line naming it wrote nothing at: a later line on the locator writes there
     * (ruling 23 of 0.9, ruling 1 of 0.18). Removed when no line wrote.
     */
    static final Object RESERVED = new Object();

    /**
     * A member a line with {@code null} (engine-spec 0.56) writes as {@code null} because no line on it wrote a
     * value: a later line's value or sentinel writes over it. {@link #unplace} turns it into {@code null}.
     */
    static final Object NULLED = new Object();

    /**
     * Replace every {@link Placed} in the object, and in the objects nested in it, by the value it holds, and
     * remove every {@link #RESERVED} place.
     */
    @SuppressWarnings("unchecked")
    static void unplace(Map<String, Object> obj) {
        Iterator<Map.Entry<String, Object>> it = obj.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<String, Object> m = it.next();
            Object v = m.getValue();
            if (v == RESERVED) it.remove();
            else if (v == NULLED) m.setValue(Json.NULL);
            else if (v instanceof Placed) m.setValue(((Placed) v).v);
            else if (v instanceof Map) unplace((Map<String, Object>) v);
        }
    }

    /**
     * Write the lines of one scope into {@code top} from {@code e}. Returns the scalar a {@code .} field wrote, or
     * null when none did: the caller then writes {@code top}.
     */
    Object encodeScope(Map<String, Object> top, Pack.Scope scope, Entity e) {
        Object itself = null;
        for (int li = 0; li < scope.lines.size(); li++) {
            Pack.Line l = scope.lines.get(li);
            if (li == scope.extIndex) writeContainer(top, scope, e);   // at the position of the extensions line
            String[] path = (String[]) l.loc;
            Part.Group pg = scope.parts.get(l.locator);
            if (pg != null) {
                // the token, where the group's first line stands (ruling 8 of 0.64)
                if (pg.first != l) continue;
                String token = partToken(pg, e, scope);
                if (path.length == 0) {
                    if (token != null) itself = token;
                    continue;
                }
                Map<String, Object> in = parent(top, path);
                String name = path[path.length - 1];
                Object at = in == null ? null : in.get(name);
                if (in != null && token != null && (at == null || at == RESERVED || isEmptyObject(at))) in.put(name, token);
                continue;
            }
            if (path.length == 0) {                      // `.`: the item itself as a scalar
                Pack.Field f = (Pack.Field) l;
                if (itself != null && !(itself instanceof Placed)) {
                    checkRange(f, e, scope.defaultValues);
                    continue;
                }
                Object jv = encodeOne(f, e, scope);
                if (jv != null) itself = jv;
                else if (itself == null && f.writesSentinel() && !f.suppressed(e)) itself = new Placed(f.absent.firstJson());
                continue;
            }
            Map<String, Object> obj = parent(top, path);
            String last = path[path.length - 1];
            if (l instanceof Pack.Group) {
                Pack.Group g = (Pack.Group) l;
                List<Entity> items = e.list(g.list);
                if (items == null) continue;   // an absent list writes nothing
                Object have = obj == null ? null : obj.get(last);
                if (obj == null || (have != null && have != RESERVED && !isEmptyObject(have))) {
                    checkRanges(g, items);   // its lines are reached (ruling 9 of 0.56)
                    continue;
                }
                obj.put(last, encodeItems(g, items));
                continue;
            }
            // A when or const value is written over any field, at the position of the first line naming the locator.
            Pack.When w = scope.fixed.get(l.locator);
            if (w != null) {
                if (obj != null) obj.put(last, Json.whenValue(w));
                checkRange(l, e, scope.defaultValues);
                continue;
            }
            if (l instanceof Pack.When) continue;        // nothing is written for `present`
            Pack.Field f = (Pack.Field) l;
            if (obj == null) {
                checkRange(f, e, scope.defaultValues);
                continue;
            }
            Object have = obj.get(last);
            boolean over = have instanceof Placed;
            if (have != null && have != RESERVED && !isEmptyObject(have) && !over) {
                checkRange(f, e, scope.defaultValues);   // ruling 9 of 0.56
                continue;               // an earlier line on this locator already wrote it
            }
            Object jv = encodeOne(f, e, scope);
            if (jv != null) obj.put(last, jv);
            else if (f.writesSentinel() && !over && !f.suppressed(e)) obj.put(last, new Placed(f.absent.firstJson()));
            else if (have == null) obj.put(last, RESERVED);   // the member's place, should a later line write it
        }
        if (scope.extIndex == scope.lines.size()) writeContainer(top, scope, e);
        placeNulls(top, scope, e);
        return itself instanceof Placed ? ((Placed) itself).v : itself;
    }

    /**
     * {@code null} (engine-spec 0.56): once every line of the scope has written, a member no line wrote a value at is
     * written {@code null} by a line with the option (ruling 1), unless {@code with} suppresses it (ruling 2). Deeper
     * members first: a nested object that holds a {@code null} member is written as an object.
     */
    private static void placeNulls(Map<String, Object> top, Pack.Scope scope, Entity e) {
        List<Pack.Field> nulls = null;
        for (Pack.Line l : scope.lines) {
            if (!(l instanceof Pack.Field) || ((String[]) l.loc).length == 0) continue;
            Pack.Field f = (Pack.Field) l;
            if (!f.out.nul || f.suppressed(e)) continue;
            if (nulls == null) nulls = new ArrayList<>();
            nulls.add(f);
        }
        if (nulls == null) return;
        nulls.sort((a, b) -> Integer.compare(((String[]) b.loc).length, ((String[]) a.loc).length));
        for (Pack.Field f : nulls) {
            String[] path = (String[]) f.loc;
            Map<String, Object> obj = parent(top, path);
            if (obj != null && nothing(obj.get(path[path.length - 1]))) obj.put(path[path.length - 1], NULLED);
        }
    }

    /** True when no line has written a member, or anything in the object there. */
    private static boolean nothing(Object v) {
        if (v == null || v == RESERVED) return true;
        if (!(v instanceof Map)) return false;
        for (Object c : ((Map<?, ?>) v).values()) if (!nothing(c)) return false;
        return true;
    }

    /**
     * Write the entity's entries as an array at the {@code extensions} member (engine-spec 0.62, Encode); none
     * writes nothing. Members in the order key, type, value, unit, source, producer.
     */
    static void writeContainer(Map<String, Object> top, Pack.Scope scope, Entity e) {
        List<Entity> entries = e.list(Ext.LIST);
        if (entries == null || entries.isEmpty()) return;
        String[] path = scope.extLocator.split("\\.", -1);
        Map<String, Object> obj = parent(top, path);
        if (obj == null) return;
        List<Object> arr = new ArrayList<>(entries.size());
        for (Entity en : entries) {
            LinkedHashMap<String, Object> item = new LinkedHashMap<>();
            item.put("key", jsonText(en.get("ext_key")));
            item.put("type", jsonText(en.get("ext_type")));
            Object type = en.get("ext_type");
            Object v = type instanceof String ? en.get(Ext.valueKey((String) type)) : null;
            Object jv;
            try {
                jv = "int".equals(type) && v instanceof Long ? new Json.Num(Transform.INT.encode(v))
                        : "float".equals(type) && v instanceof Double ? encodeValue(Transform.FLOAT, v) : jsonText(v);
            } catch (IllegalArgumentException ex) {
                jv = jsonText(v);   // refused by the check of the entries after every line is written
            }
            item.put("value", jv);
            if (en.get("ext_unit") != null) item.put("unit", jsonText(en.get("ext_unit")));
            item.put("source", jsonText(en.get("ext_source")));
            item.put("producer", jsonText(en.get("ext_producer")));
            arr.add(item);
        }
        obj.put(path[path.length - 1], arr);
    }

    private static String jsonText(Object v) { return v == null ? "" : v.toString(); }

    /** The JSON value one field writes, or null when the entity lacks the key and the scope has no default. */
    Object encodeOne(Pack.Field f, Entity e, Pack.Scope scope) {
        Object v = valueToEncode(f, e, scope);
        if (v == null) return null;
        try {
            if (f.scale != null) return new Json.Num(f.scale.encode(v));
            if (f.codes != null) return f.codes.encodeText(v);   // a string, codenum included (ruling 11 of 0.46)
            return encodeValue(f.transform, v);
        } catch (IllegalArgumentException ex) {
            throw encodeFailure(f, ex);
        }
    }

    /** The array a group writes: one element per item; an item with no members written is {@code {}}. */
    List<Object> encodeItems(Pack.Group g, List<Entity> items) {
        List<Object> arr = new ArrayList<>(items.size());
        for (Entity item : items) {
            LinkedHashMap<String, Object> obj = new LinkedHashMap<>();
            Object itself = encodeScope(obj, g.body, item);
            unplace(obj);
            if (itself != null) {
                arr.add(itself);
            } else {
                prune(obj);
                // a scalar (`.`) item with no value is written null (ruling 11 of 0.7)
                arr.add(obj.isEmpty() && hasItself(g.body) ? Json.NULL : obj);
            }
        }
        return arr;
    }

    static boolean hasItself(Pack.Scope body) {
        for (Pack.Line l : body.lines) if (((String[]) l.loc).length == 0) return true;
        return false;
    }

    /** Remove every nested object that has no members. */
    @SuppressWarnings("unchecked")
    static void prune(Map<String, Object> obj) {
        Iterator<Map.Entry<String, Object>> it = obj.entrySet().iterator();
        while (it.hasNext()) {
            Object v = it.next().getValue();
            if (v instanceof Map) {
                prune((Map<String, Object>) v);
                if (((Map<String, Object>) v).isEmpty()) it.remove();
            }
            // an array is a list: it stays, also when empty, and each of its items was pruned as it was built
        }
    }
}

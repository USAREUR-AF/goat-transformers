package goat.transformers;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * The {@code xml} wire. Locators: {@code @attr}, {@code path/@attr}, {@code path/#text}. Residue is the unmapped
 * attributes of the root element; unmapped child elements are not carried.
 */
final class XmlCodec extends Codec<Xml.Element> {
    /** Root element name to the kinds that have it, in pack order. */
    private final Map<String, List<Pack.Kind>> byRoot = new HashMap<>();

    XmlCodec(Pack pack) {
        super(pack);
        for (Pack.Kind k : pack.kinds) {
            prepare(k.scope);
            if (k.scope.extLocator != null) k.scope.extLoc = Arrays.asList(k.scope.extLocator.split("/", -1));
            k.scope.info = elementPlan(k.scope);
            byRoot.computeIfAbsent(k.root, r -> new ArrayList<>()).add(k);
        }
    }

    private static void prepare(Pack.Scope scope) {
        for (Pack.Line l : scope.lines) {
            if (l.loc != null) continue;                 // a common line, already done for another kind
            l.loc = split(l.locator);
            if (l instanceof Pack.Group) prepare(((Pack.Group) l).body);
        }
    }

    /**
     * The {@code element} lines of a scope (engine-spec 0.18) as the elements to create before each line: each
     * element named by an {@code element} line, and each element on the way to it, is placed at the first line of
     * any kind that addresses it or a path under it (ruling 13). Line index to the paths, shorter paths first; null
     * when the scope has no {@code element} line.
     */
    private static Map<Integer, List<List<String>>> elementPlan(Pack.Scope scope) {
        java.util.LinkedHashSet<List<String>> prefixes = new java.util.LinkedHashSet<>();
        for (Pack.Line l : scope.lines) {
            if (!(l instanceof Pack.Element)) continue;
            List<String> path = ((Loc) l.loc).path;
            for (int n = 1; n <= path.size(); n++) prefixes.add(path.subList(0, n));
        }
        if (prefixes.isEmpty()) return null;
        Map<Integer, List<List<String>>> plan = new HashMap<>();
        for (List<String> p : prefixes) {
            for (int i = 0; i < scope.lines.size(); i++) {
                Pack.Line l = scope.lines.get(i);
                if (l instanceof Pack.When && ((Pack.When) l).present) continue;   // names no position (ruling 19)
                List<String> path = ((Loc) l.loc).path;
                if (path.size() >= p.size() && path.subList(0, p.size()).equals(p)) {
                    plan.computeIfAbsent(i, k -> new ArrayList<>()).add(p);
                    break;
                }
            }
        }
        for (List<List<String>> ps : plan.values()) ps.sort((a, b) -> Integer.compare(a.size(), b.size()));
        return plan;
    }

    @Override
    List<Pack.Kind> candidates(Xml.Element root) {
        List<Pack.Kind> c = byRoot.get(root.name);
        return c == null ? Collections.emptyList() : c;
    }

    /** A split locator: element path under the root plus the attribute name, or text when attr is null. */
    static final class Loc {
        final List<String> path;
        final String attr;
        final boolean text;
        Loc(List<String> path, String attr, boolean text) { this.path = path; this.attr = attr; this.text = text; }
    }

    static Loc split(String locator) {
        String[] parts = locator.split("/", -1);
        String last = parts[parts.length - 1];
        if (last.startsWith("@")) return new Loc(Arrays.asList(parts).subList(0, parts.length - 1), last.substring(1), false);
        if (last.equals("#text")) return new Loc(Arrays.asList(parts).subList(0, parts.length - 1), null, true);
        return new Loc(Arrays.asList(parts), null, false); // bare element path (residue only)
    }

    @Override
    Xml.Element parse(String text) {
        Xml.Element root;
        try {
            root = Xml.parse(text);
        } catch (Xml.ParseException ex) {
            throw malformed(ex.getMessage());
        }
        // In a pack with kinds a root that matches no kind is no-kind (ruling 11 of 0.6): the kinds are picked by root.
        if (!pack.hasKinds && !root.name.equals(pack.root)) {
            throw new GtException(GtException.Code.MISSING_ROOT, pack.format, null,
                    "expected root <" + pack.root + ">, found <" + root.name + ">");
        }
        return root;
    }

    /** The raw wire text at a locator, or null when the attribute or element is absent. */
    private static String raw(Xml.Element root, Loc l) {
        Xml.Element el = find(root, l.path);
        if (el == null) return null;
        // all character data directly inside, kept exactly; none at all is no text (ruling 1m of 0.11)
        if (l.text) return el.text.length() == 0 ? null : el.text.toString();
        return el.attrs.get(l.attr);
    }

    @Override
    boolean holds(Xml.Element root, Pack.When when) {
        Loc loc = (Loc) when.loc;
        // `when .../#text present` holds when the element exists, with or without text (ruling 1m of 0.11)
        if (when.present && loc.text) return find(root, loc.path) != null;
        String raw = raw(root, loc);
        if (raw == null) return false;
        return when.present || when.matchesText(raw);
    }

    @Override
    Entity decodeKind(Xml.Element root, Pack.Kind kind) {
        Entity e = new Entity();
        Failures fails = new Failures(pack.format);
        Set<String> mapped = new HashSet<>();
        decodeScope(root, kind.scope, e, fails, mapped);
        if (kind.scope.extLoc != null) {
            @SuppressWarnings("unchecked")
            Xml.Element c = find(root, (List<String>) kind.scope.extLoc);
            if (c != null) e.extItems = containerItems(c);
        }
        // Residue: unmapped attributes on the root element. Unmapped child elements are not carried.
        for (Map.Entry<String, String> a : root.attrs.entrySet()) {
            String loc = "@" + a.getKey();
            if (!mapped.contains(loc)) e.putResidue(pack.format, loc, a.getValue());
        }
        finishDecode(e, fails);
        return e;
    }

    /** Decode the lines of one scope under {@code el}: the root, or one item element ({@code mapped} is then null). */
    private void decodeScope(Xml.Element el, Pack.Scope scope, Entity e, Failures fails, Set<String> mapped) {
        for (Pack.Line l : scope.lines) {
            if (l instanceof Pack.Element) continue;   // decode ignores an element line (engine-spec 0.18)
            if (l instanceof Pack.Group) {
                // The items: each child named by the last name, under the first element matched by the names before.
                Pack.Group g = (Pack.Group) l;
                List<String> path = ((Loc) l.loc).path;
                Xml.Element holder = find(el, path.subList(0, path.size() - 1));
                if (holder == null) continue;
                String name = path.get(path.size() - 1);
                List<Entity> items = null;
                for (Xml.Element c : holder.children) {
                    if (!c.name.equals(name)) continue;
                    if (items == null) items = new ArrayList<>();
                    takeItems(1);
                    Entity item = new Entity();
                    decodeScope(c, g.body, item, fails, null);
                    items.add(item);
                }
                if (items != null) e.putList(g.list, items);   // no item occurs: the list is absent
                continue;
            }
            if (l instanceof Part.Const) {
                if (mapped != null) mapped.add(l.locator);
                String token = raw(el, (Loc) l.loc);
                if (token != null) checkConst((Part.Const) l, token, e, fails);
                continue;
            }
            if (!(l instanceof Pack.Field)) {
                // `when <locator> present` does not map the member (ruling 27 of 0.5); a value or a const does.
                if (mapped != null && !((Pack.When) l).present) mapped.add(l.locator);
                continue;
            }
            // an extend line does not map its locator for residue (engine-spec 0.62)
            if (mapped != null && ((Pack.Field) l).ext == null) mapped.add(l.locator);
            if (settled((Pack.Field) l, e)) continue;   // an earlier line already gave the key its value
            String raw = raw(el, (Loc) l.loc);
            if (raw == null) continue;
            // the text with references resolved, not trimmed (ruling 14 of 0.9): a sentinel yields no value
            if (((Pack.Field) l).absent != null && ((Pack.Field) l).absent.matches(raw)) continue;
            decodeField((Pack.Field) l, raw, e, fails);
        }
    }

    /**
     * The items of an {@code extensions} container (engine-spec 0.62): one per child element, each the entry or its
     * error. Text that is not whitespace is the error of the item it precedes, or after the last item, of entry 1.
     */
    private List<Object> containerItems(Xml.Element c) {
        List<Object> out = new ArrayList<>();
        int n = c.children.size();
        boolean trailing = c.textAt.contains(n);
        for (int i = 0; i < n; i++) {
            if (i == 0 && trailing) {
                out.add(Ext.invalid(pack.format, "entry 1: text after the last item of the container"));
            } else if (c.textAt.contains(i)) {
                out.add(Ext.invalid(pack.format, "entry " + (i + 1) + ": text in the container before the item"));
            } else {
                out.add(containerItem(c.children.get(i), i + 1));
            }
        }
        if (n == 0 && trailing) out.add(Ext.invalid(pack.format, "entry 1: text in the container"));
        return out;
    }

    private Object containerItem(Xml.Element el, int n) {
        if (!el.name.equals("entry")) return Ext.invalid(pack.format, "entry " + n + ": <" + el.name + "> is not an entry element");
        if (!el.children.isEmpty()) return Ext.invalid(pack.format, "entry " + n + ": the entry holds an element");
        if (el.text.length() > 0) return Ext.invalid(pack.format, "entry " + n + ": the entry holds text");
        return Ext.fromTexts(el.attrs, n, pack.format);
    }

    /** Write the entity's entries into the container (engine-spec 0.62, Encode); none writes nothing. */
    @SuppressWarnings("unchecked")
    private static void writeContainer(Xml.Element root, Pack.Scope scope, Entity e) {
        List<Entity> entries = e.list(Ext.LIST);
        if (entries == null || entries.isEmpty()) return;
        Xml.Element c = ensure(root, (List<String>) scope.extLoc);
        for (Entity en : entries) {
            Xml.Element item = new Xml.Element("entry");
            item.attrs.put("key", text(en.get("ext_key")));
            item.attrs.put("type", text(en.get("ext_type")));
            item.attrs.put("value", Ext.valueText(en));
            if (en.get("ext_unit") != null) item.attrs.put("unit", text(en.get("ext_unit")));
            item.attrs.put("source", text(en.get("ext_source")));
            item.attrs.put("producer", text(en.get("ext_producer")));
            c.children.add(item);
        }
    }

    private static String text(Object v) { return v == null ? "" : v.toString(); }

    private static Xml.Element find(Xml.Element root, List<String> path) {
        Xml.Element cur = root;
        for (String seg : path) {
            cur = cur.child(seg);
            if (cur == null) return null;
        }
        return cur;
    }

    private static Xml.Element ensure(Xml.Element root, List<String> path) {
        Xml.Element cur = root;
        for (String seg : path) cur = cur.ensureChild(seg);
        return cur;
    }

    @Override
    String encodeKind(Entity e, Pack.Kind kind) {
        Xml.Element root = new Xml.Element(kind.root);
        Set<String> written = new HashSet<>();
        encodeScope(root, kind.scope, e, written);
        for (Map.Entry<String, String> r : e.residue(pack.format).entrySet()) {
            if (written.contains(r.getKey())) continue;
            put(root, split(r.getKey()), r.getValue());
            written.add(r.getKey());
        }
        try {
            return Xml.write(root);
        } catch (Xml.Unwritable ex) {
            throw new GtException(GtException.Code.TRANSFORM_ENCODE, pack.format, null, ex.getMessage());
        }
    }

    /** Write the lines of one scope under {@code root}: the document root, or one item element. */
    private void encodeScope(Xml.Element root, Pack.Scope scope, Entity e, Set<String> written) {
        // Locators that hold only a sentinel so far: a later line whose key is present writes over it (ruling 16 of 0.9).
        Set<String> sentinel = new HashSet<>();
        @SuppressWarnings("unchecked")
        Map<Integer, List<List<String>>> plan = scope.info instanceof Map ? (Map<Integer, List<List<String>>>) scope.info : null;
        for (int i = 0; i < scope.lines.size(); i++) {
            Pack.Line l = scope.lines.get(i);
            Loc loc = (Loc) l.loc;
            if (i == scope.extIndex) writeContainer(root, scope, e);   // at the position of the extensions line
            if (plan != null && plan.containsKey(i)) {
                for (List<String> p : plan.get(i)) ensure(root, p);   // written even when nothing inside it is
            }
            if (l instanceof Pack.Element) continue;
            if (l instanceof Pack.Group) {
                // One element per item, at the position of the group line. An empty or absent list writes nothing.
                Pack.Group g = (Pack.Group) l;
                List<Entity> items = e.list(g.list);
                if (items == null || items.isEmpty()) continue;
                Xml.Element holder = ensure(root, loc.path.subList(0, loc.path.size() - 1));
                String name = loc.path.get(loc.path.size() - 1);
                for (Entity item : items) {
                    Xml.Element c = new Xml.Element(name);
                    holder.children.add(c);
                    encodeScope(c, g.body, item, new HashSet<>());
                }
                continue;
            }
            Part.Group pg = scope.parts.get(l.locator);
            if (pg != null) {
                // the token, where the group's first line stands (ruling 8 of 0.64)
                String token = pg.first == l ? partToken(pg, e, scope) : null;
                if (token != null && written.add(l.locator)) put(root, loc, token);
                continue;
            }
            // A when or const value is written over any field, at the position of the first line naming the locator.
            Pack.When w = scope.fixed.get(l.locator);
            if (w != null) {
                checkRange(l, e, scope.defaultValues);   // ruling 9 of 0.56
                if (!written.add(l.locator)) continue;
                Xml.Element el = ensure(root, loc.path);
                if (loc.attr != null) {
                    el.attrs.put(loc.attr, w.text);
                } else {
                    el.text.setLength(0);
                    el.text.append(w.text);
                }
                continue;
            }
            if (l instanceof Pack.When) continue;        // nothing is written for `present`
            boolean over = sentinel.contains(l.locator);
            if (written.contains(l.locator) && !over) {
                checkRange(l, e, scope.defaultValues);   // ruling 9 of 0.56
                continue;               // an earlier line on this locator already wrote it
            }
            Pack.Field f = (Pack.Field) l;
            String s = encodeField(f, e, scope);
            if (s == null) {
                if (!f.writesSentinel() || f.suppressed(e) || written.contains(l.locator)) continue;
                put(root, loc, f.absent.firstText());
                written.add(l.locator);
                sentinel.add(l.locator);
                continue;
            }
            if (over) {
                // replace the sentinel in its place
                Xml.Element el = ensure(root, loc.path);
                if (loc.attr != null) el.attrs.put(loc.attr, s);
                else if (loc.text) {
                    el.text.setLength(0);
                    el.text.append(s);
                }
                sentinel.remove(l.locator);
                continue;
            }
            put(root, loc, s);
            written.add(l.locator);
        }
        if (scope.extIndex == scope.lines.size()) writeContainer(root, scope, e);
        placeAttributes(root, scope);
    }

    /**
     * Order each element's attributes by the first line naming them, whichever line's value was written there:
     * a line that wrote nothing, one suppressed by {@code with} included (ruling 23 of 0.9, ruling 1 of 0.18).
     * Attributes no line names (residue) keep their order after them. A {@code when ... present} names no position.
     */
    private static void placeAttributes(Xml.Element root, Pack.Scope scope) {
        Map<Xml.Element, List<String>> order = null;
        for (Pack.Line l : scope.lines) {
            if (!(l instanceof Pack.Field) && !(l instanceof Part.Const) && !(l instanceof Pack.When && !((Pack.When) l).present)) continue;
            if (l instanceof Pack.Field && ((Pack.Field) l).ext != null) continue;   // an extend line writes nothing (0.62)
            Loc loc = (Loc) l.loc;
            if (loc.attr == null) continue;
            Xml.Element el = find(root, loc.path);
            if (el == null || el.attrs.size() < 2) continue;
            if (order == null) order = new java.util.IdentityHashMap<>();
            List<String> names = order.computeIfAbsent(el, k -> new ArrayList<>());
            if (!names.contains(loc.attr)) names.add(loc.attr);
        }
        if (order == null) return;
        for (Map.Entry<Xml.Element, List<String>> o : order.entrySet()) {
            Xml.Element el = o.getKey();
            java.util.LinkedHashMap<String, String> was = new java.util.LinkedHashMap<>(el.attrs);
            el.attrs.clear();
            for (String n : o.getValue()) if (was.containsKey(n)) el.attrs.put(n, was.remove(n));
            el.attrs.putAll(was);
        }
    }

    private static void put(Xml.Element root, Loc l, String value) {
        Xml.Element el = ensure(root, l.path);
        if (l.attr != null) {
            el.attrs.putIfAbsent(l.attr, value);
        } else if (l.text) {
            el.text.append(value);
        }
        // bare path: ensure() already created the element
    }
}

package goat.transformers;

import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;

/**
 * The {@code cdr} wire (engine-spec 0.61): one value of a final IDL struct in XCDR version 1 or 2, as hex text. A
 * 4-byte encapsulation header, then the members in line order, each aligned from the byte after the header.
 *
 * <p>Decode runs in two passes, so every structural check (header, lengths, counts, DHEADERs, trailing bytes, the
 * item limit) wins over a transform failure (ruling 11) and over {@code no-kind} (ruling 25): the first reads the
 * raw values of the lines, the second turns them into model values.
 */
final class CdrCodec extends Codec<CdrCodec.Msg> {
    CdrCodec(Pack pack) { super(pack); }

    /** The input: its bytes and the byte order the header states. */
    static final class Msg {
        final byte[] b;
        final boolean le;
        Msg(byte[] b, boolean le) { this.b = b; this.le = le; }
    }

    /** A string value as read: its bytes without the final NUL. */
    private static final class Str {
        final byte[] bytes;
        Str(byte[] bytes) { this.bytes = bytes; }
    }

    /** A group as read: the raw values of each element, one array per element, parallel to the body's lines. */
    private static final class Items {
        final List<Object[]> elements;
        Items(List<Object[]> elements) { this.elements = elements; }
    }

    private static final int HEADER = 4;

    @Override
    Msg parse(String text) {
        byte[] b = fromHex(text);
        if (b.length < HEADER) throw malformed("the input has " + b.length + " bytes, fewer than the 4 of the encapsulation header");
        int rep = pack.cdrRepresentation;
        if ((b[0] & 0xff) != (rep >>> 8) || (b[1] & 0xfe) != (rep & 0xfe)) {
            throw malformed(String.format("the representation identifier %02x%02x is not %04x (the low bit aside)", b[0] & 0xff, b[1] & 0xff, rep));
        }
        return new Msg(b, (b[1] & 1) != 0);
    }

    // ---- reading (pass 1) ----

    private final class Reader {
        final byte[] b;
        final boolean le;
        int pos = HEADER;
        Reader(Msg m) { b = m.b; le = m.le; }

        void align(int a) {
            int off = pos - HEADER;
            int pad = (a - off % a) % a;
            if (pad > b.length - pos) throw malformed("the input ends inside the alignment before a value at offset " + off);
            pos += pad;
        }

        /** An unsigned value of {@code size} bytes, in the message's byte order. */
        long read(int size, String what) {
            if (size > b.length - pos) throw malformed("the input ends inside " + what + " at offset " + (pos - HEADER));
            long v = 0;
            for (int i = 0; i < size; i++) {
                int x = b[pos + (le ? size - 1 - i : i)] & 0xff;
                v = (v << 8) | x;
            }
            pos += size;
            return v;
        }

        int left() { return b.length - pos; }
    }

    /** Read the raw values of {@code lines} from {@code from} on into {@code out} (null for a when line). */
    private void readLines(List<Pack.Line> lines, int from, Object[] out, Reader r) {
        for (int i = from; i < lines.size(); i++) {
            Pack.Line l = lines.get(i);
            if (l instanceof Pack.Field) {
                out[i] = readValue((CdrType) l.loc, r);
            } else if (l instanceof Pack.Group) {
                out[i] = readGroup((Pack.Group) l, r);
            } else if (l instanceof Pack.When && ((Pack.When) l).isConst) {
                CdrType t = (CdrType) l.loc;
                r.align(t.align(pack.cdrVersion));
                out[i] = r.read(t.size, "a const " + t.name);
            }
        }
    }

    private Object readValue(CdrType t, Reader r) {
        r.align(t.align(pack.cdrVersion));
        if (t.cls != CdrType.Cls.STRING) return r.read(t.size, "a " + t.name);
        long len = r.read(4, "a string length");
        if (len < 1) throw malformed("a string length of 0 at offset " + (r.pos - HEADER - 4) + ": it counts the final NUL");
        if (len > r.left()) throw malformed("the input ends inside a string of " + len + " bytes at offset " + (r.pos - HEADER));
        int n = (int) len;
        if (r.b[r.pos + n - 1] != 0) throw malformed("a string's last byte is not 0 at offset " + (r.pos - HEADER + n - 1));
        Str s = new Str(Arrays.copyOfRange(r.b, r.pos, r.pos + n - 1));
        r.pos += n;
        return s;
    }

    /** True when a group takes a DHEADER under {@code cdr 2} (ruling 8): its body is not one primitive field. */
    static boolean takesDheader(Pack.Group g) {
        Pack.Line only = null;
        int wireLines = 0;
        for (Pack.Line l : g.body.lines) {
            if (Pack.isCdrWireLine(l)) {
                wireLines++;
                only = l;
            }
        }
        return !(wireLines == 1 && only instanceof Pack.Field && ((CdrType) only.loc).isPrimitive());
    }

    private Items readGroup(Pack.Group g, Reader r) {
        boolean dh = pack.cdrVersion == 2 && takesDheader(g);
        long dheader = 0;
        int start = 0;
        if (dh) {
            r.align(4);
            dheader = r.read(4, "a DHEADER");
            start = r.pos;
        }
        long n;
        if (g.countFixed < 0) {
            r.align(4);
            n = r.read(4, "a sequence count");
        } else {
            n = g.countFixed;
        }
        if (n > r.left()) {
            throw malformed("group " + g.list + " states " + n + " elements, more than the " + r.left() + " bytes left could hold");
        }
        takeItems(n);
        List<Object[]> elements = new ArrayList<>((int) n);
        for (long k = 0; k < n; k++) {
            Object[] vals = new Object[g.body.lines.size()];
            readLines(g.body.lines, 0, vals, r);
            elements.add(vals);
        }
        if (dh && r.pos - start != dheader) {
            throw malformed("the DHEADER of group " + g.list + " states " + dheader + " bytes, the collection takes " + (r.pos - start));
        }
        return new Items(elements);
    }

    /** Step 2 of Reading and writing: at most 3 bytes may remain, each zero. */
    private void checkTail(Reader r) {
        int left = r.left();
        if (left > 3) throw malformed(left + " bytes remain after the last line; at most 3 zero bytes may");
        for (int i = r.pos; i < r.b.length; i++) {
            if (r.b[i] != 0) throw malformed("a byte after the last line is not zero at offset " + (i - HEADER));
        }
    }

    @Override
    Entity decodeMessage(String text) {
        Msg m = parse(text);
        Reader r = new Reader(m);
        List<Pack.Line> common;
        int commonCount;
        Pack.Kind kind;
        Object[] vals;
        if (!pack.hasKinds) {
            kind = pack.kinds.get(0);
            vals = new Object[kind.lines.size()];
            readLines(kind.lines, 0, vals, r);
        } else {
            // the common lines are the first lines of every kind
            commonCount = pack.cdrCommonCount;
            common = pack.kinds.get(0).lines.subList(0, commonCount);
            Object[] commonVals = new Object[commonCount];
            readLines(common, 0, commonVals, r);
            long[] wireValues = commonWireValues(common, commonVals);
            kind = null;
            boolean commonHold = true;
            for (Pack.When w : pack.commonWhens) if (!holds(wireValues, w)) commonHold = false;
            if (commonHold) {
                for (Pack.Kind k : pack.kinds) {
                    boolean all = true;
                    for (Pack.When w : k.whens) if (!holds(wireValues, w)) { all = false; break; }
                    if (all) { kind = k; break; }
                }
            }
            if (kind == null) {
                checkTail(r);   // ruling 25: a structural failure ranks above no-kind
                throw new GtException(GtException.Code.NO_KIND, pack.format, null, "the message matches no kind");
            }
            vals = Arrays.copyOf(commonVals, kind.lines.size());
            readLines(kind.lines, commonCount, vals, r);
        }
        checkTail(r);
        Entity e = new Entity();
        Failures fails = new Failures(pack.format);
        decodeLines(kind.lines, vals, e, fails);
        finishDecode(e, fails);
        if (pack.hasKinds) e.setKind(pack.format, kind.name);
        return e;
    }

    /** The unsigned value of each common wire line, in the order {@code when <n>} counts them; 0 for a group or string. */
    private long[] commonWireValues(List<Pack.Line> common, Object[] vals) {
        long[] out = new long[pack.cdrCommonWire.size()];
        int j = 0;
        for (int i = 0; i < common.size(); i++) {
            if (!Pack.isCdrWireLine(common.get(i))) continue;
            if (vals[i] instanceof Long) out[j] = (Long) vals[i];
            j++;
        }
        return out;
    }

    private static boolean holds(long[] wireValues, Pack.When w) {
        return w.matches(wireValues[(Integer) w.loc]);
    }

    // ---- turning raw values into model values (pass 2) ----

    private void decodeLines(List<Pack.Line> lines, Object[] vals, Entity e, Failures fails) {
        for (int i = 0; i < lines.size(); i++) {
            Pack.Line l = lines.get(i);
            if (l instanceof Pack.Field) {
                Pack.Field f = (Pack.Field) l;
                Object v;
                try {
                    v = modelValue(f, vals[i]);
                } catch (IllegalArgumentException ex) {
                    fails.add(f, ex.getMessage(), e);
                    continue;
                }
                putDecoded(f, v, e, fails);
            } else if (l instanceof Pack.Group) {
                Pack.Group g = (Pack.Group) l;
                Items items = (Items) vals[i];
                List<Entity> list = new ArrayList<>(items.elements.size());
                for (Object[] el : items.elements) {
                    Entity item = new Entity();
                    decodeLines(g.body.lines, el, item, fails);
                    list.add(item);
                }
                if (e.list(g.list) == null) e.putList(g.list, list);
            }
        }
    }

    private static Object modelValue(Pack.Field f, Object raw) {
        CdrType t = (CdrType) f.loc;
        switch (t.cls) {
            case STRING: {
                byte[] b = ((Str) raw).bytes;
                for (int i = 0; i < b.length; i++) {
                    if (b[i] == 0) throw new IllegalArgumentException("the string holds a NUL before its last byte");
                }
                try {
                    return StandardCharsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(b)).toString();
                } catch (CharacterCodingException ex) {
                    throw new IllegalArgumentException("the string's bytes are not UTF-8");
                }
            }
            case FLOAT: {
                long bits = (Long) raw;
                double d = t.size == 4 ? (double) Float.intBitsToFloat((int) bits) : Double.longBitsToDouble(bits);
                return BitsTransform.finite(d);
            }
            case BOOL: {
                long v = (Long) raw;
                if (v > 1) throw new IllegalArgumentException("a bool holds " + v + ", not 0 or 1");
                return v;
            }
            default: {
                long bits = (Long) raw;
                if (t.size == 8 && !t.signed && bits < 0) {
                    throw new IllegalArgumentException("uint64 " + Long.toUnsignedString(bits) + " is above 2^63-1");
                }
                long v = t.valueOf(bits);
                return f.bits != null ? f.bits.decodeInteger(v) : (Object) v;
            }
        }
    }

    // ---- writing ----

    private static final class Writer {
        byte[] b = new byte[64];
        int len;
        final boolean le;
        Writer(boolean le) { this.le = le; }

        void ensure(int n) {
            if (len + n > b.length) {
                long cap = Math.max((long) b.length * 2, (long) len + n);
                if (cap > Integer.MAX_VALUE - 16) throw new GtException(GtException.Code.TRANSFORM_ENCODE, null, null, "the message is too long");
                b = Arrays.copyOf(b, (int) cap);
            }
        }

        void align(int a) {
            int off = len - HEADER;
            int pad = (a - off % a) % a;
            ensure(pad);
            len += pad;   // the buffer is zero there
        }

        void write(long v, int size) {
            ensure(size);
            for (int i = 0; i < size; i++) {
                int shift = 8 * (le ? i : size - 1 - i);
                b[len + i] = (byte) (v >>> shift);
            }
            len += size;
        }

        void put(int at, long v, int size) {
            for (int i = 0; i < size; i++) {
                int shift = 8 * (le ? i : size - 1 - i);
                b[at + i] = (byte) (v >>> shift);
            }
        }

        void bytes(byte[] x) {
            ensure(x.length);
            System.arraycopy(x, 0, b, len, x.length);
            len += x.length;
        }
    }

    @Override
    String encodeKind(Entity e, Pack.Kind kind) {
        int rep = pack.cdrRepresentation;
        Writer w = new Writer((rep & 1) != 0);
        w.ensure(HEADER);
        w.len = HEADER;
        // the values `when <n>` lines write over common wire lines: a common when, then the kind's own (ruling 28)
        Map<Pack.Line, Long> over = new java.util.IdentityHashMap<>();
        for (Pack.When wh : pack.commonWhens) over.put(pack.cdrCommonWire.get((Integer) wh.loc), firstValue(wh));
        for (Pack.When wh : kind.whens) over.put(pack.cdrCommonWire.get((Integer) wh.loc), firstValue(wh));
        writeLines(kind.lines, e, kind.scope.defaultValues, over, w);
        int p = (4 - (w.len - HEADER) % 4) % 4;
        w.ensure(p);
        w.len += p;
        w.b[0] = (byte) (rep >>> 8);
        w.b[1] = (byte) rep;
        w.b[2] = 0;
        w.b[3] = (byte) p;
        return toHex(w.len == w.b.length ? w.b : Arrays.copyOf(w.b, w.len));
    }

    private static long firstValue(Pack.When w) {
        return w.ranges != null ? w.ranges[0] : w.number;
    }

    private void writeLines(List<Pack.Line> lines, Entity e, Map<String, Object> defaults, Map<Pack.Line, Long> over, Writer w) {
        for (Pack.Line l : lines) {
            if (l instanceof Pack.Field) {
                Pack.Field f = (Pack.Field) l;
                CdrType t = (CdrType) f.loc;
                w.align(t.align(pack.cdrVersion));
                Long fixed = over.get(l);
                if (fixed != null) {
                    w.write(fixed, t.size);   // ruling 21: the when value, before any range check
                    continue;
                }
                writeValue(f, t, valueToEncode(f, e, defaults), w);
            } else if (l instanceof Pack.Group) {
                writeGroup((Pack.Group) l, e, w);
            } else if (l instanceof Pack.When && ((Pack.When) l).isConst) {
                Pack.When c = (Pack.When) l;
                CdrType t = (CdrType) c.loc;
                w.align(t.align(pack.cdrVersion));
                Long fixed = over.get(l);
                w.write(fixed != null ? fixed : c.number, t.size);
            }
        }
    }

    private void writeValue(Pack.Field f, CdrType t, Object v, Writer w) {
        if (t.cls == CdrType.Cls.STRING) {
            byte[] b = new byte[0];
            if (v != null) {
                String s;
                try {
                    s = Transform.STRING.encode(v);
                } catch (IllegalArgumentException ex) {
                    throw encodeFailure(f, ex);
                }
                if (s.indexOf('\0') >= 0) throw encodeFailure(f, new IllegalArgumentException("the string holds U+0000"));
                b = s.getBytes(StandardCharsets.UTF_8);
            }
            w.write(b.length + 1L, 4);
            w.bytes(b);
            w.write(0, 1);
            return;
        }
        if (v == null) {
            w.write(0, t.size);   // zero bits of the type's size
            return;
        }
        long bits;
        try {
            bits = encodeBits(f, t, v);
        } catch (IllegalArgumentException ex) {
            throw encodeFailure(f, ex);
        }
        w.write(bits, t.size);
    }

    private static long encodeBits(Pack.Field f, CdrType t, Object v) {
        if (t.cls == CdrType.Cls.FLOAT) {
            double d = Transform.asDouble(v);
            if (!Double.isFinite(d)) throw new IllegalArgumentException("value is not finite");
            if (t.size == 4) return Float.floatToIntBits(BitsTransform.narrow(d)) & 0xFFFFFFFFL;
            return Double.doubleToLongBits(d);
        }
        long n = f.bits != null ? f.bits.encodeInteger(v) : Transform.asLong(v);
        if (n < t.min() || n > t.max()) {
            throw new IllegalArgumentException("value " + n + " is outside the range of " + t.name + " (" + t.min() + " to " + t.max() + ")");
        }
        return n & t.mask();
    }

    private void writeGroup(Pack.Group g, Entity e, Writer w) {
        List<Entity> items = e.list(g.list);
        if (g.countFixed >= 0) {
            int have = items == null ? -1 : items.size();
            if (have != g.countFixed) {
                throw new GtException(GtException.Code.TRANSFORM_ENCODE, pack.format, g.locator, g.list + ": array:" + g.countFixed
                        + " needs " + g.countFixed + " items, the list " + (items == null ? "is absent" : "has " + have));
            }
        }
        if (items == null) items = List.of();
        boolean dh = pack.cdrVersion == 2 && takesDheader(g);
        int at = 0;
        if (dh) {
            w.align(4);
            at = w.len;
            w.write(0, 4);
        }
        if (g.countFixed < 0) {
            w.align(4);
            w.write(items.size(), 4);
        }
        for (Entity item : items) writeLines(g.body.lines, item, g.body.defaultValues, Map.of(), w);
        if (dh) w.put(at, w.len - at - 4, 4);
    }

    // ---- the abstract steps of Codec, unused: decodeMessage reads the whole message itself ----

    @Override
    boolean holds(Msg wire, Pack.When when) {
        throw new IllegalStateException("cdr selects its kind in decodeMessage");
    }

    @Override
    Entity decodeKind(Msg wire, Pack.Kind kind) {
        throw new IllegalStateException("cdr decodes in decodeMessage");
    }
}

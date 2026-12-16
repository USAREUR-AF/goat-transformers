package goat.transformers;

import java.util.Map;

/** One type of a {@code cdr} field or {@code const} line (engine-spec 0.61, Types). */
final class CdrType {
    enum Cls { INT, BOOL, FLOAT, ENUM, STRING }

    final String name;
    final Cls cls;
    /** Bytes of the value; 4 for a string (its length). */
    final int size;
    /** True for the integer types that decode signed ({@code int*}, {@code enum*}). */
    final boolean signed;

    private CdrType(String name, Cls cls, int size, boolean signed) {
        this.name = name;
        this.cls = cls;
        this.size = size;
        this.signed = signed;
    }

    /** The alignment of the value under XCDR version {@code version}: 8-byte values align to 4 under version 2. */
    int align(int version) {
        return version == 2 && size == 8 ? 4 : size;
    }

    /** The default transform's name. */
    String defaultTransform() {
        switch (cls) {
            case BOOL: return "bool";
            case FLOAT: return "float";
            case STRING: return "string";
            default: return "int";
        }
    }

    /** True for the types {@code uscale} and {@code sscale} may read (ruling 23 of 0.61). */
    boolean takesScale() {
        return cls == Cls.INT && !name.equals("char8");
    }

    /** True for the types a {@code when} may name (ruling 3 of 0.61): neither a string nor a float. */
    boolean isWhenTarget() {
        return cls != Cls.STRING && cls != Cls.FLOAT;
    }

    /** True for the types a {@code const} takes (ruling 27 of 0.61): an integer type or {@code bool}. */
    boolean isConstType() {
        return cls == Cls.INT || cls == Cls.ENUM || cls == Cls.BOOL;
    }

    /** True for a type XTypes calls primitive (ruling 8 of 0.61): neither a string nor an enum. */
    boolean isPrimitive() {
        return cls != Cls.STRING && cls != Cls.ENUM;
    }

    /** The largest unsigned value of {@code size} bytes, as a 64-bit pattern. */
    long mask() {
        return size >= 8 ? -1L : (1L << (8 * size)) - 1;
    }

    /** The lowest and highest integer encode accepts (ruling 7 of 0.61). */
    long min() {
        if (cls == Cls.BOOL) return 0;
        if (!signed) return 0;
        return size >= 8 ? Long.MIN_VALUE : -(1L << (8 * size - 1));
    }

    long max() {
        if (cls == Cls.BOOL) return 1;
        if (size >= 8) return Long.MAX_VALUE;   // uint64 takes 0 to 2^63-1
        return signed ? (1L << (8 * size - 1)) - 1 : (1L << (8 * size)) - 1;
    }

    /** The integer an unsigned pattern of {@code size} bytes stands for, signed as the type decodes. */
    long valueOf(long bits) {
        if (!signed || size >= 8) return bits;
        long sign = 1L << (8 * size - 1);
        return (bits & sign) != 0 ? bits - (1L << (8 * size)) : bits;
    }

    private static final Map<String, CdrType> TYPES = Map.ofEntries(
            entry(new CdrType("int8", Cls.INT, 1, true)),
            entry(new CdrType("uint8", Cls.INT, 1, false)),
            entry(new CdrType("char8", Cls.INT, 1, false)),
            entry(new CdrType("octet", Cls.INT, 1, false)),
            entry(new CdrType("bool", Cls.BOOL, 1, false)),
            entry(new CdrType("int16", Cls.INT, 2, true)),
            entry(new CdrType("uint16", Cls.INT, 2, false)),
            entry(new CdrType("int32", Cls.INT, 4, true)),
            entry(new CdrType("uint32", Cls.INT, 4, false)),
            entry(new CdrType("int64", Cls.INT, 8, true)),
            entry(new CdrType("uint64", Cls.INT, 8, false)),
            entry(new CdrType("float32", Cls.FLOAT, 4, true)),
            entry(new CdrType("float64", Cls.FLOAT, 8, true)),
            entry(new CdrType("enum8", Cls.ENUM, 1, true)),
            entry(new CdrType("enum16", Cls.ENUM, 2, true)),
            entry(new CdrType("enum32", Cls.ENUM, 4, true)),
            entry(new CdrType("string", Cls.STRING, 4, false)));

    private static Map.Entry<String, CdrType> entry(CdrType t) { return Map.entry(t.name, t); }

    /** The type named {@code name}, or null. */
    static CdrType byName(String name) { return name == null ? null : TYPES.get(name); }
}

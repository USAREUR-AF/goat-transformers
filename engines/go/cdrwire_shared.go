package goatxf

// The declarations of the cdr wire that the pack loader uses: they are in
// every build, whatever its set of wires (spec/engine-spec.md, Version 0.24;
// 0.61 ruling 30). The codec is in cdrwire.go.

import (
	"encoding/hex"
	"fmt"
	"strconv"
	"strings"
)

// The cdr wire (spec/engine-spec.md, "Version 0.61: the `cdr` wire"): one
// value of a final IDL struct in the OMG CDR encoding, XCDR version 1 or 2,
// after a 4-byte encapsulation header. Each line is a member in declaration
// order, aligned. Input and output are hex text.

// cdrConf is what the `cdr` and `representation` lines of a pack state.
type cdrConf struct {
	version  int     // 1 or 2
	rep      [2]byte // the identifier written on encode
	lines    map[string][]int
	values   map[string]string // the value of the first line of each directive
	afterKnd map[string]int    // the first line of each directive that stands after a kind line
}

// cdrDirective records one `cdr` or `representation` line; its value is
// checked after the file (0.61 rulings 10 and 22).
func (p *Pack) cdrDirective(kw, value string, line, firstKind int) {
	c := &p.cdrc
	if c.lines == nil {
		c.lines, c.values, c.afterKnd = map[string][]int{}, map[string]string{}, map[string]int{}
	}
	if len(c.lines[kw]) == 0 {
		c.values[kw] = value
	}
	c.lines[kw] = append(c.lines[kw], line)
	if firstKind != 0 && c.afterKnd[kw] == 0 {
		c.afterKnd[kw] = line
	}
}

// checkCDRDirectives runs after the file is read: a `cdr` or
// `representation` line on another wire; on cdr a missing or repeated line,
// one after a kind, and the values. It returns the line at fault.
func (p *Pack) checkCDRDirectives() (int, error) {
	c := &p.cdrc
	if p.Wire != WireCDR {
		for _, kw := range []string{"cdr", "representation"} {
			if ls := c.lines[kw]; len(ls) > 0 {
				return ls[0], fmt.Errorf("%s is valid only on wire cdr", kw)
			}
		}
		return 0, nil
	}
	for _, kw := range []string{"cdr", "representation"} {
		ls := c.lines[kw]
		switch {
		case len(ls) == 0:
			return 0, fmt.Errorf("wire cdr requires a %s line", kw)
		case len(ls) > 1:
			return ls[1], fmt.Errorf("%s repeated (first on line %d)", kw, ls[0])
		case c.afterKnd[kw] != 0:
			return c.afterKnd[kw], fmt.Errorf("%s must stand before the first kind line", kw)
		}
	}
	switch c.values["cdr"] {
	case "1":
		c.version = 1
	case "2":
		c.version = 2
	default:
		return c.lines["cdr"][0], fmt.Errorf("cdr is 1 or 2, got %q", c.values["cdr"])
	}
	r := c.values["representation"]
	if len(r) != 4 || !isLowerHex(r) {
		return c.lines["representation"][0], fmt.Errorf("representation is four lowercase hex digits, got %q", r)
	}
	b, _ := hex.DecodeString(r)
	c.rep = [2]byte{b[0], b[1]}
	return 0, nil
}

// cdr type classes.
const (
	cdrInt = iota + 1
	cdrBool
	cdrFloat
	cdrEnum
	cdrString
)

// cdrType is one type of the table of 0.61, "Types".
type cdrType struct {
	name     string
	class    int
	size     int // 4 for a string: its length
	al1, al2 int // the alignment under cdr 1 and cdr 2
	signed   bool
	def      string // the default transform
	scalable bool   // uscale and sscale are valid (ruling 23)
	char     bool   // char8: an integer type that takes no scale
}

var cdrTypes = map[string]*cdrType{}

func init() {
	add := func(t cdrType) { tt := t; cdrTypes[t.name] = &tt }
	add(cdrType{name: "int8", class: cdrInt, size: 1, al1: 1, al2: 1, signed: true, def: "int", scalable: true})
	add(cdrType{name: "uint8", class: cdrInt, size: 1, al1: 1, al2: 1, def: "int", scalable: true})
	add(cdrType{name: "octet", class: cdrInt, size: 1, al1: 1, al2: 1, def: "int", scalable: true})
	add(cdrType{name: "char8", class: cdrInt, size: 1, al1: 1, al2: 1, def: "int", char: true})
	add(cdrType{name: "bool", class: cdrBool, size: 1, al1: 1, al2: 1, def: "bool"})
	add(cdrType{name: "int16", class: cdrInt, size: 2, al1: 2, al2: 2, signed: true, def: "int", scalable: true})
	add(cdrType{name: "uint16", class: cdrInt, size: 2, al1: 2, al2: 2, def: "int", scalable: true})
	add(cdrType{name: "int32", class: cdrInt, size: 4, al1: 4, al2: 4, signed: true, def: "int", scalable: true})
	add(cdrType{name: "uint32", class: cdrInt, size: 4, al1: 4, al2: 4, def: "int", scalable: true})
	add(cdrType{name: "int64", class: cdrInt, size: 8, al1: 8, al2: 4, signed: true, def: "int", scalable: true})
	add(cdrType{name: "uint64", class: cdrInt, size: 8, al1: 8, al2: 4, def: "int", scalable: true})
	add(cdrType{name: "float32", class: cdrFloat, size: 4, al1: 4, al2: 4, def: "float"})
	add(cdrType{name: "float64", class: cdrFloat, size: 8, al1: 8, al2: 4, def: "float"})
	add(cdrType{name: "enum8", class: cdrEnum, size: 1, al1: 1, al2: 1, signed: true, def: "int"})
	add(cdrType{name: "enum16", class: cdrEnum, size: 2, al1: 2, al2: 2, signed: true, def: "int"})
	add(cdrType{name: "enum32", class: cdrEnum, size: 4, al1: 4, al2: 4, signed: true, def: "int"})
	add(cdrType{name: "string", class: cdrString, size: 4, al1: 4, al2: 4, def: "string"})
}

// cdrOptionNames are the field option names; as the third token of a field
// line such a name begins the options (rulings 26 and 32). `wrap` is not one:
// it follows the two numbers of `range`, so as the third token it is read as
// a transform name, unknown-transform as the line is read (ruling 32).
var cdrOptionNames = map[string]bool{"via": true, "with": true, "absent": true, "optional": true, "swap": true, "trim": true, "stop": true,
	"range": true, "null": true, "implicit": true, "unlisted": true}

// checkCDRFieldLine reads what follows the type on a field line of a cdr
// pack: an optional transform, then the options. As on tlv and cbor, only an
// unknown transform name is a line check (unknown-transform); a known
// transform and its parameters (parameters that do not parse, a parameter on
// the type's default, a <places> argument) are checked after the file, with
// whether the transform is valid on the type (0.61 rulings 4, 29 and 33). The
// options must parse as the line is read; which of them cdr allows is checked
// after the file (rulings 13 and 31).
func checkCDRFieldLine(f *Field, rest []string) (ErrorKind, error) {
	opts := rest
	if len(rest) > 0 && !cdrOptionNames[rest[0]] {
		f.Transform, opts = rest[0], rest[1:]
		base, _, _ := strings.Cut(f.Transform, ":")
		if kind, err := checkTransformName(f.Transform); err != nil && kind == ErrUnknownTransform && !noParamTransforms[base] {
			return kind, err
		}
	}
	if err := parseFieldOptions(f, opts); err != nil {
		return ErrBadDirective, err
	}
	return "", nil
}

// cdrWireLine reports whether a line takes bytes on the wire: a field, a
// const or a group, and counts for `when <n>` (rulings 3 and 12).
func cdrWireLine(ln line) bool {
	return ln.f != nil || ln.g != nil || (ln.w != nil && ln.w.Const)
}

// resolveCDR reads the types, transforms, whens, consts and groups of a cdr
// pack and runs the checks of 0.61 that need the whole file. Every failure is
// bad-directive.
func (p *Pack) resolveCDR(whens []*When, perr perrFunc) error {
	for _, f := range p.Fields {
		t := cdrTypes[f.Locator]
		if t == nil {
			return perr(ErrBadDirective, f.Line, f.Locator, "unknown cdr type %q", f.Locator)
		}
		f.cdr = t
		// Only via and with are field options on cdr (rulings 13 and 31):
		// range (with or without wrap), null and implicit (0.56) and
		// unlisted (0.64) are refused too. null and implicit are refused by
		// checkOutputOptions, and unlisted off a part line by
		// checkPartLines, before this runs; the list holds them all.
		for _, o := range []struct {
			set  bool
			name string
		}{{f.Absent != nil, "absent"}, {f.Optional, "optional"}, {f.Swap, "swap"}, {f.Trim, "trim"}, {f.StopLine, "stop"}, {f.Range != nil, "range"},
			{f.Null, "null"}, {f.Implicit, "implicit"}, {f.Unlisted, "unlisted"}} {
			if o.set {
				return perr(ErrBadDirective, f.Line, f.Locator, "field option `%s` is not valid on wire cdr", o.name)
			}
		}
		name := f.Transform
		base, _, hasParam := strings.Cut(name, ":")
		switch {
		case name == "" || name == t.def:
			f.Transform = t.def
		case base == "uscale" || base == "sscale":
			if !t.scalable {
				return perr(ErrBadDirective, f.Line, f.Locator, "%s is valid only on an integer type from int8 to uint64 or octet, not %s", base, t.name)
			}
			if err := checkUnsignedFraction(name); err != nil {
				return perr(ErrBadDirective, f.Line, f.Locator, "%v", err)
			}
			// <places> (0.55) is an argument of the scales of bits only
			// (0.55, Load errors); on cdr it is refused with the other
			// transform checks after the file (rulings 4, 31 and 33). The
			// factor and offset are read here too, not as the line is read
			// (ruling 33).
			if scaleHasPlaces(name) {
				return perr(ErrBadDirective, f.Line, f.Locator, "%s takes no <places> argument on wire cdr, got %q", base, name)
			}
			sc, err := parseScale(name)
			if err != nil {
				return perr(ErrBadDirective, f.Line, f.Locator, "%v", err)
			}
			f.cdrSc = sc
		case base == t.def && hasParam:
			return perr(ErrBadDirective, f.Line, f.Locator, "the default transform %s of type %s takes no parameter, got %q", t.def, t.name, name)
		default:
			return perr(ErrBadDirective, f.Line, f.Locator, "transform %q is not valid on cdr type %s (its default %s, or uscale or sscale on an integer type)", name, t.name, t.def)
		}
		f.yields, _ = transformYields(f.Transform)
		if f.Via != "" {
			f.table = p.tables[f.Via]
			if f.table == nil {
				return perr(ErrBadDirective, f.Line, f.Locator, "`via %s` names a table with no map line", f.Via)
			}
		}
	}
	// The wire lines of the common scope, in file order, for `when <n>`.
	var common []line
	for _, ln := range p.common {
		if cdrWireLine(ln) {
			common = append(common, ln)
		}
	}
	for _, w := range whens {
		if w.Const {
			t := cdrTypes[w.Locator]
			if t == nil {
				return perr(ErrBadDirective, w.Line, w.Locator, "unknown cdr type %q", w.Locator)
			}
			if t.class == cdrString || t.class == cdrFloat {
				return perr(ErrBadDirective, w.Line, w.Locator, "const takes an integer type or bool, not %s", t.name)
			}
			v, err := strconv.ParseUint(w.Value, 10, 64)
			if err != nil || !isDigits(w.Value) {
				return perr(ErrBadDirective, w.Line, w.Locator, "a const value is an unsigned decimal integer, got %q", w.Value)
			}
			if t.class == cdrBool && v > 1 {
				return perr(ErrBadDirective, w.Line, w.Locator, "a const bool is 0 or 1, got %d", v)
			}
			if t.size < 8 && v>>uint(8*t.size) != 0 {
				return perr(ErrBadDirective, w.Line, w.Locator, "const value %d does not fit %s", v, t.name)
			}
			w.cdrT, w.num = t, v
			continue
		}
		if !isDigits(w.Locator) {
			return perr(ErrBadDirective, w.Line, w.Locator, "a cdr when names a common line by its position <n>, got %q", w.Locator)
		}
		n, err := strconv.Atoi(w.Locator)
		if err != nil || n < 1 || n > len(common) {
			return perr(ErrBadDirective, w.Line, w.Locator, "when %s: the common scope has %d field, const and group line(s)", w.Locator, len(common))
		}
		ln := common[n-1]
		var t *cdrType
		switch {
		case ln.g != nil:
			return perr(ErrBadDirective, w.Line, w.Locator, "when %s names the group on line %d", w.Locator, ln.g.Line)
		case ln.f != nil:
			t = ln.f.cdr
		default:
			t = ln.w.cdrT
		}
		if t.class == cdrString || t.class == cdrFloat {
			return perr(ErrBadDirective, w.Line, w.Locator, "when %s names a %s line", w.Locator, t.name)
		}
		rs, err := parseNumList(w.Value, 8*t.size)
		if err != nil {
			return perr(ErrBadDirective, w.Line, w.Locator, "%v", err)
		}
		w.ranges, w.num, w.cdrT, w.cdrAt = rs, rs[0].lo, t, n-1
	}
	for _, g := range p.Groups {
		if g.hasItem || g.hasCount {
			return perr(ErrBadDirective, g.Line, g.Locator, "a cdr group takes seq or array:<n> only")
		}
		switch {
		case g.Locator == "seq":
		case strings.HasPrefix(g.Locator, "array:"):
			s := g.Locator[len("array:"):]
			n, err := strconv.Atoi(s)
			if !isDigits(s) || err != nil || n < 1 || n > 1<<31 {
				return perr(ErrBadDirective, g.Line, g.Locator, "array takes a count of 1 or more, got %q", s)
			}
			g.cdrN = n
		default:
			return perr(ErrBadDirective, g.Line, g.Locator, "a cdr group is seq or array:<n>, got %q", g.Locator)
		}
		var wl []line
		for _, ln := range g.lines {
			if cdrWireLine(ln) {
				wl = append(wl, ln)
			}
		}
		if len(wl) == 0 {
			return perr(ErrBadDirective, g.Line, g.Locator, "group %s has no field, const or group line", g.List)
		}
		g.cdrPrim = len(wl) == 1 && wl[0].f != nil && wl[0].f.cdr.class != cdrString && wl[0].f.cdr.class != cdrEnum
	}
	return nil
}

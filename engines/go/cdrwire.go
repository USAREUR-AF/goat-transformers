//go:build !goat_wires || goat_wire_cdr

package goatxf

import (
	"encoding/hex"
	"fmt"
	"math"
	"strings"
	"unicode/utf8"
)

// The codec of the cdr wire (spec/engine-spec.md, "Version 0.61: the `cdr`
// wire"); the pack loader's part is in cdrwire_shared.go. It is in a build
// without the tag goat_wires, or with the tag goat_wire_cdr (0.61 ruling 30).

// rangeOf is the range a value of the type takes on encode (ruling 7):
// uint64 takes 0 to 2^63-1, bool 0 and 1.
func (t *cdrType) rangeOf() (int64, int64) {
	switch {
	case t.class == cdrBool:
		return 0, 1
	case t.size == 8 && t.signed:
		return math.MinInt64, math.MaxInt64
	case t.size == 8:
		return 0, math.MaxInt64
	case t.signed:
		half := int64(1) << uint(8*t.size-1)
		return -half, half - 1
	}
	return 0, int64(1)<<uint(8*t.size) - 1
}

func (t *cdrType) align(version int) int {
	if version == 2 {
		return t.al2
	}
	return t.al1
}

// --- decode ---

type cdrReader struct {
	p   *Pack
	d   *decodeState
	b   []byte // the body: offsets count from the byte after the header
	pos int
	le  bool
	ver int
}

func (r *cdrReader) malformed(format string, a ...any) error {
	return &Error{Kind: ErrMalformedWire, Format: r.p.Format, Detail: fmt.Sprintf(format, a...)}
}

// take aligns to a, then takes n bytes.
func (r *cdrReader) take(a, n int, what string) ([]byte, error) {
	at := r.pos
	if pad := (a - at%a) % a; pad > 0 {
		at += pad
	}
	if at > len(r.b) || n > len(r.b)-at {
		return nil, r.malformed("the input ends inside %s at offset %d (%d byte(s) after the header)", what, at, len(r.b))
	}
	r.pos = at + n
	return r.b[at : at+n], nil
}

func (r *cdrReader) uint(b []byte) uint64 {
	var v uint64
	if r.le {
		for i := len(b) - 1; i >= 0; i-- {
			v = v<<8 | uint64(b[i])
		}
		return v
	}
	for _, c := range b {
		v = v<<8 | uint64(c)
	}
	return v
}

func (r *cdrReader) u32(what string) (uint64, error) {
	b, err := r.take(4, 4, what)
	if err != nil {
		return 0, err
	}
	return r.uint(b), nil
}

func decodeCDR(d *decodeState, in []byte) error {
	p := d.pack
	data, err := parseHexInput(p.Format, in)
	if err != nil {
		return err
	}
	if len(data) < 4 {
		return &Error{Kind: ErrMalformedWire, Format: p.Format, Detail: fmt.Sprintf("the input has %d byte(s), fewer than the 4 of the header", len(data))}
	}
	rep := p.cdrc.rep
	if data[0] != rep[0] || data[1]&^1 != rep[1]&^1 {
		return &Error{Kind: ErrMalformedWire, Format: p.Format, Detail: fmt.Sprintf("the identifier %02x%02x is not that of representation %02x%02x (the byte-order bit aside)", data[0], data[1], rep[0], rep[1])}
	}
	r := &cdrReader{p: p, d: d, b: data[4:], le: data[1]&1 == 1, ver: p.cdrc.version}
	raws := map[int]uint64{}
	if err := r.lines(p.common, raws); err != nil {
		return err
	}
	lay, err := d.choose(func(w *When) bool {
		u, ok := raws[w.cdrAt]
		return ok && w.matchNum(u)
	})
	if err != nil {
		// With no kind no kind line is read: the bytes left after the
		// common lines are checked first, a structural failure ranking
		// above no-kind (ruling 25).
		if terr := r.trailing(); terr != nil {
			return terr
		}
		return err
	}
	if lay.kind != nil {
		if err := r.lines(lay.kind.lines, nil); err != nil {
			return err
		}
	}
	return r.trailing()
}

// trailing checks what remains after the last line: at most 3 bytes, each
// zero (step 2).
func (r *cdrReader) trailing() error {
	rest := r.b[r.pos:]
	if len(rest) > 3 {
		return r.malformed("%d byte(s) remain after the last line, more than 3", len(rest))
	}
	for _, c := range rest {
		if c != 0 {
			return r.malformed("a byte after the last line is %02x, not zero", c)
		}
	}
	return nil
}

// lines reads the lines of one scope in order. raws, when not nil, receives
// the unsigned value of each field and const line by its position among the
// scope's wire lines.
func (r *cdrReader) lines(lines []line, raws map[int]uint64) error {
	at := -1
	for _, ln := range lines {
		if !cdrWireLine(ln) {
			continue
		}
		at++
		switch {
		case ln.g != nil:
			if err := r.group(ln.g); err != nil {
				return err
			}
		case ln.f != nil:
			u, err := r.field(ln.f)
			if err != nil {
				return err
			}
			if raws != nil {
				raws[at] = u
			}
		default:
			t := ln.w.cdrT
			b, err := r.take(t.align(r.ver), t.size, "a const "+t.name)
			if err != nil {
				return err
			}
			if raws != nil {
				raws[at] = r.uint(b)
			}
		}
	}
	return nil
}

// field reads one field line and stores its value; it returns the line's
// unsigned value (0 for a string). A value that does not decode is recorded
// as transform-decode and the read goes on.
func (r *cdrReader) field(f *Field) (uint64, error) {
	t, d := f.cdr, r.d
	if t.class == cdrString {
		n, err := r.u32("the length of a string")
		if err != nil {
			return 0, err
		}
		if n < 1 {
			return 0, r.malformed("field %s: a string length of 0", f.Key)
		}
		if n > uint64(len(r.b)-r.pos) {
			return 0, r.malformed("field %s: a string of %d byte(s) with %d left", f.Key, n, len(r.b)-r.pos)
		}
		b, _ := r.take(1, int(n), "a string")
		if b[len(b)-1] != 0 {
			return 0, r.malformed("field %s: the string does not end with a zero byte", f.Key)
		}
		s := b[:len(b)-1]
		switch {
		case strings.IndexByte(string(s), 0) >= 0:
			d.fail(f, "the string holds a zero byte before its last")
		case !utf8.Valid(s):
			d.fail(f, "the string is not UTF-8")
		default:
			d.store(f, Value{Kind: KindString, S: string(s)})
		}
		return 0, nil
	}
	b, err := r.take(t.align(r.ver), t.size, "a "+t.name)
	if err != nil {
		return 0, err
	}
	u := r.uint(b)
	v, derr := cdrDecodeValue(f, u)
	if derr != nil {
		d.fail(f, derr.Error())
	} else {
		d.store(f, v)
	}
	return u, nil
}

// cdrDecodeValue turns the unsigned value of a field of a fixed size into its
// model value.
func cdrDecodeValue(f *Field, u uint64) (Value, error) {
	t := f.cdr
	switch t.class {
	case cdrBool:
		if u > 1 {
			return Value{}, fmt.Errorf("a bool is 0 or 1, got %d", u)
		}
		return Value{Kind: KindInt, I: int64(u)}, nil
	case cdrFloat:
		if t.size == 4 {
			return finiteFloat(float64(math.Float32frombits(uint32(u))))
		}
		return finiteFloat(math.Float64frombits(u))
	}
	var i int64
	switch {
	case t.signed:
		i = signExtend(u, 8*t.size)
	case u > math.MaxInt64:
		return Value{}, fmt.Errorf("uint64 %d is above 2^63-1", u)
	default:
		i = int64(u)
	}
	if f.cdrSc != nil {
		return Value{Kind: KindFloat, F: f.cdrSc.up(float64(i))}, nil
	}
	return Value{Kind: KindInt, I: i}, nil
}

// group reads one group: under cdr 2 a DHEADER when the body is not
// primitive, the count of a seq, then the elements.
func (r *cdrReader) group(g *Group) error {
	d := r.d
	dh, start, hasDH := uint64(0), 0, r.ver == 2 && !g.cdrPrim
	if hasDH {
		v, err := r.u32("the DHEADER of list " + g.List)
		if err != nil {
			return err
		}
		dh, start = v, r.pos
	}
	count := uint64(g.cdrN)
	if g.cdrN == 0 {
		v, err := r.u32("the count of list " + g.List)
		if err != nil {
			return err
		}
		count = v
	}
	// One byte per element at least, before any memory is taken (step 4).
	if left := uint64(len(r.b) - r.pos); count > left {
		return r.malformed("list %s: %d element(s) with %d byte(s) left", g.List, count, left)
	}
	if err := d.room(g.List, count); err != nil {
		return err
	}
	d.replacing(g.List)
	items := make([]*Item, 0, count)
	for i := uint64(0); i < count; i++ {
		it, err := d.item(func() error { return r.lines(g.lines, nil) })
		if err != nil {
			return err
		}
		items = append(items, it)
	}
	if hasDH && uint64(r.pos-start) != dh {
		return r.malformed("list %s: the DHEADER states %d byte(s), the collection takes %d", g.List, dh, r.pos-start)
	}
	d.rec.SetList(g.List, items)
	return nil
}

// --- encode ---

type cdrWriter struct {
	p   *Pack
	b   []byte
	le  bool
	ver int
}

func (w *cdrWriter) align(a int) {
	for len(w.b)%a != 0 {
		w.b = append(w.b, 0)
	}
}

func (w *cdrWriter) put(a, n int, v uint64) {
	w.align(a)
	at := len(w.b)
	w.b = append(w.b, make([]byte, n)...)
	w.set(at, n, v)
}

func (w *cdrWriter) set(at, n int, v uint64) {
	for i := 0; i < n; i++ {
		k := n - 1 - i
		if w.le {
			k = i
		}
		w.b[at+k] = byte(v >> (8 * uint(i)))
	}
}

func (w *cdrWriter) fail(loc, format string, a ...any) error {
	return &Error{Kind: ErrTransformEncode, Format: w.p.Format, Locator: loc, Detail: fmt.Sprintf(format, a...)}
}

// encodeCDR writes one message; the entity is not read, only the item rec
// that holds its keys and lists.
func encodeCDR(p *Pack, lay *layout, _ *Entity, rec *Item) ([]byte, error) {
	c := &p.cdrc
	w := &cdrWriter{p: p, le: c.rep[1]&1 == 1, ver: c.version}
	// The values `when` lines write over common lines: a common when, then
	// the kind's, which wins (rulings 3, 21 and 28).
	forced := map[int]uint64{}
	for _, wh := range p.commonWhens {
		forced[wh.cdrAt] = wh.num
	}
	if lay.kind != nil {
		for _, wh := range lay.kind.whens {
			forced[wh.cdrAt] = wh.num
		}
	}
	if err := w.lines(p.common, lay, rec, forced); err != nil {
		return nil, err
	}
	if lay.kind != nil {
		if err := w.lines(lay.kind.lines, lay, rec, nil); err != nil {
			return nil, err
		}
	}
	pad := (4 - len(w.b)%4) % 4
	w.b = append(w.b, make([]byte, pad)...)
	out := make([]byte, 0, 4+len(w.b))
	out = append(out, c.rep[0], c.rep[1], 0, byte(pad))
	out = append(out, w.b...)
	return []byte(hex.EncodeToString(out)), nil
}

// lines writes the lines of one scope: lay gives the defaults in scope and
// rec the values; forced, when not nil, holds the values `when` lines write
// over the scope's wire lines by position.
func (w *cdrWriter) lines(lines []line, lay *layout, rec *Item, forced map[int]uint64) error {
	at := -1
	for _, ln := range lines {
		if !cdrWireLine(ln) {
			continue
		}
		at++
		switch {
		case ln.g != nil:
			if err := w.group(ln.g, rec); err != nil {
				return err
			}
		case ln.f != nil:
			f, t := ln.f, ln.f.cdr
			if u, ok := forced[at]; ok && forced != nil {
				w.put(t.align(w.ver), t.size, u)
				continue
			}
			if err := w.field(f, lay, rec); err != nil {
				return err
			}
		default:
			t := ln.w.cdrT
			u := ln.w.num
			if v, ok := forced[at]; ok && forced != nil {
				u = v
			}
			w.put(t.align(w.ver), t.size, u)
		}
	}
	return nil
}

// field writes one field line: its value, the default in scope, or zero
// bits of its type (the empty string) when neither applies.
func (w *cdrWriter) field(f *Field, lay *layout, rec *Item) error {
	p, t := w.p, f.cdr
	v, ok, err := fieldValue(p, lay, f, rec)
	if err != nil {
		return err
	}
	if t.class == cdrString {
		s := ""
		if ok {
			if s, err = encString(v); err != nil {
				return encodeErr(p, f, err)
			}
			if strings.IndexByte(s, 0) >= 0 {
				return encodeErr(p, f, fmt.Errorf("the string holds U+0000"))
			}
		}
		w.put(4, 4, uint64(len(s)+1))
		w.b = append(w.b, s...)
		w.b = append(w.b, 0)
		return nil
	}
	if !ok {
		w.put(t.align(w.ver), t.size, 0)
		return nil
	}
	u, err := cdrEncodeValue(f, v)
	if err != nil {
		return encodeErr(p, f, err)
	}
	w.put(t.align(w.ver), t.size, u)
	return nil
}

// cdrEncodeValue turns a model value into the unsigned value of a field of a
// fixed size, checked against the type's range (ruling 7).
func cdrEncodeValue(f *Field, v Value) (uint64, error) {
	t := f.cdr
	if t.class == cdrFloat {
		x, err := valueToFloat(v)
		if err != nil {
			return 0, err
		}
		if t.size == 4 {
			s, err := narrowToSingle(x)
			if err != nil {
				return 0, err
			}
			return uint64(math.Float32bits(s)), nil
		}
		if math.IsNaN(x) || math.IsInf(x, 0) {
			return 0, fmt.Errorf("non-finite float %v", x)
		}
		return math.Float64bits(x), nil
	}
	lo, hi := t.rangeOf()
	var i int64
	if f.cdrSc != nil {
		x, err := valueToFloat(v)
		if err != nil {
			return 0, err
		}
		q := f.cdrSc.down(x)
		if math.IsNaN(q) || math.IsInf(q, 0) {
			return 0, fmt.Errorf("value %v does not scale to a finite number", x)
		}
		r := math.Round(q)
		if r < float64(lo) || r >= 9.223372036854775808e18 || r > float64(hi) {
			return 0, fmt.Errorf("value %v scales to %v, outside the range of %s", x, r, t.name)
		}
		i = int64(r)
	} else {
		var err error
		if i, err = valueToInt(v); err != nil {
			return 0, err
		}
	}
	if i < lo || i > hi {
		return 0, fmt.Errorf("value %d is outside the range of %s (%d to %d)", i, t.name, lo, hi)
	}
	if t.size == 8 {
		return uint64(i), nil
	}
	return uint64(i) & (uint64(1)<<uint(8*t.size) - 1), nil
}

// group writes one group: under cdr 2 a DHEADER when the body is not
// primitive, the count of a seq, then the elements.
func (w *cdrWriter) group(g *Group, rec *Item) error {
	items, has := rec.Lists[g.List]
	if g.cdrN > 0 && (!has || len(items) != g.cdrN) {
		n := len(items)
		if !has {
			return w.fail(g.Locator, "list %s is absent; array:%d takes %d element(s)", g.List, g.cdrN, g.cdrN)
		}
		return w.fail(g.Locator, "list %s has %d element(s); array:%d takes %d", g.List, n, g.cdrN, g.cdrN)
	}
	dhAt, start := -1, 0
	if w.ver == 2 && !g.cdrPrim {
		w.put(4, 4, 0)
		dhAt, start = len(w.b)-4, len(w.b)
	}
	if g.cdrN == 0 {
		if uint64(len(items)) > math.MaxUint32 {
			return w.fail(g.Locator, "list %s: %d element(s) do not fit a uint32 count", g.List, len(items))
		}
		w.put(4, 4, uint64(len(items)))
	}
	for _, it := range items {
		if err := w.lines(g.lines, g.body, it, nil); err != nil {
			return err
		}
	}
	if dhAt >= 0 {
		n := len(w.b) - start
		if uint64(n) > math.MaxUint32 {
			return w.fail(g.Locator, "list %s: %d byte(s) do not fit a DHEADER", g.List, n)
		}
		w.set(dhAt, 4, uint64(n))
	}
	return nil
}

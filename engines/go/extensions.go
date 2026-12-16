package goatxf

// Extension entries (spec/engine-spec.md, "Version 0.62: extension
// entries"): the list `extensions` of core, written from a pack's own fields
// by `extend` lines and carried whole by an `extensions` line on xml and
// json.

import (
	"fmt"
	"math"
	"strconv"
	"unicode/utf8"
)

// ExtList is the list of core that holds the entries.
const ExtList = "extensions"

// The bounds of an entry (0.62, Model additions).
const (
	maxExtEntries  = 16
	maxExtKey      = 48
	maxExtUnit     = 32
	maxExtSource   = 128
	maxExtProducer = 64
	maxExtText     = 256
)

// extKeys are the keys of an entry, in the order of Model additions, with
// their declared types.
var extKeys = []struct {
	name string
	kind Kind
}{
	{"ext_key", KindString}, {"ext_type", KindString}, {"ext_text", KindString}, {"ext_int", KindInt},
	{"ext_float", KindFloat}, {"ext_unit", KindString}, {"ext_source", KindString}, {"ext_producer", KindString},
}

// extValueKey is the value key each type word names.
var extValueKey = map[string]string{"text": "ext_text", "int": "ext_int", "float": "ext_float"}

// extTypeKind is the model type each type word holds.
var extTypeKind = map[string]Kind{"text": KindString, "int": KindInt, "float": KindFloat}

// extDefaultTransform is the transform of an `extend` line that names none.
var extDefaultTransform = map[string]string{"text": "string", "int": "int", "float": "float"}

// isExtName reports whether a key of core is the list or one of the eight
// keys of an entry: no line but `extend` and `extensions` names one.
func isExtName(name string) bool {
	if name == ExtList {
		return true
	}
	for _, k := range extKeys {
		if k.name == name {
			return true
		}
	}
	return false
}

// isExtModelKey reports whether a model key as a pack or a context writes it
// names an entry key of core.
func isExtModelKey(key string) bool {
	mod, name := splitModelKey(key)
	return mod == CoreModule && name != ExtList && isExtName(name)
}

// validExtKey reports whether s follows the rules of ext_key:
// [a-z][a-z0-9_]*, at most 48 bytes.
func validExtKey(s string) bool {
	if s == "" || len(s) > maxExtKey || s[0] < 'a' || s[0] > 'z' {
		return false
	}
	for i := 1; i < len(s); i++ {
		c := s[i]
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '_') {
			return false
		}
	}
	return true
}

// Extend is one `extend` line: its field reads the locator, and decode makes
// an entry of the value.
type Extend struct {
	Key     string
	Type    string // text, int or float
	Unit    string
	HasUnit bool
	kind    *KindDef // the kind the line stands in, nil among the common lines
}

// ExtContainer is one `extensions` line: the container of entries at Locator.
type ExtContainer struct {
	Locator string
	Line    int
	kind    *KindDef
	path    []string
}

// parseExtend reads `extend <ext_key> <locator> <text|int|float> [unit <u>]
// [<transform>]` with its line checks in the order of ruling 5b of 0.11: the
// argument count, the transform, the locator form, the key and type words.
func (p *Pack) parseExtend(args []string, n int, cur *KindDef, gate *Gate) (*Field, ErrorKind, error) {
	key, loc, typ := args[0], args[1], args[2]
	x := &Extend{Key: key, Type: typ, kind: cur}
	rest := args[3:]
	if len(rest) > 0 && rest[0] == "unit" {
		if len(rest) < 2 {
			return nil, ErrBadDirective, fmt.Errorf("extend %s: unit has no argument", key)
		}
		x.Unit, x.HasUnit = rest[1], true
		rest = rest[2:]
	}
	if len(rest) > 1 {
		return nil, ErrBadDirective, fmt.Errorf("extend takes <ext_key> <locator> <type> [unit <u>] [<transform>], got %d argument(s)", len(args))
	}
	tf := extDefaultTransform[typ]
	if len(rest) == 1 {
		tf = rest[0]
	}
	f := &Field{Key: key, Locator: loc, Transform: tf, Line: n, gate: gate, ext: x}
	if tf != "" {
		if kind, err := p.checkFieldLine(f, nil, false); err != nil {
			return nil, kind, err
		}
	} else if _, _, kind, err := p.checkLocatorForm(loc, false); err != nil {
		return nil, kind, err
	}
	switch {
	case !validExtKey(key):
		return nil, ErrBadDirective, fmt.Errorf("extend: ext_key %q is not [a-z][a-z0-9_]* of at most %d bytes", key, maxExtKey)
	case extValueKey[typ] == "":
		return nil, ErrBadDirective, fmt.Errorf("extend %s: the type is text, int or float, got %q", key, typ)
	case x.HasUnit && (x.Unit == "" || len(x.Unit) > maxExtUnit):
		return nil, ErrBadDirective, fmt.Errorf("extend %s: the unit is 1 to %d bytes, got %d", key, maxExtUnit, len(x.Unit))
	}
	return f, "", nil
}

// checkExtLines makes the checks of `extensions` lines after the file: a
// second line in one scope, then `extend` and `extensions` in one pack
// (0.62 rulings 2 and 19).
func (p *Pack) checkExtLines() error {
	bad := func(line int, loc, format string, a ...any) error {
		return &Error{Kind: ErrBadDirective, Format: p.Format, Locator: loc, Source: p.Source, Line: line, Detail: fmt.Sprintf(format, a...)}
	}
	for i, c := range p.extConts {
		for _, prev := range p.extConts[:i] {
			if prev.kind == nil || c.kind == nil || prev.kind == c.kind {
				return bad(c.Line, c.Locator, "a second extensions line in one scope (first on line %d)", prev.Line)
			}
		}
		sep := "/"
		if p.Wire == WireJSON {
			sep = "."
		}
		c.path = splitPath(c.Locator, sep)
	}
	if len(p.extends) > 0 && len(p.extConts) > 0 {
		c := p.extConts[0]
		return bad(c.Line, c.Locator, "a pack with an extend line (line %d) has no extensions line", p.extends[0].Line)
	}
	return nil
}

func splitPath(s, sep string) []string {
	var out []string
	start := 0
	for i := 0; i+len(sep) <= len(s); i++ {
		if s[i:i+len(sep)] == sep {
			out = append(out, s[start:i])
			start = i + len(sep)
		}
	}
	return append(out, s[start:])
}

// extProducer is the ext_producer of the pack's entries.
func (p *Pack) extProducer() string { return p.Format + "@" + p.Version }

// extSource is the ext_source of an `extend` line, kind the kind the decode
// selected ("" in a pack without kinds).
func (p *Pack) extSource(f *Field, kind string) string {
	if f.ext.kind != nil {
		kind = f.ext.kind.Name
	}
	if kind == "" {
		return p.Format + "/" + f.Locator
	}
	return p.Format + "/" + kind + "/" + f.Locator
}

// checkExtModel is ruling 1 of 0.62: a pack that touches the list loads only
// when core declares it and the eight keys with their types; every missing
// name before any of the wrong type (ruling 19).
func (e *Engine) checkExtModel(p *Pack) error {
	if len(p.extends) == 0 && len(p.extConts) == 0 {
		return nil
	}
	core := e.modules[CoreModule]
	lerr := func(kind ErrorKind, format string, a ...any) error {
		return &Error{Kind: kind, Format: p.Format, Module: CoreModule, Source: p.Source, Detail: fmt.Sprintf(format, a...)}
	}
	_, listAsKey := core.Key(ExtList)
	if !core.IsList(ExtList) && !listAsKey {
		return lerr(ErrUndeclaredKey, "a pack with extend or extensions needs core to declare the list %s", ExtList)
	}
	for _, k := range extKeys {
		if _, ok := core.Key(k.name); !ok && !core.IsList(k.name) {
			return lerr(ErrUndeclaredKey, "a pack with extend or extensions needs core to declare the key %s", k.name)
		}
	}
	if !core.IsList(ExtList) {
		return lerr(ErrKeyTypeMismatch, "core declares %s as a key; it must be a list", ExtList)
	}
	for _, k := range extKeys {
		mk, ok := core.Key(k.name)
		if !ok || mk.Type != k.kind {
			return lerr(ErrKeyTypeMismatch, "core key %s must be %s", k.name, kindName(k.kind))
		}
	}
	return nil
}

// checkExtLoad makes the load checks of 0.62 that follow key-type-mismatch,
// in the order of the table of error kinds, each over every line before the
// next starts.
func (e *Engine) checkExtLoad(p *Pack) error {
	core := e.modules[CoreModule]
	lerr := func(kind ErrorKind, f *Field, format string, a ...any) error {
		err := &Error{Kind: kind, Format: p.Format, Source: p.Source, Detail: fmt.Sprintf(format, a...)}
		if f != nil {
			err.Locator, err.Line = f.Locator, f.Line
		}
		return err
	}
	for _, f := range p.extends {
		if _, ok := core.Key(f.ext.Key); ok || core.IsList(f.ext.Key) {
			return lerr(ErrExtensionShadowsKey, f, "extend %s: core has a key %s; map the value with field", f.ext.Key, f.ext.Key)
		}
	}
	if len(p.extends) > maxExtEntries {
		return lerr(ErrExtensionLimit, p.extends[maxExtEntries], "a pack has at most %d extend lines", maxExtEntries)
	}
	longest := ""
	for _, k := range p.Kinds {
		if len(k.Name) > len(longest) {
			longest = k.Name
		}
	}
	for _, f := range p.extends {
		if src := p.extSource(f, longest); len(src) > maxExtSource {
			return lerr(ErrExtensionLimit, f, "extend %s: ext_source %q is %d bytes, over %d", f.ext.Key, src, len(src), maxExtSource)
		}
		if prod := p.extProducer(); len(prod) > maxExtProducer {
			return lerr(ErrExtensionLimit, f, "ext_producer %q is %d bytes, over %d", prod, len(prod), maxExtProducer)
		}
	}
	for i, f := range p.extends {
		for _, prev := range p.extends[:i] {
			if prev.ext.Key == f.ext.Key && (prev.ext.kind == nil || f.ext.kind == nil || prev.ext.kind == f.ext.kind) {
				return lerr(ErrDuplicateExtension, f, "ext_key %s appears twice in one scope (first on line %d)", f.ext.Key, prev.Line)
			}
		}
	}
	for i := range p.keyRefs {
		r := &p.keyRefs[i]
		if r.ext {
			continue
		}
		if mod, name := splitModelKey(r.key); mod == CoreModule && isExtName(name) {
			err := &Error{Kind: ErrExtensionRead, Format: p.Format, Module: CoreModule, Source: p.Source, Locator: r.locator, Line: r.line,
				Detail: fmt.Sprintf("%s is read only by extend and extensions lines", r.key)}
			return err
		}
	}
	return nil
}

// checkDeriveExtRead is extension-read for a `derive` line that names an
// entry key of core (0.62 ruling 13), after the module's derive checks.
func checkDeriveExtRead(m *Module) error {
	for _, d := range m.Derives {
		for _, k := range append([]string{d.Target}, d.Args...) {
			if isExtModelKey(k) {
				return &Error{Kind: ErrExtensionRead, Module: m.Name, Source: m.Source, Line: d.Line, Detail: fmt.Sprintf("derive %s names %s, which only extend and extensions lines read", d.Target, k)}
			}
		}
	}
	return nil
}

// extMember is one member of a container item as read or written: an xml
// attribute (jt 0) or a json member whose JSON type is a string ('s'), a
// number ('n') or anything else ('o').
type extMember struct {
	name, text string
	jt         byte
}

// extRaw is one container item as the wire holds it: invalid is set when the
// item breaks a structural rule of Decode before its members are read.
type extRaw struct {
	invalid string
	members []extMember
}

// extVal is the value an `extend` line read.
type extVal struct {
	f *Field
	v Value
}

func (p *Pack) extErr(kind ErrorKind, loc string, n int, format string, a ...any) error {
	return &Error{Kind: kind, Format: p.Format, Locator: loc, Detail: fmt.Sprintf("entry %d: ", n) + fmt.Sprintf(format, a...)}
}

// extItem checks one container item by the rules of Decode and makes its
// entry: extension-invalid before extension-too-large (ruling 8).
func (p *Pack) extItem(r extRaw, n int, loc string, json bool) (*Item, error) {
	bad := func(format string, a ...any) (*Item, error) {
		return nil, p.extErr(ErrExtensionInvalid, loc, n, format, a...)
	}
	if r.invalid != "" {
		return bad("%s", r.invalid)
	}
	m := map[string]extMember{}
	for _, mb := range r.members {
		switch mb.name {
		case "key", "type", "value", "unit", "source", "producer":
		default:
			return bad("member %q is not one of key, type, value, unit, source, producer", mb.name)
		}
		if _, dup := m[mb.name]; dup {
			return bad("member %q twice", mb.name)
		}
		m[mb.name] = mb
	}
	for _, name := range []string{"key", "type", "unit", "source", "producer"} {
		if mb, ok := m[name]; ok && json && mb.jt != 's' {
			return bad("member %s is not a JSON string", name)
		}
	}
	for _, name := range []string{"key", "type", "value", "source", "producer"} {
		if _, ok := m[name]; !ok {
			return bad("member %s is missing", name)
		}
	}
	key, typ, val := m["key"].text, m["type"].text, m["value"]
	if !validExtKey(key) {
		return bad("key %q is not [a-z][a-z0-9_]* of at most %d bytes", key, maxExtKey)
	}
	vk := extValueKey[typ]
	if vk == "" {
		return bad("type %q is not text, int or float", typ)
	}
	var v Value
	switch {
	case typ == "text":
		if json && val.jt != 's' {
			return bad("a text value is a JSON string")
		}
		v = Value{Kind: KindString, S: val.text}
	case json:
		if val.jt != 'n' {
			return bad("an %s value is a JSON number", typ)
		}
		if typ == "int" {
			i, err := exactInt(val.text)
			if err != nil {
				return bad("value %s: %v", val.text, err)
			}
			v = Value{Kind: KindInt, I: i}
		} else {
			x, err := parseNumberText(val.text)
			if err != nil || math.IsInf(x, 0) || math.IsNaN(x) {
				return bad("value %s is not a finite double", val.text)
			}
			v = Value{Kind: KindFloat, F: x}
		}
	default:
		var err error
		if v, err = transforms[typ].decode(val.text); err != nil {
			return bad("value %q: %v", val.text, err)
		}
	}
	unit, hasUnit := m["unit"]
	if hasUnit && unit.text == "" {
		return bad("unit is empty")
	}
	if m["source"].text == "" || m["producer"].text == "" {
		return bad("source and producer are not empty")
	}
	if err := p.extBounds(loc, n, v, unit.text, m["source"].text, m["producer"].text); err != nil {
		return nil, err
	}
	it := NewItem()
	it.Fields["ext_key"] = Value{Kind: KindString, S: key}
	it.Fields["ext_type"] = Value{Kind: KindString, S: typ}
	it.Fields[vk] = v
	if hasUnit {
		it.Fields["ext_unit"] = Value{Kind: KindString, S: unit.text}
	}
	it.Fields["ext_source"] = Value{Kind: KindString, S: m["source"].text}
	it.Fields["ext_producer"] = Value{Kind: KindString, S: m["producer"].text}
	return it, nil
}

// extBounds is extension-too-large for a member over its bound.
func (p *Pack) extBounds(loc string, n int, v Value, unit, source, producer string) error {
	tooLarge := func(format string, a ...any) error {
		return p.extErr(ErrExtensionTooLarge, loc, n, format, a...)
	}
	switch {
	case len(unit) > maxExtUnit:
		return tooLarge("unit is %d bytes, over %d", len(unit), maxExtUnit)
	case len(source) > maxExtSource:
		return tooLarge("source is %d bytes, over %d", len(source), maxExtSource)
	case len(producer) > maxExtProducer:
		return tooLarge("producer is %d bytes, over %d", len(producer), maxExtProducer)
	case v.Kind == KindString && len(v.S) > maxExtText:
		return tooLarge("text value is %d bytes, over %d", len(v.S), maxExtText)
	}
	return nil
}

// finishEntries makes the entity's entries once every other line of the
// decode has been read: the container's items, then one per `extend` line
// that gave a value, in line order; the first failure is the decode's error.
func (d *decodeState) finishEntries() error {
	p := d.pack
	var items []*Item
	loc := ""
	json := p.Wire == WireJSON
	for _, c := range p.extConts {
		if d.ent.Kind.Name == "" || c.kind == nil || c.kind.Name == d.ent.Kind.Name {
			loc = c.Locator
		}
	}
	for _, r := range d.extRaw {
		n := len(items) + 1
		if n > maxExtEntries {
			return p.extErr(ErrExtensionTooLarge, loc, n, "an entity holds at most %d entries", maxExtEntries)
		}
		it, err := p.extItem(r, n, loc, json)
		if err != nil {
			return err
		}
		items = append(items, it)
	}
	for _, ev := range d.extVals {
		n := len(items) + 1
		f, x := ev.f, ev.f.ext
		if n > maxExtEntries {
			return p.extErr(ErrExtensionTooLarge, f.Locator, n, "an entity holds at most %d entries", maxExtEntries)
		}
		src := p.extSource(f, d.ent.Kind.Name)
		if err := p.extBounds(f.Locator, n, ev.v, x.Unit, src, p.extProducer()); err != nil {
			return err
		}
		it := NewItem()
		it.Fields["ext_key"] = Value{Kind: KindString, S: x.Key}
		it.Fields["ext_type"] = Value{Kind: KindString, S: x.Type}
		it.Fields[extValueKey[x.Type]] = ev.v
		if x.HasUnit {
			it.Fields["ext_unit"] = Value{Kind: KindString, S: x.Unit}
		}
		it.Fields["ext_source"] = Value{Kind: KindString, S: src}
		it.Fields["ext_producer"] = Value{Kind: KindString, S: p.extProducer()}
		items = append(items, it)
	}
	if len(items) > 0 {
		d.top.SetList(ExtList, items)
		d.ent.Lists = d.top.Lists
	}
	return nil
}

// innerEntries makes the entries of an inner decode when it finishes (0.62
// ruling 18), unless one of its lines failed: that failure joins the outer
// ones and is reported instead.
func (sub *decodeState) innerEntries() error {
	if len(sub.unforgiven(0, len(sub.failed))) > 0 {
		return nil
	}
	return sub.finishEntries()
}

// extEncode checks each entry of a list by the rules of Decode and returns
// the members an item is written with, in the order of the table of
// `extensions`. On json a value member is a number for int and float.
func (p *Pack) extEncode(c *ExtContainer, items []*Item, json bool) ([][]extMember, error) {
	out := make([][]extMember, 0, len(items))
	for i, it := range items {
		n := i + 1
		bad := func(format string, a ...any) ([][]extMember, error) {
			return nil, p.extErr(ErrExtensionInvalid, c.Locator, n, format, a...)
		}
		if n > maxExtEntries {
			return nil, p.extErr(ErrExtensionTooLarge, c.Locator, n, "an entity holds at most %d entries", maxExtEntries)
		}
		if len(it.Lists) > 0 {
			return bad("an entry holds no list")
		}
		for k := range it.Fields {
			if !isExtName(k) || k == ExtList {
				return bad("key %s is not a key of an entry", k)
			}
		}
		str := func(name string) (string, bool, bool) {
			v, ok := it.Fields[name]
			if !ok {
				return "", false, true
			}
			return v.S, true, v.Kind == KindString
		}
		key, hasKey, okKey := str("ext_key")
		typ, hasType, okType := str("ext_type")
		if !hasKey || !okKey || !validExtKey(key) {
			return bad("ext_key %q is missing or not [a-z][a-z0-9_]* of at most %d bytes", key, maxExtKey)
		}
		if !hasType || !okType || extValueKey[typ] == "" {
			return bad("ext_type %q is missing or not text, int or float", typ)
		}
		vk := extValueKey[typ]
		v, hasV := it.Fields[vk]
		if !hasV || v.Kind != extTypeKind[typ] {
			return bad("ext_type %s needs %s", typ, vk)
		}
		for _, other := range extValueKey {
			if _, has := it.Fields[other]; has && other != vk {
				return bad("ext_type %s and %s both present", typ, other)
			}
		}
		unit, hasUnit, okUnit := str("ext_unit")
		if hasUnit && (!okUnit || unit == "") {
			return bad("ext_unit is empty")
		}
		src, hasSrc, okSrc := str("ext_source")
		prod, hasProd, okProd := str("ext_producer")
		if !hasSrc || !okSrc || src == "" || !hasProd || !okProd || prod == "" {
			return bad("ext_source and ext_producer are required and not empty")
		}
		var text string
		jt := byte('n')
		switch typ {
		case "text":
			text, jt = v.S, 's'
			if !utf8.ValidString(text) {
				return bad("text value is not UTF-8")
			}
		case "int":
			text = strconv.FormatInt(v.I, 10)
		default:
			s, err := formatFloat(v.F)
			if err != nil {
				return bad("%v", err)
			}
			text = s
		}
		if err := p.extBounds(c.Locator, n, v, unit, src, prod); err != nil {
			return nil, err
		}
		ms := []extMember{{"key", key, 's'}, {"type", typ, 's'}, {"value", text, jt}}
		if hasUnit {
			ms = append(ms, extMember{"unit", unit, 's'})
		}
		ms = append(ms, extMember{"source", src, 's'}, extMember{"producer", prod, 's'})
		out = append(out, ms)
	}
	return out, nil
}

package goatxf

import (
	"errors"
	"strings"
	"testing"
)

func extEngine(t *testing.T) *Engine {
	t.Helper()
	e, err := LoadPacksOnly(DefaultModelsDir(packsDir), packsDir, DistControlled,
		[]string{"conformance-ext-xml-carry", "conformance-ext-json-carry"})
	if err != nil {
		t.Fatal(err)
	}
	return e
}

func extEntry(key, typ string, v Value) *Item {
	it := NewItem()
	it.Fields["ext_key"] = Value{Kind: KindString, S: key}
	it.Fields["ext_type"] = Value{Kind: KindString, S: typ}
	it.Fields[extValueKey[typ]] = v
	it.Fields["ext_source"] = Value{Kind: KindString, S: "s/1"}
	it.Fields["ext_producer"] = Value{Kind: KindString, S: "p@1"}
	return it
}

func errKind(err error) ErrorKind {
	var e *Error
	if errors.As(err, &e) {
		return e.Kind
	}
	return ""
}

// Ruling 17 of 0.62: on encode a field's failure is reported before an
// entry's, whatever the order of the lines.
func TestExtensionEncodeFieldFailureFirst(t *testing.T) {
	e := extEngine(t)
	for _, format := range []string{"conformance-ext-xml-carry", "conformance-ext-json-carry"} {
		ent := NewEntity()
		ent.Fields["uid"] = Value{Kind: KindString, S: "c1"}
		// A float key holding text fails its transform; the entry fails
		// too, and the field's failure is the error.
		ent.Fields["lat"] = Value{Kind: KindString, S: "x"}
		bad := extEntry("Bad", "int", Value{Kind: KindInt, I: 1})
		ent.SetList(ExtList, []*Item{bad})
		_, err := e.Encode(format, ent)
		if got := errKind(err); got != ErrTransformEncode {
			t.Errorf("%s: got %v, want transform-encode", format, err)
		}
		delete(ent.Fields, "lat")
		_, err = e.Encode(format, ent)
		if got := errKind(err); got != ErrExtensionInvalid {
			t.Errorf("%s: got %v, want extension-invalid", format, err)
		}
	}
}

// The checks of Encode, which no conversion reaches (0.62, Vectors).
func TestExtensionEncodeChecks(t *testing.T) {
	e := extEngine(t)
	ok := extEntry("a", "int", Value{Kind: KindInt, I: 5})
	cases := []struct {
		name string
		item func() *Item
		want ErrorKind
	}{
		{"bad key", func() *Item { return extEntry("A", "int", Value{Kind: KindInt, I: 1}) }, ErrExtensionInvalid},
		{"bad type", func() *Item { return extEntry("a", "bool", Value{Kind: KindInt, I: 1}) }, ErrExtensionInvalid},
		{"value key absent", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			delete(it.Fields, "ext_int")
			return it
		}, ErrExtensionInvalid},
		{"two value keys", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			it.Fields["ext_text"] = Value{Kind: KindString, S: "x"}
			return it
		}, ErrExtensionInvalid},
		{"foreign key", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			it.Fields["uid"] = Value{Kind: KindString, S: "u"}
			return it
		}, ErrExtensionInvalid},
		{"empty unit", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			it.Fields["ext_unit"] = Value{Kind: KindString}
			return it
		}, ErrExtensionInvalid},
		{"missing source", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			delete(it.Fields, "ext_source")
			return it
		}, ErrExtensionInvalid},
		{"text over 256", func() *Item { return extEntry("a", "text", Value{Kind: KindString, S: strings.Repeat("x", 257)}) }, ErrExtensionTooLarge},
		{"unit over 32", func() *Item {
			it := extEntry("a", "int", Value{Kind: KindInt})
			it.Fields["ext_unit"] = Value{Kind: KindString, S: strings.Repeat("u", 33)}
			return it
		}, ErrExtensionTooLarge},
	}
	for _, format := range []string{"conformance-ext-xml-carry", "conformance-ext-json-carry"} {
		for _, c := range cases {
			ent := NewEntity()
			ent.Fields["uid"] = Value{Kind: KindString, S: "c1"}
			ent.SetList(ExtList, []*Item{ok, c.item()})
			out, err := e.Encode(format, ent)
			if got := errKind(err); got != c.want {
				t.Errorf("%s %s: got %v (%q), want %s", format, c.name, err, out, c.want)
			}
		}
		var many []*Item
		for i := 0; i < 17; i++ {
			many = append(many, ok)
		}
		ent := NewEntity()
		ent.SetList(ExtList, many)
		if _, err := e.Encode(format, ent); errKind(err) != ErrExtensionTooLarge {
			t.Errorf("%s 17 entries: got %v, want extension-too-large", format, err)
		}
		// An empty list writes no container.
		ent = NewEntity()
		ent.Fields["uid"] = Value{Kind: KindString, S: "c1"}
		ent.SetList(ExtList, nil)
		out, err := e.Encode(format, ent)
		if err != nil || strings.Contains(string(out), "ext") {
			t.Errorf("%s empty list: got %q, %v", format, out, err)
		}
	}
}

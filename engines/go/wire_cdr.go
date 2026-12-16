//go:build !goat_wires || goat_wire_cdr

package goatxf

// The cdr wire is in this build (spec/engine-spec.md, Version 0.24 and 0.61
// ruling 30): without the tag goat_wires, or with the tag goat_wire_cdr.
func init() {
	registerWire(WireCDR, &wireCodec{
		decode: decodeCDR,
		encode: encodeCDR,
	})
}

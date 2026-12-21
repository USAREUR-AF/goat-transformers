# ubx-esf-var

The UBX message definitions of the class ESF (0x10) whose payload length is not fixed,
as one `layout sequential` pack written by `tools/gen/ubx2pack.py` from pyubx2 v1.4.1
(commit `e5335f7285b24808fb62ccaf6666a6b954f27118`). The definitions of fixed length, and those whose payload ends in a
group counted by a field before it, are in `ubx-esf`.

Each kind is selected by the class and the id; the payload is a `length 16 bytes`
extent. A group repeated to the end of the payload, or a text that runs to its end,
is a `rest` group (the text one byte per item). A group counted by an earlier field
is a group counted by it, and that field's line is then the count (engine-spec 0.21).
Reserved bits of a bit field are `pad` lines, written as zero. No field binds a shared
key. The message is hex text of one UBX frame without its checksum: the sync
characters 0xB5 0x62, the class, the id, the payload length (u16, little-endian)
and the payload, in both directions; a framer adds and checks the two checksum
bytes (`ubx-esf`'s pack.md, The message).

A kind with fields outside its groups states their bytes as the least payload
it accepts (`length 16 bytes min <m>`, engine-spec 0.60). A shorter payload is
`malformed-wire`, the empty payload of a POLL frame that shares the kind's class
and id among them.

A text that runs to the end of the payload is a list of byte values, not one text
key: the pack language has no text field whose length is what remains of its extent.

A message whose GET, SET and POLL definitions share a class and id has one kind
here, the first in that order; `ubx-esf`'s pack.md lists the others.

| Kind | Mode | Definition | Class, id |
|---|---|---|---|
| `esf_meas` | GET | ESF-MEAS | 0x10 0x02 |
| `esf_raw` | GET | ESF-RAW | 0x10 0x03 |

Each key of `model/ubxesf.def` names the wire field it holds and its definition
(`field <name> of <mode> <definition>`; `<group>[]` for a field of a group item).
Field types map to transforms as in `ubx-esf`'s pack.md (What is mapped): a signed
integer is `twos`, an unsigned one or a bit group `uint`, a scale the source states
a `uscale`/`sscale` with the scale as an exact fraction; the source states no unit.

ESF-MEAS follows the comment above its definition, not pyubx2's code: the data words
are a group counted by `numMeas`, and `calibTtag` (U4) is a group of its own that runs
to the end of the payload, holding one item when `calibTtagValid` is 1. The comment
says "if calibTtagValid = 1; last dataField = calibTtag, numMeas = num of dataFields
excluding calibTtag". `UBXMessage` reads calibTtag as one more data word, in GET and
SET mode, and drops its top two bits, so such a frame decodes differently in pyubx2.

2 round-trip vectors `rt-*`, written by the generator's serializer from the definitions;
each group holds 2 items. One vector `err-*`, the first kind's frame without its last
payload byte, is `malformed-wire`: the payload's `length` extent ends beyond the input
(engine-spec 0.83, ruling 17).
Vectors `derived-*`, where present, were derived by hand from
the definitions, independently of the generator and of every engine; the generator keeps them.

Do not edit `pack.def`, `PROVENANCE.md`, the module or the vectors by hand: change the
generator or its inputs and run it again.

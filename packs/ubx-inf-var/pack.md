# ubx-inf-var

The UBX message definitions of the class INF (0x04) whose payload length is not fixed,
as one `layout sequential` pack written by `tools/gen/ubx2pack.py` from pyubx2 v1.4.1
(commit `e5335f7285b24808fb62ccaf6666a6b954f27118`). The definitions of fixed length, and those whose payload ends in a
group counted by a field before it, are in `ubx-inf`.

Each kind is selected by the class and the id; the payload is a `length 16 bytes`
extent. A group repeated to the end of the payload, or a text that runs to its end,
is a `rest` group (the text one byte per item). A group counted by an earlier field
is a group counted by it, and that field's line is then the count (engine-spec 0.21).
Reserved bits of a bit field are `pad` lines, written as zero. No field binds a shared
key. The checksum is left to a framer.

A text that runs to the end of the payload is a list of byte values, not one text
key: the pack language has no text field whose length is what remains of its extent.

A message whose GET, SET and POLL definitions share a class and id has one kind
here, the first in that order; `ubx-inf`'s pack.md lists the others.

| Kind | Mode | Definition | Class, id |
|---|---|---|---|
| `inf_debug` | GET | INF-DEBUG | 0x04 0x04 |
| `inf_error` | GET | INF-ERROR | 0x04 0x00 |
| `inf_notice` | GET | INF-NOTICE | 0x04 0x02 |
| `inf_test` | GET | INF-TEST | 0x04 0x03 |
| `inf_warning` | GET | INF-WARNING | 0x04 0x01 |

5 round-trip vectors `rt-*`, written by the generator's serializer from the definitions;
each group holds 2 items. Vectors `derived-*`, where present, were derived by hand from
the definitions, independently of the generator and of every engine; the generator keeps them.

Do not edit `pack.def`, `PROVENANCE.md`, the module or the vectors by hand: change the
generator or its inputs and run it again.

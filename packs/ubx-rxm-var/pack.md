# ubx-rxm-var

The UBX message definitions of the class RXM (0x02) whose payload length is not fixed,
as one `layout sequential` pack written by `tools/gen/ubx2pack.py` from pyubx2 v1.4.1
(commit `e5335f7285b24808fb62ccaf6666a6b954f27118`). The definitions of fixed length, and those whose payload ends in a
group counted by a field before it, are in `ubx-rxm`.

Each kind is selected by the class and the id; the payload is a `length 16 bytes`
extent. A group repeated to the end of the payload, or a text that runs to its end,
is a `rest` group (the text one byte per item). A group counted by an earlier field
is a group counted by it, and that field's line is then the count (engine-spec 0.21).
Reserved bits of a bit field are `pad` lines, written as zero. No field binds a shared
key. The checksum is left to a framer.

A text that runs to the end of the payload is a list of byte values, not one text
key: the pack language has no text field whose length is what remains of its extent.

A message whose GET, SET and POLL definitions share a class and id has one kind
here, the first in that order; `ubx-rxm`'s pack.md lists the others.

| Kind | Mode | Definition | Class, id |
|---|---|---|---|
| `rxm_meas20` | GET | RXM-MEAS20 | 0x02 0x84 |
| `rxm_meas50` | GET | RXM-MEAS50 | 0x02 0x86 |
| `rxm_measc12` | GET | RXM-MEASC12 | 0x02 0x82 |
| `rxm_measd12` | GET | RXM-MEASD12 | 0x02 0x80 |
| `rxm_spartn_key` | GET | RXM-SPARTN-KEY | 0x02 0x36 |

5 round-trip vectors `rt-*`, written by the generator's serializer from the definitions;
each group holds 2 items. Vectors `derived-*`, where present, were derived by hand from
the definitions, independently of the generator and of every engine; the generator keeps them.

Do not edit `pack.def`, `PROVENANCE.md`, the module or the vectors by hand: change the
generator or its inputs and run it again.

# ADR 0007: Extension entries carry a value the shared model lacks, typed, bounded and counted

Status: Proposed (2026-12-16)

Related: ADR 0006 decision 8 (the shared model widens only together with an
output that writes the value).

## Changes

`model/core.def`: list `extensions` added; each item holds the keys below.
`model/core.def`: key `ext_key` added, `string`, `-`.
`model/core.def`: key `ext_type` added, `string`, `-` (`text`, `int`, `float`).
`model/core.def`: key `ext_text` added, `string`, `-`.
`model/core.def`: key `ext_int` added, `int`, `-`.
`model/core.def`: key `ext_float` added, `float`, `-`.
`model/core.def`: key `ext_unit` added, `string`, `-`.
`model/core.def`: key `ext_source` added, `string`, `-`.
`model/core.def`: key `ext_producer` added, `string`, `-`.
`model/core.def`: version 0.3.0 → 0.4.0.
`spec/engine-spec.md`: the pack directives `extend` and `extensions`, their load checks and the error kinds `extension-shadows-key`, `extension-limit`, `duplicate-extension`, `extension-too-large`, `extension-invalid`, `extension-read` and `extension-wire`.
`docs/extension-register.md`: new; one row per extension key.
No key is renamed or retyped.

## Context

A sensor sometimes sends a value that no output can write, and a user needs
that value on the other side of a conversion within minutes, not after a model
change. Today the value stops at the decode. Either no module has a key for it,
and the pack lists it under "Not carried"; or a format module holds it but no
output pack maps that key; or the engine keeps it in `residue`, which is
written back only when the target is the same format (spec/shared-model.md,
Residue).

Example: the `remote-id` pack decodes the operator's position from the ASTM
F3411 System message into `rid.operator_lat` and `rid.operator_lon`
(packs/remote-id/pack.def, lines 100-101). No other pack maps either key, and
no output pack writes them, so a Remote ID track converted to CoT arrives
without the operator's position. A
unit that must show it on a counter-UAS display can wait for `core` or `track`
keys, which under ADR 0006 decision 8 come with the output that writes them,
or go without.

A free-text field ("notes") would carry the value, but nothing could count,
review or bound what rides in it, and a consumer would start parsing it. The
list must stay a short, visible path, never a second model.

## Decision

1. **The model gains one list, `core.extensions`, for values no output can
   write today.** Each item is one typed entry: `ext_key` names it, `ext_type` says
   which of `ext_text`, `ext_int` or `ext_float` holds the value (exactly one
   is present), and `ext_unit` gives the unit where the value has one. The
   list is in `core` because any entity can need it, not only a track.

2. **Every entry names where it came from.** `ext_source` is the source
   format, kind and locator the value was read from (`remote-id/system/0:16:32`);
   `ext_producer` is the pack and its version that wrote the entry
   (`remote-id@0.1.0`). The engine fills both from the `extend` line that
   produced the entry; a pack cannot write them by hand, and a context key
   (`--set`) cannot add an entry.

3. **A pack writes an entry with one directive.** `extend <ext_key> <locator>
   <text|int|float> [unit <unit>] [<transform>]` reads the locator like a
   `field` line and appends one entry on decode. A `field` line of the same
   pack may read the same locator into a module key; both are kept. On encode
   the directive does nothing. Load checks refuse:
   - an `ext_key` that is not `[a-z][a-z0-9_]*`, longer than 48 characters, or
     equal to the name of a `core` key or list (`extension-shadows-key`: when
     the model has the key, the pack maps it with `field`). A key of another
     module is written `<module>.<name>` and cannot equal an `ext_key`;
   - more than 16 `extend` lines in one pack (`extension-limit`);
   - the same `ext_key` twice in one kind (`duplicate-extension`).

4. **Entries are size-bounded.** An entity holds at most 16 entries, and an
   `ext_text` value at most 256 bytes of UTF-8. A decode that would give an
   entity a 17th entry, from `extend` lines and an `extensions` container
   together (decision 5), or a text value longer than 256 bytes, fails with
   `extension-too-large`: the pack is wrong, and a vector or a shadow run
   shows it on the first message, where a cut value or a dropped entry would
   pass unseen.

5. **No core consumer reads an entry; a container carries the list whole.**
   Inside the library no `field`, `derive`, `requires`, `when`, `via` or
   typemap line names an `ext_` key or the `extensions` list; the load check
   is `extension-read`. The one directive that touches the list is
   `extensions <locator>`, in a pack whose format has a generic name/value
   container. On encode the engine writes every entry at the locator, one
   item per entry with its key, type, value, unit, source and producer; on
   decode it reads the items back into the list unchanged, so an entry keeps
   its first source and producer across hops. A container's items come from
   any sender, so decode checks each one as strictly as an `extend` line:
   `ext_key` has the form and length of decision 3
   (a name that `core` has is accepted here, since the sender's model may be
   older); `ext_type` is `text`, `int` or
   `float` and exactly the matching value member is present and parses as
   that type; `ext_unit` is at most 32 bytes, `ext_source` at most 128 and
   `ext_producer` at most 64; text values and the entry count follow decision
   4. An item that breaks a rule fails the decode with `extension-invalid`,
   or `extension-too-large` for a bound. The engine, not the pack,
   lays out the items, by wire: on `xml` one element `entry` per entry with
   the attributes `key`, `type`, `value`, `unit`, `source` and `producer`; on
   `json` one object per entry with those members. On any other wire the
   directive is refused at load (`extension-wire`). `extension-read` exempts
   only this directive. The first pack to carry it is `cot-xml`, as
   `extensions detail/goat_extensions`. Every other output drops the list,
   and the capability report names it; the per-conversion loss report
   names it too once that report is specified.
   Outside the library, goat-processors and the open-billie translator pass
   entries through and decide nothing on them.

6. **Usage is counted, with a bounded label set.** The open-billie
   translator counts every entry it passes as
   `goat_transformers_extension_entries_total` with the labels `ext_key` and
   `ext_producer`, so a dashboard shows which keys are in use, by which pack,
   at what rate. Only a key with a row in `docs/extension-register.md`, as of
   the library commit the translator pins, is counted under its own key and
   its row's producer; every other entry is counted under the fixed value
   `unregistered` for both labels. The series count is therefore at most the
   register's rows plus one, whatever senders put in a container. The
   translator logs each unregistered key and producer the first time it sees
   them, up to 64 per process, so the review in decision 7 has names to
   work from. The library exposes the entries; the runtime that hosts it
   counts them.

7. **Every key seen is reviewed to an end state.** `docs/extension-register.md`
   holds one row per `ext_key`, in this repository's packs, in an overlay's,
   or logged as unregistered by the translator: the producer, the first date seen, and one outcome,
   either "model key `<module>.<key>` (ADR NNNN)" or "declined: <reason>". A
   check in CI fails when a pack in this repository has an `extend` line whose
   key has no row. A key that becomes a model key moves to `field` lines in
   the same change that adds the key, and its `extend` lines are removed.

8. **The list is the urgent path, not a substitute for decision 8 of ADR
   0006.** A value that is needed only later waits for a model key and the
   output that writes it. A value carried in `extensions` is a request to
   extend the model, recorded in the register.

## What is built and what is not

| Piece | Status |
|---|---|
| This decision | Written |
| `core.extensions` and its item keys | Built (core 0.4.0) |
| `extend` directive and load checks, in the spec and the seven engines | Built (spec 0.62) |
| `extensions` directive and the `cot-xml` container | Built (spec 0.62) |
| `docs/extension-register.md` and its CI check | Built (`tools/extension-register.py`) |
| `goat_transformers_extension_entries_total` in the open-billie translator | Designed, not built |

## Consumers re-measured

Each consumer's own comparison ran twice on 2026-12-18 with its pin moved: to
`5e820819b` (the specification text, before the model and the engines change)
and to the commit in the table, with the implementation. The consumer commit
was the same in both runs.

| Project | Library commit | Result before | Result after | Differences |
|---|---|---|---|---|
| open-billie | `25223a450` | CAT062 397 of 397 compared fields equal, CoT 594 of 594, SAPIENT 685 of 717 | the same | none: the comparison file is byte for byte the same |
| open-entity-gateway | `25223a450` | 236 tests pass, 1 fails | the same | none. The failing test expects a longitude of 180 degrees to fail, which the library has since corrected |
| first-bite | `25223a450` | 383 tests pass, 3 fail | the same, after one change in first-bite | `tools/bite2pack/bite2pack.py` refuses a `list` line in a module, and `core` has one from 0.4.0: first-bite must accept the line when it moves its pin. The 3 failing tests expect `.000Z` on a whole second (spec 0.55) |
| goatstuff | `c58cd39d4` | goat-map: 281 tests pass; transform-shim: 16 pass, 1 fails | the same | none: the parity file is byte for byte the same. The failing test compares the pin with goatstuff's other statements of it, which the run does not move |
| octo-pod | `25223a450` | 39 tests pass, 1 fails | the same | none. The failing test expects `.000Z` on a whole second (spec 0.55). In both runs an arm for the `cdr` wire (spec 0.61) was added to `gateway/translate/src/route.rs`, which octo-pod needs when it moves its pin |

## Consequences

- A value the model lacks reaches a CoT consumer the day a pack adds an
  `extend` line, here or in an overlay, without a model change.
- Every entry says which pack wrote it and from which source field, so a
  reader of a converted track can trace the value back. For an entry read
  from a container, the source and producer are the sending node's claim.
- The register turns usage into model work: an unregistered key in the
  translator's log is a key to review.
- Packs, engines and outputs that use no `extend` line see no change; an
  entity with no entries has no `extensions` list.
- A format with no name/value container cannot carry entries; it lists
  `extensions` as dropped.

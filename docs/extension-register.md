# Extension register

One row per extension key (`ext_key`, spec 0.62, ADR 0007): every key an
`extend` line writes in a pack of this repository or of an overlay, and every
key the open-billie translator logs as unregistered. A row records the pack
that produces the key, the date the key was first seen, and its outcome.

The outcome is `open` until the key is reviewed, then one of:

- `model key <module>.<key> (ADR NNNN)`: the model gained a key for the
  value. The packs move to `field` lines in the same change and their
  `extend` lines are removed.
- `declined: <reason>`: the value stays an extension entry, or the pack stops
  writing it.

`python3 -I tools/extension-register.py` fails when a pack under `packs/` has
an `extend` line whose key and format have no row here. The conformance packs
(`packs/conformance*`) are probes of the specification, not formats, and are
not listed.

The translator counts an entry under its own key and producer only when the
key has a row here at the library commit it pins; every other entry is
counted as `unregistered` (ADR 0007 decision 6).

| Key | Producer | First seen | Outcome |
|---|---|---|---|

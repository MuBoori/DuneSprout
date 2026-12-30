# Bounded UTF-8 text

Use the optional `framework-text` package for immutable Unicode text in
display and request-independent transformations. From a framework checkout,
run `opam pin add framework-text .` in the switch intended for that application.
Declare `framework-text` in the application’s Dune libraries. The public
module is `Framework_text`.

```ocaml
let display_name input =
  let open Framework_text in
  let ( let* ) = Result.bind in
  let* bounds = limits ~max_bytes:256 ~max_scalars:80 in
  let* original = of_string bounds input in
  let* normalized = normalize NFC original in
  Ok (to_string normalized)
```

## Bytes and scalars

Choose an inclusive byte limit and a Unicode scalar limit. Zero is valid for
either limit. The package ceilings are 16,384 bytes and 4,096 scalars. Admission
checks the byte limit before decoding. It preserves the original bytes and
rejects malformed sequences, including overlong encodings, surrogate encodings
and truncated sequences. An invalid UTF-8 error identifies the zero-based start
byte of the malformed sequence reached during validation.

`length_bytes` counts UTF-8 bytes. `length_scalars` counts Unicode scalar
values, so a letter followed by an accent mark occupies two scalars before
canonical composition. Grapheme segmentation and rendered width are separate
operations. Empty strings, NUL and a leading Unicode byte order mark retain
their original bytes.

## Normalization and boundaries

`normalize NFC` performs canonical normalization. `normalize NFKC` also
applies compatibility mappings, such as converting fullwidth forms and
expanding ligatures. Normalization creates a new value and checks each output
scalar against the original byte and scalar limits before appending it. There
is no partial result on a limit error. The input ceilings also bound the
combining-mark runs the normalizer must retain and reorder.

Use NFC or NFKC deliberately for display transformations. Compatibility
mappings can change distinctions and introduce ASCII punctuation. Supply
original credential bytes to `Framework_crypto.Password.input`.
Use the original path or identifier with its checked route, URL, or
identifier constructor. Bind textual SQL values through the typed parameter
API and its own byte and NUL checks. This facade’s opaque value carries only
the UTF-8 and length guarantees. `to_string` provides bytes for an explicit
conversion, after which the destination’s validators still apply.

## Qualification

The package pins the ISC-licensed pure OCaml Uunf 18.0.0 release.
`unicode_version` returns the version reported by its compiled table.
The default framework facades have no dependency on `framework-text`.
With the optional dependency available, run `dune runtest test/text` for
representative normalization vectors, input and output limits, and the
framework’s path, password and SQL boundary checks. [Uunf release](https://erratique.ch/software/uunf) · [Unicode normalization](https://www.unicode.org/reports/tr15/)

To run every published Unicode 18.0.0 normalization vector, obtain
`NormalizationTest.txt` from the Unicode Consortium and verify its SHA-256
is `25a50d816764b04abfb4a646d3eb2b2a803284c3873d9a06757b94fe4513dde3`.
Set `FRAMEWORK_UNICODE_VECTORS` to the absolute path and run
`dune exec --profile release test/text/test_text.exe` through the pinned
switch. The full harness checks the header, row count and all NFC and NFKC
conformance relationships for the 20,171 rows. [Unicode test data](https://www.unicode.org/Public/18.0.0/ucd/NormalizationTest.txt) · [Test harness](../test/text/test_text.ml)

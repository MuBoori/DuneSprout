# Application translation catalogs

## Generate a typed Lang module from JSON

The `framework-core` package installs `framework-lang-compile`. It runs at
build time. Your application links the existing translation engine and
needs no runtime JSON files. See [Daybook](../examples/daybook/README.md)
for a working English and Arabic starter.

Put the following in `resources/lang/en/messages.json`.

```json
{
  "home.title": "Plan your day",
  "welcome": "Hello, {name}!",
  "minutes#one": "One minute",
  "minutes#other": "{count,number} minutes"
}
```

Put the corresponding translations in `resources/lang/ar-EG/messages.json`.

```json
{
  "home.title": "خطّط ليومك",
  "welcome": "مرحبًا، {name}!",
  "minutes#zero": "أقل من دقيقة",
  "minutes#one": "دقيقة واحدة",
  "minutes#two": "دقيقتان",
  "minutes#few": "{count,number} دقائق",
  "minutes#many": "{count,number} دقيقة",
  "minutes#other": "{count,number} دقيقة"
}
```

Add this rule to `routes/dune` and add `lang` to the library's explicit
module list. The library must link `framework-core`. For generated starters,
review the Dune change and update the corresponding pin in `policy-inputs.b2`.
Do not edit the generated `lang.ml`.

```lisp
(rule
 (target lang.ml)
 (deps (:en ../resources/lang/en/messages.json)
       (:ar ../resources/lang/ar-EG/messages.json))
 (action
  (with-stdout-to %{target}
   (run framework-lang-compile en %{en} ar-EG %{ar}))))
```

Use the generated functions with a validated `Framework_core.Translation.locale`.

```ocaml
let header locale =
  let open Framework_view.View in
  [h1 [text (Lang.home_title locale)];
   p [text (Lang.welcome locale ~name:"Ada")];
   p [text (Lang.minutes locale ~count:5)]]
```

The first locale is the fallback. Supply one to eight distinct locale/file pairs.
Each file is a flat JSON object of at most 64 KiB and 256 string entries with
the same set of 1–64 logical keys. Duplicate fields, missing translations,
incomplete plural categories and malformed templates fail the build.
Keys follow the catalog grammar below. Dots become underscores. Generated names
and argument labels must be valid lowercase OCaml identifiers. Collisions fail
the build. A missing function, wrong label or wrong argument type fails at the
OCaml call site.

The fallback template declares string arguments with `{name}` and integer
arguments with `{total,number}`. Use the same notation for repeated occurrences
in that template. Translations may reorder arguments. Plurals have a single
integer label `~count` and use the engine's language-specific categories.
For dates or plurals with additional parameters, use the catalog API below.

Generated functions return plain strings. Continue using `View.text` for HTML.
Validate dynamic inputs first. Invalid single-line UTF-8, oversized arguments
or a result over 4,096 bytes raise `Invalid_argument` in this convenience API.
Use `Translation.render` directly for option-returning rendering of fallible inputs.

## Declare catalogs in OCaml

Use `Framework_core.Translation` to keep authored application text in a
compiled catalog. Declare each message and its argument types once. A localized
template may rearrange or repeat named placeholders. Every translation must
include the declared placeholders and every message must include the configured
fallback language.

```ocaml
module T = Framework_core.Translation

let greeting =
  let ( let* ) = Option.bind in
  let* en = T.locale "en" in
  let* es = T.locale "es" in
  let* message = T.message ~key:"notes.greeting" T.(Text ("name", End)) in
  let* catalog = T.catalog ~fallback:en [
    T.entry message [en, "Hello {name}"; es, "Hola {name}"]
  ] in
  Some (fun ~locale name -> T.render catalog ~locale message (name, ()))
```

Resolve an explicit locale from reviewed application configuration or the
request or job context. Keep it in that context and pass it to `render`.
Messages first match the full normalized tag, then progressively try parent
tags, then use the configured fallback. For example, `es-MX` matches `es`
when that message has no `es-mx` translation. One catalog can be reused by
independent requests and jobs. An unregistered declaration returns `None`.
`T.language` identifies the translation selected for each rendered message.

Templates support `{name}` placeholders and literal braces written as `{{` or
`}}`. Arguments are passed as a nested tuple ending in unit. Text is substituted
literally, including braces and angle brackets. Pass `T.text` to the escaping
constructor `Framework_view.View.text` for HTML. This API accepts authored
text and uses bounded single-line UTF-8 for templates and arguments. Integer
placeholders written as `{count}` use OCaml signed decimal notation.

Use `{count,number}` for a declared integer or cardinal count. Each translation
chooses its own format. For example, 12345 renders as `12,345` in `en` and
`en-US`, `12.345` in `de` and `de-DE`, `12,345` in `ar`, and `١٢٬٣٤٥` in
`ar-EG`. Negative Arabic values include the locale's directional mark before
the minus sign. Catalog construction rejects this placeholder on a text field
or in an unsupported authored locale. Parent and fallback translations use
their own format. All encoded bytes count toward the 4,096-byte result limit.
The symbols follow Unicode CLDR 49. [English](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-numbers-full/main/en/numbers.json) · [German](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-numbers-full/main/de/numbers.json) · [Arabic](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-numbers-full/main/ar/numbers.json) · [Egyptian Arabic](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-numbers-full/main/ar-EG/numbers.json)

A `Date ("due", End)` declaration accepts a validated Gregorian calendar
date. Construct it with `T.date ~year ~month ~day` and use `{due}` in the
template. Invalid days and years outside 1–9999 return `None`. Rendering uses
the authored translation's numeric date order and numbering system. February
9, 2024 renders as `2/9/2024` in English and `9.2.2024` in German. The two
Arabic profiles use day/month/year with a right-to-left mark immediately
before each slash. Rendering a calendar date is independent of clocks and time zones.
Applications that exhaustively match the public parameter constructors must
handle the new `Date` case.
An authored date placeholder requires one of the same six locales as
integer grouping. The patterns follow the CLDR 49 Gregorian `yMd` skeleton.
[English](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-dates-full/main/en/ca-gregorian.json) · [German](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-dates-full/main/de/ca-gregorian.json) · [Arabic](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-dates-full/main/ar/ca-gregorian.json) · [Egyptian Arabic](https://raw.githubusercontent.com/unicode-org/cldr-json/49.0.0/cldr-json/cldr-dates-full/main/ar-EG/ca-gregorian.json)

The demo's existing home page uses an English fallback, with Spanish and
Arabic translations. The Arabic home page uses the cardinal catalog. Its Egyptian Arabic translation renders the count with Arabic-Indic digits. In a development environment, set `FRAMEWORK_ENV=development`
and run `framework-demo serve --locale es-MX` to see parent-tag resolution.
An unsupported well-formed tag such as `fr-CA` displays the English fallback.
The home page chooses its locale at startup, independently of request headers.

## Language preferences on an HTTP request

`Http.public_language_get ~name ~path ~reason` supplies the handler with
immutable preferences parsed from that request. Pass the same value to
`Translation.render_preferred catalog ~preferences message arguments` for
each message. Use `render_cardinal_preferred` for a plural. A job can build
the same value from an explicit preference with `Translation.preferences`.

Selection considers translations available for each declaration. It tries
positive ranges in descending quality and uses input order for ties. Each
range tries its exact tag and parents. The wildcard prefers an unnamed
fallback and then other unnamed translations in tag order. A zero-quality
named range excludes matching candidates unless a more specific positive
range applies. Parent lookup also respects an explicitly lower quality
assigned to the parent language. Repeated ranges use the highest positive
quality unless any occurrence has quality zero. This rule also covers `*`. When no candidate matches, the application uses its authored
fallback. Combined field values are limited to 256 bytes, including commas,
and 16 ranges. Invalid ranges are ignored and excessive input uses fallback.

`Http.localized_text rendered` sends the resolved language in
`Content-Language`, sets `Vary: Accept-Language`, and retains the ordinary
plain-text response’s no-store policy. The explicit-locale demo homepage
continues to honor its configured startup locale. The demo's `/localized`
route selects the title from the request instead. With the demo listening on
port 8080, for example,

```sh
curl -i -H 'Accept-Language: es-MX, en;q=0.1' http://127.0.0.1:8080/localized
```

The response is `Framework OCaml` with `Content-Language: es`. Demo route
and inspect reports list the same compiled request contract.
[Discovery schemas](discovery.md)

## Cardinal plurals

Declare a typed message with `T.cardinal ~key ~count`. Its count argument
is separate from the additional typed arguments. Register localized forms
with `T.cardinal_entry` and call `T.render_cardinal` with `~locale` and
`~count`. The named count can appear as a placeholder or be omitted in
forms that spell the count out. Every other argument appears in each form.

The category follows the translation's resolved locale. For instance, an
Arabic preference with a missing Arabic translation uses the English category
set when English is the catalog fallback. Locale negotiation and fallbacks
for plain text work independently of which languages support cardinal rules.

The supported rules are the integer subset of Unicode CLDR 49 for English
(`en`) and Arabic (`ar`), including their regional tags. A cardinal
translation must supply each category for its language exactly once.

| Language | Integer cardinal categories |
| --- | --- |
| English | `One` at magnitude 1, `Other` everywhere else |
| Arabic | `Zero`, `One`, `Two` at exact magnitudes 0, 1, 2. For other magnitudes, the last two digits select `Few` at 3–10, `Many` at 11–99, and `Other` otherwise. |

The whole signed OCaml `int` range is accepted, including `min_int`. Category
selection uses the magnitude, while plain interpolation keeps the sign and uses
ASCII digits. The implementation takes the magnitude of the remainder modulo
100 to avoid overflow at `min_int`. See the [CLDR 49 cardinal rules chart](https://www.unicode.org/cldr/charts/49/supplemental/language_plural_rules.html)
and the [Unicode source number definition](https://www.unicode.org/reports/tr35/tr35-numbers.html#Plural_Rules).

Other cardinal languages, decimals, ordinals, plural ranges, additional number formats, time and time-zone formatting, and additional locale profiles remain open.
Validation errors continue to use the separate
[validation message catalog](validation.md) with its existing negotiation.

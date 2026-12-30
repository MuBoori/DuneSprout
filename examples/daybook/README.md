# Daybook

This [typed JSON translation](../../docs/localization.md) example adds three
read-only routines to a fresh application. It needs the framework tools from
this revision on PATH, including `framework-lang-compile`.

From a trusted, empty workspace outside the framework tree, generate a new
starter. Set `FRAMEWORK_SOURCE` to the absolute path of this framework checkout.
Review the files in [starter](starter/) before copying them. The copy replaces
the starter's route declarations, view, style sheet and route build rules.

```sh
framework-new daybook
cd daybook
cp -R "$FRAMEWORK_SOURCE/examples/daybook/starter/." .
```

Review [routes/dune](starter/routes/dune), which adds the compiler rule and
the generated module to the existing checked library. In `policy-inputs.b2`,
replace only the line for `routes/dune` with the reviewed digest below.
Keep the other generated pins unchanged.

```text
18bcf5cdb5cf47325f16b9e68806b964ea11b03cca62685d289e28a287f2575c46877a3894f4cfa5a5b6177917a6b70af19be7eee78579ceb92544542513d6cb  routes/dune
```

```sh
dune build @all @runtest
dune exec ./bootstrap/main.exe -- inspect --json
FRAMEWORK_ENV=development dune exec ./bootstrap/main.exe -- serve --port 8080
```

Visit [Plan](http://127.0.0.1:8080/) and switch to [Arabic](http://127.0.0.1:8080/ar).
Switching languages keeps the selected routine. Compare the Arabic duration on
Plan (٥ دقائق) with Focus (٢٥ دقيقة). The explicit URL selects the locale.
The Arabic pages use CSS for right-to-left layout.

Edit the [English](starter/resources/lang/en/messages.json) or
[Arabic](starter/resources/lang/ar-EG/messages.json) file, rebuild and restart.
The [routes](starter/routes/web_routes.ml) construct the six documents at
startup. Serving them needs no database, translation file reads or per-request
catalog construction.

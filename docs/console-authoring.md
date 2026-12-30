# Authoring typed console commands

Add `framework-console` to the application’s opam dependencies and to the
reviewed bootstrap executable’s Dune libraries. The package uses Cmdliner
and Yojson. It can be built and installed independently of the HTTP, database
and worker runtime. The generated starter keeps its existing command
registry and manifest.

Define a command’s options with Cmdliner converters. Use
`Framework_console.term` with the resulting typed arguments, then register
the term explicitly. In a generated starter’s `bootstrap/main.ml`, add a
descriptor to `commands` using its existing `command` helper, for example:

```ocaml
command "report:count" "Summarize a bounded report." "offline_read"
  ~json:true Count_command.term;
```

Add `count_command` to the executable’s `modules` stanza and keep the name
passed to `Framework_console.command_name` equal to the registered name.
The generated `inspect --json` describes the registered operation with the
same command manifest contract. Review its effect category against the
actual handler and hooks before registration.

For a listener, use `Framework_console.deferred_term` with the same arguments
as `term`. Register its result through the generated starter's `listener`
helper. For example, a command that accepts `--json` can advertise that
option in discovery with the following registration.

```ocaml
listener ~json:true "preview:serve" "Serve the local preview." Preview.term;
```

Keep argument converters pure. The registry parses the command, checks the
environment and grant, then calls the returned function only in development
or test. Production refuses listeners before console input, resource
acquisition or handler execution. Existing generated apps need the updated
listener helper in their bootstrap to use the optional `~json` label.

Use pure Cmdliner terms and select `No_input` unless a command explicitly
admits input. The bootstrap injects a source and separate result and
diagnostic sinks through `Framework_console.streams`. A command that has
no resources can use `no_scope`. With `scope`, acquisition starts after input
admission. `both` acquires resources left to right and releases successful
acquisitions in reverse order on success, typed failure, or an exception.
An acquisition that fails partway owns cleanup of any resource it did not
return. Help, version and rejected arguments stay in Cmdliner. They use its
formatters and exit codes and do not use the selected command’s hooks or
injected source. No default input source is installed.

## Input and stream bounds

- `No_input` calls no source. `Read_at_most` requests an integer limit between 1 and 65,536 bytes. It reads through EOF, requesting at most 4,096 bytes per call and consuming at most the configured limit plus one. A clean EOF at the exact limit is valid. A source that returns more than requested, reports an error, or produces the one excess byte is refused before resource acquisition. No prompt is emitted. The reviewed bootstrap chooses whether to supply stdin and handles device or transport errors through the source result. An admitted input read can wait for EOF. This API imposes a byte bound and the underlying source owns its own time bound.
- The final result is at most 65,536 bytes including a trailing newline. JSON success and typed failure both go to stdout in the v1 envelope. Text success goes to stdout. Text failure uses stderr and its remaining diagnostic budget.
- Diagnostic writes from the command and all its hooks share a separate 16,384-byte budget on stderr. An oversized write is suppressed in full. Previously written diagnostics remain visible. A result size violation, callback-reported sink failure or exhausted diagnostic budget exits 5. Sinks own their write semantics, including any bytes they may have published before reporting failure.
- Commands can use statuses 1 through 123 for typed failures. Cmdliner retains its parser and exception status conventions. JSON data must be finite standard JSON with unique keys per object, valid UTF-8 and a depth of at most 32 measured from the envelope. The final byte cap applies after JSON escaping. Keep failure messages and diagnostics free of secrets.

An ordinary exception from a selected handler, hook or input policy becomes
`command_failed` with status 5 and a fixed message. If output mode selection
itself fails, the fixed error uses stderr. Source exceptions become
`input_failed`. A failed sink returns 5 without another write to that sink.
The framework preserves `Sys.Break`, `Out_of_memory` and `Stack_overflow`
through its cleanup, including `Fun.Finally_raised` wrapping. A reviewed
bootstrap can supply a total `~propagate` classifier for its own shutdown
exception types and aggregate wrappers, and use Cmdliner’s `~catch:false`
when it owns fatal-exception handling. Argument terms and their converters
still use Cmdliner’s parser and diagnostics. Keep them pure and give them
fixed validation messages.

The framework demo registers each `database_write` command with
`Cli_command.make_write` and a fixed selector. Its body is a thunk that runs
only after Cmdliner has parsed every argument and receives the registry's own
parsed `--force` and `--pretend`, so the [operator audit](audit.md#audited-demo-commands)
decides the scope from the same values and can append its `intent` entry
before any effect. A command built from an
evaluated `int` term runs while Cmdliner evaluates it, so the demo group
refuses a write command registered that way. The demo's fatal boundary prints
an invocation reference that matches the `Fatal` audit entry
([discovery](discovery.md)).

An installed starter fixture registers its own typed command in the normal
bootstrap, checks that older manifest entries retain their values, then
runs the installed native executable and generated bytecode launcher. See
the [command source](../test/console_authoring/fixture.ml) and
[installed qualification](../test/console_authoring/check_installed.py).


## Optional Eio command lifecycle

Link `framework-console-eio` only in the reviewed bootstrap and call
`Framework_console_eio.run ~clock ~grace` from the selected handler inside
its Eio scheduler. Ordinary term parsing, input admission and help/version
keep their existing behavior. The runner does not cover time spent waiting
for input before the selected callback. Declare a grace period from zero to
five seconds through `Framework_console_eio.grace`.

One running callback owns SIGINT and SIGTERM for the process until its Eio
switch finishes cleanup. Another Eio caller receives `Busy` without
acquiring the handlers or running its callback. Use one signal-owner
implementation per process. The queue dispatcher’s standalone signal
wrapper has its own ownership scope. The first observed signal resolves a
read-only promise. The callback can finish cooperatively or be cancelled
when the grace expires. Repeated signals keep the first reason. Cleanup
completes before the previous signal handlers are restored and the result
returns. A confirmed interrupted result can use
`Framework_console.interrupted` for the stable v1 `interrupted` error and
status 130 (SIGINT) or 143 (SIGTERM). A handler or cleanup failure produces
`Failed` without its exception text. Use `Framework_console_eio.is_shutdown`
as the console exception classifier when surrounding cancellation must
propagate through the pure term.

The grace limits the time until the scheduler requests cancellation.
Yielding work must observe that request. Cleanup and child reaping happen
after the request and can take additional time. Non-yielding computation,
blocking native code, cancellation-masked cleanup or an operating-system
wait can exceed the grace. Repeated signals inside this scope do not
escalate to a forced process exit.

The runner supplies a switch, with no process manager, command line or
shell operation. If a reviewed bootstrap explicitly owns a child, attach
its fixed executable to the supplied switch. On the tested Darwin Eio POSIX
backend, switch release kills a still-running **direct** child and reaps its
PID. The runner provides no supervision of detached descendants. The
[POSIX fixture](../test/console_eio/lifecycle_fixture.ml) deliberately uses a
direct child that ignores SIGINT and SIGTERM. The [installed test](../test/console_eio/check_installed.py)
sends both signals to the actual generated command, checks cooperative and
grace-expired paths, asserts the known child PID is gone, and checks a
cleanup failure without exposing its private exception text.

## Typed prompts and progress

Commands can declare a confirmation or a finite selection with
`Framework_console.Prompt`. Labels are nonblank printable ASCII lines of
up to 120 bytes. Confirmations accept `y`/`yes` and `n`/`no` in either case.
An empty answer has no default. Selections bind one to sixteen distinct
labels to typed OCaml values. The operator enters a numbered choice using
canonical decimal spelling. The command receives only the declared value.

Use `No_input` with an explicit interaction policy. The fixture enables
`Interactive` only with `--interactive` and accepts `--no-interaction` as
an explicit form of the default. Supplying both flags is a parse error.
Mode selection belongs to the command. An explicit `Noninteractive`
policy refuses prompts without consulting the terminal adapter or reading
stdin. Compose an explicit CLI option for any authorization or selection
the command requires in that mode. The original bounded whole-input
facility is available through terms that omit the interaction policy.

For terminal prompts link the optional `framework-console-terminal` package
in reviewed application bootstrap. Attach it to streams whose diagnostic
sink writes to process stderr, and call the prompt inside Eio. The adapter
checks that stdin and stderr refer to the same TTY, pins that identity,
and opens a private nonblocking read descriptor for that device. A pipe,
a split terminal, or a reopened device whose identity differs is refused
before printing the prompt. It neither opens a terminal nor probes terminal
descriptors until an opted-in prompt executes. It owns no shell, process
launcher or terminal-mode mutation. The existing terminal line discipline
and echo control what the terminal displays as the operator types. This
adapter is for nonsecret answers.

Prompt text and selection menus share the diagnostics limit on stderr.
Each invocation permits at most four answers of up to 64 bytes before the
line break. EOF, an overlong or invalid answer, and I/O failure close
prompt input for that invocation. Under the [Eio lifecycle runner](#optional-eio-command-lifecycle),
SIGINT or SIGTERM cancels a wait for an unanswered prompt and closes the
private descriptors. The real-PTY qualification exercises the Eio POSIX backend on Darwin arm64
and Debian 13.8 arm64. [Platform evidence](verification/console-prompts-2026-12-05.md).

Use `Framework_console.Progress` to emit monotone progress with a declared
total from 1 through 1,000,000. Every invocation shares a maximum of 64
progress events and the 16,384-byte diagnostic budget. Each accepted event
is a plain stderr line of the form `Preparing preview [2/2]`. Progress
can run with or without interaction. Stdout still carries one final JSON
result when selected, including for a failed prompt. [Installed prompt test](../test/console_prompts/check_installed.py)

## Registering extensions safely

| Extension | Reviewed registration |
| --- | --- |
| Routes | Declare the typed route and its access policy, add it to the compiled route registry, and rebuild before comparing `routes --json` and `inspect --json`. [Route discovery](discovery.md) |
| Views | Add the typed view or installed extension to the views Dune library and its compiler-policy inputs. Review the application view that invokes it. [View package registration](package-scaffolding.md) |
| Migrations | Add reviewed generated source to the migration Dune stanza and compiled manifest. Keep the source and checksum of applied definitions immutable. [Migration command workflow](application-skeleton.md#verify-the-installed-migration-manifest) |
| Commands | Register the term and reviewed effect metadata in the application's bootstrap command list, then rebuild and inspect. [Typed command example](#authoring-typed-console-commands) |

Add installed dependencies to the application's opam manifest and lock,
then qualify the new library with the application's pinned framework and
compiler. Recheck the linked interface, build the ordinary policy boundary,
run the actual application, and verify the reported manifest against its
published schema. When changing framework versions, use the compiled
`docs --json` and `schema ... --json` for the linked version and compare the
affected artifacts before deployment. Compatibility evidence applies to
the versions and target environments exercised by the installed checks.

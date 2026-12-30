# Running reviewed programs

`framework-process` is an optional package: it runs programs that are compiled
into the application as declarations, with typed arguments, fixed limits and no
shell. It is partial work (`outbound-02`) and not a claim of Laravel parity or
production readiness.
[Evidence](verification/outbound-02-2026-12-26.md) ·
[Design](superpowers/specs/2026-12-25-outbound-02-process-runner-design.md) ·
[Trusted modules](../config/trusted-modules.md) ·
[Demo commands](discovery.md#process-commands) ·
[Grants](grants.md#program-runs) ·
[Test double](test-clients.md#outbound-calls-and-program-runs)

**The runner is not a sandbox.** It decides which program starts, with which
arguments, and it ends what the program leaves behind. The program itself runs
as the user of the application, with that user's files and network. Read
[Limits](#limits) before you declare one.

**macOS is for development only.** Production needs Linux.

## Declare a program

There is no command string, no argv list, no `PATH` search and no shell. A run
names a declaration that a registry holds. The declaration has no path: the
[operator](#configure-the-operator-side) says where the program is.

```ocaml
module P = Framework_process

type format = Png | Webp

let thumbnail = P.Program.declare ~name:"thumbnail"
  ~args:P.Args.(option "--width" (int ~min:1 ~max:4096)
                @@ option "--format" (choice [Png, "png"; Webp, "webp"])
                @@ flag "--strip" @@ empty)
  ~environment:["LANG", "C"] ~effect_kind:P.Program.Read_only
  ~limits:{ max_stdin = 8 * 1024 * 1024; max_stdout = 4 * 1024 * 1024; max_stderr = 4096; cpu_seconds = 10;
            file_bytes = 0; open_files = 32; address_space = 512 * 1024 * 1024 }
  ~timeouts:{ idle_ms = 5_000; total_ms = 20_000 } ~max_concurrent:2 ()

(* [declare] and [Registry.make] return a [result]: match it at startup. *)
let registry program = P.Registry.make [P.Program.Program program]

let make runner program image =
  match P.run runner P.Scope.ambient (P.invoke ~stdin:image program 640 Png true) with
  | Ok result -> Ok result.stdout
  | Error error -> Error (P.Error.code error)
```

This starts the program with the arguments `--width=640`, `--format=png` and
`--strip`. The type of `P.invoke program` follows from the template, here
`int -> format -> bool -> invocation`, so a missing or wrong value does not
compile. `run` accepts only the registered declaration itself: another one with
the same name is `program_unknown`.

`declare` refuses values outside these bounds.

| Field | Rule |
| --- | --- |
| `name` | 1 to 63 characters `a-z`, `0-9`, `-`; starts with a letter, does not end with `-`; unique in the registry |
| `argv0` | The first element that the program sees. By default the base name of the operator's file. No `/`, space or leading `-`, and not the name of a known shell, interpreter or launcher |
| `environment` | All of the program's environment: constants, at most 32 entries and 16 KiB. No name may start with `LD_` or `DYLD_`. **Nothing is inherited**, not even `PATH` |
| `accepted_exits` | Exit statuses that count as success. Default: 0 only |
| `effect_kind` | `Read_only` or `Effectful`. See [Effects](#errors-effects-and-repeats) |
| `max_stdin`, `max_stdout` | 0 to 16 MiB each |
| `max_stderr` | 0 to 64 KiB |
| `cpu_seconds` | 1 to 300 |
| `file_bytes` | The largest file that the program may write, 0 to 1 GiB |
| `open_files` | 8 to 256 |
| `address_space` | Whole MiB from 64 MiB to 8 GiB. **Linux only**: macOS refuses the setting, and the status then says `address_space_limit: false` |
| `idle_ms`, `total_ms` | 50 to 600000 |
| `max_concurrent` | 1 to 16 runs of this program at once |

A registry holds 1 to 64 programs. `Registry.make ~max_concurrent` is the cap of
all runs in the process, 1 to 64, by default 16. The largest outputs of that many
runs may be 256 MiB together, because they are held in memory.

`inspect --json` lists the declarations of an application that registers them
([discovery](discovery.md)): names, argument shapes, limits and effect, but no
text of a constant and no path.

### Arguments

| Part of a template | What the program gets |
| --- | --- |
| `literal "x"` | The constant |
| `flag "--strip"` | The name, or nothing, from a `bool` |
| `option "--width" value` | One element, `--width=640`. Only for `--name` options |
| `option_pair "-w" value` | Two elements, the name and the value. The value may not start with `-` |
| `positional value` | The value. It may start with `-` only after `terminator` |
| `terminator` | The element `--`. No flag, option or second terminator may follow |

A value is a bounded `int`, a `choice` from a fixed list, or a `text`:

| Text class | Accepts |
| --- | --- |
| `Word` | ASCII letters, digits, `_`, `-` and `.`; does not start with `.` |
| `Line` | Valid UTF-8 without `/ \ @ = : ~ \|` and characters that look like a slash or dot; does not start with `.` or `+` |
| `Unrestricted_line` | Valid UTF-8. It may name a file or a URL |

Every class refuses an empty value, control characters, bidirectional controls
and most invisible characters. A value that is only `-` is always refused. The
whole argument list is at most 64 elements and 64 KiB. Each value is one
argument, byte for byte: quotes, spaces, `$`, `;` and `*` have no meaning on the
way.

There is no type for a file argument. Data goes through standard input and
output. **Secrets belong in standard input only.** Other users of the machine can
usually read the arguments of a running program, for example with `ps`; on Linux
only a `/proc` mounted with `hidepid` prevents that. Other processes of the same
user can also read its environment.

### Review a declaration

The types keep a value in its place. They do not know what the program does with
it. Whoever writes or reviews a template has to know that program's grammar:

- Can a value reach a command, a script, a file name, a URL or a pattern? Many
  programs read `@file`, `file:...` or `%` in an ordinary option. `Line` allows
  `% , ; * [ ] { }`.
- Prefer `int` and `choice`, then `Word`. Declare `Unrestricted_line` only when
  the program treats the value as plain text.
- Does the program take the `--name=value` form, and does it stop at `--`? Do not
  put a constant option that takes a value directly before `terminator`: the
  program may read `--` as that value. This is not detected.
- Does the program start others, read configuration files or load plugins? They
  run with the same rights, and the operator's digest does not cover them.
- Is it `Read_only` in truth? The runner cannot check that. When in doubt,
  declare `Effectful`.
- A program that acts on its input must be able to tell a whole input from a cut
  one: when it is ended, or its application dies, it may see the end of its
  input early.

## Configure the operator side

Three settings, all or none. Anything else is `invalid_configuration` in the
demo commands. Without them every program is `not_configured`.

| Setting | Value |
| --- | --- |
| `FRAMEWORK_PROCESS_GUARD` | Absolute path of the installed `lib/framework-process/framework-process-guard` |
| `FRAMEWORK_PROCESS_WORK_DIRECTORY` | Absolute path of a directory of the serving user with mode 0700, for the private copy of the guard |
| `FRAMEWORK_PROCESS_PROGRAM_FILE` | Absolute path of the program file |

The program file names the executable of each program and its SHA-256:

```
framework.process.programs.v1
program=archive path=/opt/app/bin/archive sha256=LOWERCASE_HEX
program=thumbnail path=/opt/app/bin/thumbnail sha256=LOWERCASE_HEX
```

- Lines are in ascending byte order of the name, each ends with a newline, and
  there are at most 64. No comments, empty lines or spaces in a path. Every name
  must be registered. Any error disables **every** program
  (`program_file_invalid`). A registered program without a line is
  `not_configured`.
- The program file must belong to the serving user, with one link and no write
  permission for group or others.
- Each program must be a native executable (ELF on Linux, Mach-O on macOS), so a
  script is refused, with or without `#!`. It must belong to root or the serving
  user, have one link and no write permission for group or others, not be setuid
  or setgid, and be at most 256 MiB. No path may contain a symlink, and every
  parent directory must be protected from other users. Some packaged programs
  break these rules, for example by hard links or a symlink in the path: install
  a separate copy.
- Known shells, interpreters and launchers, such as `sh`, `python3`, `env`,
  `sudo`, `find` or `tar`, are refused by name. This only catches mistakes: a
  copy under another name passes. The real controls are the review and the
  digest.

**Install program files owned by root**, not by the user that runs the service.
The digest is checked once, at startup. Before each run only the identity, size
and times of the file are compared. That does not find a write through a memory
mapping that was opened before the check, a write after the clock was turned
back, or one on a network file system whose server clock is more than 1 s
behind. Only someone who may write the file can do any of this, so after startup
its owner is trusted.

The digest covers the program file only, not the libraries, plugins or
configuration that it loads.

**A changed file is not picked up.** Any difference, also an upgrade by rename,
disables that program (`program_disabled:changed`) until the next start. A
difference in the guard's copy or its working directory disables every program
(`program_disabled:guard_refused`). To upgrade a program, change its file and
its digest and restart the process.

Startup reads and hashes every program file. That takes some seconds for each
GiB, and one file holds the calling domain while it is hashed. For files that
changed less than a second ago startup waits, about 1 s in all.

`process:status --json` in the demo shows the state of each program without
starting one ([discovery](discovery.md#process-commands)).

Reviewed bootstrap code starts the runner with
`Framework_process_bootstrap.with_runner`; ordinary application code cannot name
it, nor `Eio.Process`, `Unix` launchers or `Sys.command`. (The policy checker
accepts `Framework_process` itself with a reviewed
`--allow-root Framework_process`.) The runner's `on_end` is the
place to log runs: it gets one record for each run that started, with the
program's name, a fixed outcome code and the cleanup state. It must not block.

**A run needs 14 free file descriptors, and 15 with Eio's io_uring backend.** That was
measured on macOS and ARM64 Linux; the tests print the number and do not fix it. The
application also keeps one open for each enabled program. At the default cap of
16 runs that is up to 240, at the largest one up to 960: raise the limit of open files of the service to match.

## Production

`Scope.ambient` admits every program in development and test and none in
production (`grant_required`). An unset `FRAMEWORK_ENV` is production. A
production run happens inside a reviewed command, with `--force` and a single-use
`external` operator grant whose signed arguments name the programs with
`--program`. The scope is checked at admission and again just before the start.
Today only `process:check` in `framework-demo` has this. HTTP handlers, queue
jobs, generated applications and `framework-scheduler` cannot run a program in
production.

**A grant names programs. It does not bind their path or digest.** Both come from
the program file that the environment of the granted command names. Whoever
controls that environment decides which file a granted name runs, and the audit
entry does not show it ([grants](grants.md#limits)).

Production is refused:

- on macOS, and on a Linux system without child subreapers or without the
  kernel's list of a process's children in `/proc`
  (`containment_unavailable`);
- when the application runs as root (`guard_refused`), because then a program
  could reach the guard's descriptors.

The Linux runs so far were on ARM64. Nothing was built or run on Intel or AMD
processors.

## A run

Each run has its own small helper process, the *guard*. The guard starts the
program in a new session without a terminal, in an empty read-only directory,
with only descriptors 0, 1 and 2, default signal handling and the declared
limits. When the program ends, or when it has to be stopped, the
guard kills whatever the program started and is still there, and reports.
On Linux that is every descendant, also one that left the program's session. On
macOS it is only the program's process group.

A run returns `Ok` only when the program ended by itself with an accepted status,
both outputs are complete and within their limits, nothing was left running and
the cleanup is confirmed: `Tree_clean` on Linux, `Group_clean` on macOS. Treat
both outputs as untrusted data.

- **Slots.** There is no queue: without a free slot a run is `overloaded` at
  once.
- **`idle_ms`** is the longest time in which the runner reads no byte from an
  output and can put no more input into the program's pipe. The runner does not
  see the program read: while input is left to send, a slow reader shows progress
  only in steps of 4 KiB, and once the rest of the input is in the pipe, up to
  64 KiB, reading it shows none. So `idle_ms` must be longer than the longest time
  in which the program writes nothing, also while it works on its last 64 KiB of
  input. **`total_ms`** counts from the start and is strict.
- **An answer can come later than the limits.** Before the start a run may wait
  5 s for its guard. Afterwards the cleanup has up to 5 s. If the guard itself
  hangs, the answer comes up to 7.5 s after the limit. When the application holds
  the domain or floods it with timers, some of these waits take 2 s to 4 s more,
  and two waits for the kernel have no bound; `framework_process.mli` has the
  details.
- **Do not flood Eio with timers.** While a timer of the application is always
  due, Eio looks at no pipe. The runner still stops the program on time, but with
  the io_uring backend (Linux) the answer, and with it the slot, comes only when
  the flood ends. A flood that hides the guard's answer for too long turns the run
  into `cleanup_unconfirmed`, which disables the program. Two bounds count: about
  9 s after a stop, and about 3 s, also without a stop, when the flood begins
  between the end of the guard's report and its exit.
- **Cancellation.** The run is stopped and cleaned up first, then the caller gets
  Eio's cancellation exception, without an outcome. Only the `on_end` record
  says what became of the program. No record means that the run was cancelled
  before its start: nothing ran, and a repeat is safe. A program that was stopped
  by the cancellation is `cancelled` there when it is `Read_only` and
  `outcome_unknown` when it is `Effectful`. One that had already ended, or had
  reached a limit, has its [ordinary code](#errors-effects-and-repeats), and
  `cleanup_unconfirmed` goes before all of these.
- **The end of the application**, also by `SIGKILL`, makes the guard end the
  program and what it started.

## Errors, effects and repeats

**Nothing is ever repeated automatically.** `Error.code` gives one fixed text per
error. No argument, input, output or path appears in it.

| Code | Meaning | Effect of this run | Repeat |
| --- | --- | --- | --- |
| `program_unknown` | The declaration is not in the runner's registry | None | Safe, but fails again: correct the code |
| `program_disabled:<reason>` | See below | None | Safe, but fails until the next start |
| `overloaded` | No free slot | None | Safe, later |
| `argument_refused`, `input_too_large` | A value breaks its type, or the input its limit | None | Safe, but the same values fail again |
| `grant_required`, `grant_refused` | Production run without a grant; program not in the grant, or grant expired | None | Safe, with a new grant |
| `guard_broken` | The guard could not be started or was not ready, or the system refused a check, for example without a free descriptor | None | Safe. If it stays, look at limits and load |
| `start_failed` | The program file could not be executed or a limit not be set | None: the program never ran | Safe, but usually fails again |
| `exit_refused`, `signaled`, `timeout:idle`, `timeout:total`, `output_too_large`, `left_children` | A `Read_only` program ran and failed in this way; the cleanup is confirmed | It ran, wholly or in part | As safe as `Read_only` is true |
| `outcome_unknown` | An `Effectful` program started and did not end well, for any of the reasons in the row above. Also any program that was stopped because the runner ended | **Possible**, wholly or in part | **Not safe.** Check the effect first |
| `cleanup_unconfirmed` | The runner does not know how the run ended, and a process of it may still be running. Takes precedence over every other code | **Possible, and may still go on** | **Not safe.** The program is disabled until the next start. Look for its processes first |

- `exit_refused` carries the status in `Exit_refused n`; the code does not show
  it. An `Effectful` program never tells more than `outcome_unknown`, because
  no such failure shows that nothing happened.
- `left_children`: the program ended with an accepted status while something that
  it had started was still running. That was ended.
- After `cleanup_unconfirmed` the run also keeps its slot.
- The runner cannot know what the program did. An `Ok` means only that it ended
  as declared.

| `program_disabled` reason | Meaning |
| --- | --- |
| `not_configured` | No settings, or no line for the program |
| `program_file_invalid` | The program file cannot be read, is not protected or is malformed. Disables every program |
| `path_refused` | The program's file is missing or breaks a rule for owner, mode, links, size or parent directories |
| `not_native` | It is no native executable |
| `name_refused` | Its base name is a known shell, interpreter or launcher |
| `digest_mismatch` | Its SHA-256 is another one |
| `changed` | It is not the file that was checked at startup, or its change time was too recent or in the future then |
| `guard_refused` | The guard or its directories are not as they should be, production runs as root, or the runner has ended. Disables every program |
| `containment_unavailable` | This system cannot end a whole process tree. Disables every program |
| `cleanup_unconfirmed` | An **earlier** run ended that way. This run did nothing |

## Cost

Each run starts two processes, the guard and the program, and checks the files
again. Measured with a program that only writes the time and ends; the control
starts the same program without the runner:

| Release build | At once | Run, control p50 ms | Run, runner p50 / p95 ms | Runner, runs per s |
|---|---|---|---|---|
| Linux, posix | 1 | 0.24 | 0.59 / 0.71 | 1644.8 |
| Linux, posix | 16 | 1.74 | 6.42 / 7.4 | 2495.6 |
| Linux, posix | 64 | 8.12 | 26.58 / 31.28 | 2386.4 |
| Linux, io_uring | 1 | 0.28 | 0.56 / 0.67 | 1741.7 |
| Linux, io_uring | 16 | 2.1 | 6.19 / 8.42 | 2469.6 |
| Linux, io_uring | 64 | 10.27 | 30.22 / 49.76 | 2002.1 |
| macOS, posix | 1 | 1.36 | 2.9 / 3.07 | 342.7 |
| macOS, posix | 16 | 5.89 | 12.72 / 14.88 | 1248.4 |
| macOS, posix | 64 | 23.62 | 53.92 / 62.12 | 1190.9 |

Linux is an ARM64 container with 3 processors, macOS an Apple M4 with 10. The Mac
was not idle (load average 4.7 before the run). These are local figures and
not capacity promises; the
[evidence record](verification/outbound-02-2026-12-26.md#measurements) has the
full table. All runs of one application share the domain that calls them, so with
many at once each one takes longer. Measure on your own machine, with nothing
else running:

```
dune build @test/process/measure --force
dune build --profile release @test/process/measure --force
```

The first lines of `test/process/measure.py` explain the output. The rows with
`"way": "bare"` are the control.

## Limits

- **Not a sandbox.** The program has the files, the network and the rights of the
  application's user. It can read what that user can read, and it can kill the
  guard. That is reported as `cleanup_unconfirmed`, but what the program had
  started may then survive.
- **Work handed to another service**, such as cron, a user service manager or a
  container daemon, is outside the process tree. It is neither seen nor ended.
- **Resource limits are per process, not for the whole tree**, and the number of
  processes is not limited. A program that forks faster than it can be killed
  ends as `cleanup_unconfirmed`. Set a process limit on the service, such as
  systemd's `TasksMax` or the cgroup's `pids.max`.
- **A Linux process in uninterruptible sleep** cannot be killed at once. That is
  `cleanup_unconfirmed` too.
- **On macOS** a program that changes its session or process group escapes the
  cleanup, and `Group_clean` does not say otherwise. The path is executed there
  and not the checked file, the address space is not limited, and a program can
  ignore the CPU limit.
- **A reviewed program can still read an argument in a dangerous way.** The
  template's author must know its grammar.
- On Linux the program cannot gain rights through setuid or setgid files. A
  program that needs such a helper, for example Postfix's `sendmail`, does not
  work here.
- Core dumps are limited to one byte. That the limit is set is tested; what a
  system's core handler makes of it is not.
- Input and outputs are held in memory; there is no streaming. No terminal, no
  pipelines, no long-running services, no file arguments, no other user.
- When the application is killed, the private directory `fw-process-guard-*` can
  stay in the work directory. It holds no secrets and is never reused. Remove it
  when no process uses the runner.

# outbound-02: reviewed process runner — design

Date: 2026-12-25. Status: revised after an independent review (FAIL: 1 Critical, 13 Important, 12 Minor), before the implementation plan.
Acceptance item: `outbound-02` (config/laravel-acceptance.json): "Allow reviewed executables through typed argument, environment, output and timeout policies. Test failures, quoting, cancellation, child-tree cleanup and rejection of unchecked shell or arbitrary executable use."
Governing documents: AGENTS.md; docs/superpowers/specs/2026-12-03-ocaml-framework-security-contract.md (lines 34, 50, 112, 114, 122); docs/grants.md (`external` class); the [outbound-01 design](2026-12-20-outbound-01-http-client-design.md), whose startup, scope and grant patterns are reused.

This design makes no Laravel parity or production-readiness claim. The user asked on 2026-12-25 for design choices to be made without further questions, so every decision below is a **controller decision**, not a user decision.

## 1. Decisions

| # | Question | Decision and reason |
|---|---|---|
| P1 | What may run | Only a program compiled into the application, registered explicitly, and mapped by the operator to an absolute path and SHA-256. There is no command string and no shell. |
| P2 | Arguments | A typed argument template per program. The caller supplies OCaml values of the declared types, never an argv list. |
| P3 | Child tree | A small reviewed C supervisor (the *guard*) per run. Eio 1.6 can create a process group (`Eio_unix.Process.spawn_unix ?pgid`), but its release hook signals only the direct child, so grandchildren would survive. |
| P4 | Linux and macOS | Linux: the guard is a child subreaper and kills its own children until none is left, so a descendant that leaves the group is still found. macOS has no equivalent: only the process group is killed. Production is refused where the subreaper or the kernel's list of children is missing (`containment_unavailable`). |
| P5 | Scripts and shells | Only a native ELF (Linux) or Mach-O (macOS) file is accepted, so scripts are refused with or without `#!`. Known shell, interpreter and launcher names are refused too. The name list is defence in depth, not proof: the real control is the review of the declaration and the operator's digest. |
| P6 | Environment | Compiled fixed values only. Nothing is inherited, and there is no secret type: secrets go through standard input, never argv or environment, which other processes of the same user can read. |
| P7 | Failed runs | No automatic retry. The table in section 4 says what a failure tells the caller; for an `Effectful` program it never suggests that nothing happened once the run started. |
| P8 | Production | The `external` grant class, single use, naming the programs, consumed by one command run, as in outbound-01 (D7, S3). HTTP handlers and queue jobs get no production scope in this milestone. |
| P9 | Existing launchers | The outbound, web server, WAL and mail helpers keep their own reviewed launch code. `mail-01` cannot simply move `sendmail` here: the guard sets `no_new_privs`, and Postfix submits mail through a setgid program. `mail-01` must decide that in its own design. |

## 2. Components

- **`lib/process` (`framework-process`)** — public facade with explicit signatures: `Program`, `Args`, `Registry`, `Scope`, `Error`, `Result`, an abstract `runner` and `run`. Ordinary code can name only this. A *runner* is the started service: only the restricted bootstrap and the test seam create one.
- **`lib/process/internal`** — restricted engine: argument admission, limits, slots, spawn, status parsing.
- **`lib/process/grant`** — restricted production scope constructor for reviewed command registries.
- **`lib/process/testing`** — restricted test seam: a client from explicit test settings. Shared recording doubles are `outbound-03`.
- **`lib/process_guard`** — the native guard, its build script, digest and provenance record, and the restricted startup and bootstrap libraries. The custody checks (trusted ancestors, one link, owner, mode, no symlink, same file after open) are those of `framework_outbound_startup.ml`; the shared predicates move to one restricted library used by both rather than being copied again.

### 2.1 Program declaration

A declaration fixes: name (stable, unique); argument template; fixed environment; accepted exit statuses (default 0 only); effect (`Read_only` or `Effectful`); limits; timeouts; and maximum concurrent runs.

`run` accepts only the registered declaration itself, compared by identity (`==`) as in outbound-01. A second declaration with the same name is `Program_unknown`. The type system cannot prove that a `literal` is a constant, so a template built at request time is caught by this rule, not by its type.

| Limit | Range |
|---|---|
| Standard input, standard output | up to 16 MiB each |
| Standard error | up to 64 KiB |
| CPU time | 1 to 300 s |
| Largest written file | 0 to 1 GiB |
| Open files | 8 to 256 |
| Address space | 64 MiB to 8 GiB; Linux only, because macOS refuses the setting. The status report says so |
| Concurrent runs per program | 1 to 16 |
| Concurrent runs in the process | default 16, at most 64 |

Any other limit that cannot be set stops the start. Core dumps are disabled with a limit of 1, because 0 does not stop a Linux core handler that reads from a pipe.

**Timeouts:** idle and total, both required, from 50 ms to 10 minutes. Idle counts progress on input as well as output. Cleanup time is outside the total and has its own bound.

The environment holds declared constants only. Names starting with `LD_` or `DYLD_` are refused at declaration.

### 2.2 Typed arguments

`Args` builds a template whose OCaml type is the function the caller applies, for example `int -> format -> run`:

- `literal "--strip"`: a constant. `flag "--strip"`: present or absent from a `bool`.
- `option "--width" (int ~min:1 ~max:4096)`: one argv element, `--width=640`. For programs without the `=` form, `option_pair` emits two elements and refuses a value starting with `-`.
- `positional value`: refused if the value starts with `-`, unless the template has `terminator` (`--`) before it. A lone `-` is always refused, because many programs read it as standard input.
- Refused at declaration: an option after `terminator`, and a positional `int` whose range includes negative values without `terminator` before it.

Value types are bounded `int`, closed `choice` (OCaml value to fixed text), and text in one of three classes with a maximum length in bytes:

| Class | Accepts |
|---|---|
| `Word` | ASCII letters, digits, `_`, `-` and `.`, not starting with `.` |
| `Line` | valid UTF-8, except `/ \ @ = : ~`, and not starting with `.` |
| `Unrestricted_line` | valid UTF-8. The value may name a file or a URL, so the declaration needs a review of that program's grammar |

Every class refuses C0 and C1 control characters, DEL, bidirectional controls, and an empty value. The whole argv is at most 64 elements and 64 KiB. Values are separate `execve` elements, so quotes, spaces, `$`, `;` and globs have no special meaning. `argv[0]` is a compiled constant, by default the program's base name.

There is no file argument type. Data goes through standard input and output. A later item that needs files must add its own reviewed type.

### 2.3 Operator configuration

`FRAMEWORK_PROCESS_GUARD`, `FRAMEWORK_PROCESS_WORK_DIRECTORY` and `FRAMEWORK_PROCESS_PROGRAM_FILE` are set together or not at all. The program file has one line per program: name, absolute path, SHA-256. It has the custody rules and size limit of the outbound trust manifest and is read once at startup.

Each program file must have trusted ancestors and be a regular, singly linked, native executable, not a symbolic link, not writable by group or others, not setuid or setgid, not on the refused name list, and at most 256 MiB; its digest must match. A failure disables that program only, with a fixed reason. These rules refuse some packaged programs, for example ones installed with several hard links; the guide tells operators to install a separate copy.

Startup keeps a close-on-exec descriptor to each checked file. Before each run its device, inode, size, link count, modification time and change time are checked again. Any difference, including an upgrade by rename, disables the program until restart (`Program_disabled Changed`).

On Linux the guard executes that descriptor (`execveat`), so a path replaced after the check cannot be run. macOS cannot execute a descriptor, so the guard compares the path with the descriptor and executes the path; the window between the two is a development-only limit. No variant of `exec` that searches `PATH` or falls back to a shell is used.

The digest covers the executable file only, not the shared libraries, plugins or configuration it loads. Those belong to the operator's trusted installation.

### 2.4 The guard

One guard process per run, started from a verified private snapshot like the outbound helper.

**Setup.** The guard starts its own session, ignores `TERM`, `INT`, `HUP`, `QUIT` and `PIPE`, and closes every descriptor it was not given. On Linux it also becomes a child subreaper, sets `no_new_privs`, makes itself non-dumpable so that the program cannot open its descriptors through `/proc`, and checks that it can read its own list of children. It then writes one ready byte. The application sends nothing before that byte.

**Frame.** The guard reads one bounded, versioned frame: limits, deadline, argv and environment.

**Program.** It forks the program into a new session, which is also a new process group without a terminal, with default signal dispositions, an empty signal mask, the resource limits, the read-only working directory, and only descriptors 0, 1 and 2. On Linux the program is also told to die if the guard does. The guard closes its own copies of the three streams. Failure to execute is reported through a close-on-exec pipe, so it cannot be confused with an exit status.

**Stop.** The guard stops the run when the program exits, when it reads a stop byte or the end of the control stream, or at its own copy of the total deadline. The stop byte is needed because a descriptor copied into another child could keep the stream open.

**Cleanup.** The program is observed with `waitid(WNOWAIT)` and reaped last, so its number cannot be reused while its group is being killed. Each round kills the group and, on Linux, every other child of the guard, and reaps those children. On Linux the cleanup is complete when the dead program is the only child left, it has been reaped, and `waitpid` then answers `ECHILD`. A group signal is no proof there: it still succeeds while only the unreaped program is in the group. On macOS it is complete when the group has no live member. The bound for all rounds is 5 s (Amendment 4).

**Record.** It writes one fixed record: exit status, signal or execution failure, whether another child was found alive after the program ended, whether the guard's deadline or a requested stop ended the run, and one of `tree_clean` (Linux), `group_clean` (macOS) or `unconfirmed`. The ready byte uses the same descriptor, before the record. The application accepts it only if it is the sole record and the guard exits 0.

If the application dies, even by `SIGKILL`, the control stream ends and the guard kills the tree. The guard never handles program data.

The working directory is one empty directory made at startup with mode 0500 inside the private work directory, shared by all runs. Programs are not meant to write files, so nothing is deleted per run. At shutdown it is removed only if it is still empty; otherwise it is left and reported.

**Checked on Linux 6.8 (arm64) on 2026-12-25**, in throwaway containers as an ordinary user without capabilities, with Docker's default seccomp filter and without one. A group kill alone left all three detached fixtures running. The cleanup order above left none; 400 endless fork chains and 100 storms of up to 1024 processes, all still running when stopped, ended without a survivor in at most 0.037 s. A dumpable guard's status descriptor could be opened through `/proc`, a non-dumpable one's could not. A held close-on-exec descriptor could be executed. A program died with its guard, `no_new_privs` was inherited, and the CPU, address space and core settings were accepted and the first two enforced. Other kernels and x86-64 are not checked.

## 3. A run

1. **Admission**, before anything starts: program registered and enabled, scope admits it, arguments valid, input within its limit, a slot free (per program and process-wide; no queue, `Overloaded` at once).
2. **Guard:** the guard is spawned and its ready byte awaited for at most 5 s. All streams are real descriptors, because other flows make Eio add copying fibers (outbound-01 E9).
3. **Start:** the scope and the runner are checked again, then the frame is written. *The run has started when the first byte of the frame is written.*
4. **Exchange:** input is written and both outputs are read at the same time. A program may close its input early. The first byte over an output limit ends the run.
5. **End:** the record is read, then the outputs are drained for at most 0.5 s. If either is still open after that, some process outside the cleaned tree holds it, and the run is `Cleanup_unconfirmed`.

**Cancellation.** Eio's release hook kills only the guard, which would leave the program running. The switch that owns the guard is therefore protected from the caller's cancellation, and a separate cancellable wait tells the run to stop. Every wait inside the protected part has a bound. After a stop the application waits 7 s, which is longer than the guard's 5 s for cleanup plus its report, and only then kills the guard (Amendment 4).

A cancelled caller gets Eio's cancellation exception, after cleanup. An exception cannot carry the outcome, so every run that started also gives the runner's `on_end` observer one fixed record: program name, outcome code and cleanup state. That is how an unknown or unconfirmed outcome of a cancelled run is still seen.

After `Cleanup_unconfirmed` the program is disabled until restart (`Program_disabled Cleanup_unconfirmed`) and its slot is not given back, because something may still be running.

## 4. Results and errors

A result carries the accepted exit status, standard output, standard error, duration and the cleanup state (`Tree_clean` or `Group_clean`). Both outputs are untrusted data.

Errors are closed, with fixed codes and no text from the program:

| Error | When | `Effectful` program |
|---|---|---|
| `Program_unknown`, `Program_disabled of reason`, `Overloaded`, `Argument_refused`, `Input_too_large`, `Grant_required`, `Grant_refused` | Before the start | the same |
| `Guard_broken` | The guard failed before the start | the same |
| `Start_failed` | A valid record says the program could not be executed | the same |
| `Exit_refused of int`, `Signaled`, `Timeout of Idle \| Total`, `Output_too_large`, `Left_children` | After the start, cleanup confirmed | `Outcome_unknown` |
| `Cleanup_unconfirmed` | After the start: no single valid record, the guard was killed or did not exit 0, the record says `unconfirmed`, or an output stayed open | the same; it also means the outcome is unknown |

`Left_children` means that the program exited while a descendant was alive; the descendant was killed. `Cleanup_unconfirmed` takes precedence over every other cause. `Guard_broken` and `Start_failed` are the only failures after the spawn that mean nothing ran.

Argument values, input and output never appear in errors, logs, observer records or discovery output.

## 5. Production, discovery and boundaries

- `Scope.ambient` admits runs in development and test, and is `Grant_required` in production, including when `FRAMEWORK_ENV` is unset.
- A production command names its programs with `--program NAME`, given 1 to 16 times. `Cli_command.make_external_process` is a new constructor beside `make_external`, which accepts only outbound endpoints. A bad selection is refused as `invalid_process_selection` before any grant is read. Only a grant for exactly that command line admits the programs, and no run starts after it expires.
- `inspect` and `capabilities` list programs with their argument shape, limits and effect, never the operator's path. A registry with programs selects the next schema version of each, which contains everything the outbound version has; applications without programs keep their present version.
- docs/grants.md's list of source files that read the environment gains the new startup and bootstrap files, with its test.
- Demo commands: `process:check` runs a harmless program shipped with the demo, and `process:status` is an offline read.
- The policy checker keeps refusing `Eio.Process`, `Unix` launchers, `Sys.command` and the restricted libraries in ordinary code. Negative compilation tests cover each, including aliases.

## 6. Limits stated in the guide

- The guard is not a sandbox. The program runs as the same user, with that user's file and network access, and can kill the guard. That is reported as `Cleanup_unconfirmed`, but its descendants may then survive.
- Work handed to another service, such as cron, a user service manager or a container daemon, is outside the tree.
- Resource limits are per process, not for the whole tree. The number of processes is not limited: a program that forks faster than it can be killed ends as `Cleanup_unconfirmed`. Operators should set a process limit on the service (`TasksMax` or `pids.max`).
- A Linux process in uninterruptible sleep cannot be killed at once: this is also `Cleanup_unconfirmed`.
- On macOS a program that changes its own group or session escapes cleanup, and `Group_clean` does not claim otherwise. macOS is a development platform here.
- A reviewed program can still interpret an argument dangerously. The template author must know that program's grammar.

## 7. Tests

All tests use small local fixture programs, never a system tool whose version varies. Security tests are written and seen to fail first.

| Clause or control | Evidence |
|---|---|
| Typed arguments and quoting | An argv-echo fixture receives spaces, quotes, `$()`, backticks, `;`, globs and Unicode byte for byte; each text class refuses each excluded character; a lone `-` after `terminator`, option injection, NUL, control characters and oversize are refused before a start; wrong types fail to compile |
| Identity | A same-name declaration built at run time is `Program_unknown` |
| Environment | An environment-dump fixture sees exactly the declared values with `PATH`, `LD_PRELOAD`, `DYLD_*` and a sentinel secret planted in the parent |
| Output and input | Limits at the exact byte and one over, on both outputs; both outputs filled at once without deadlock; input closed early |
| Timeouts | Silent, slowly writing and `SIGTERM`-ignoring programs; a program that only reads slowly is not idle; a stopped guard |
| Resource limits | A fixture reaches each limit: CPU, written file, open files, address space (Linux) and core. A limit that cannot be set stops the start |
| Process state | A fixture reports signal mask and dispositions, session, terminal, working directory and mode, umask, and `no_new_privs` (Linux) |
| Capacity | `Overloaded` per program and process-wide; the slot kept after `Cleanup_unconfirmed` |
| Failures | Missing file, wrong digest, script with and without `#!`, shell name, setuid file, bad exit, signal, failed execution; a file replaced between the check and the execution |
| Guard | Wrong digest; ended by `TERM` and by `KILL` before and after the start; no, broken, second and forged record; an escaped process holding an output open |
| Outcomes | Every row of the table in section 4, for `Read_only` and `Effectful` |
| Cancellation | Before the start, during input and during output, by cancelling the calling fiber and by cancelling its parent switch; the observer record of a cancelled run; the control stream held open by another child; the application killed with `SIGKILL` |
| Child tree | Children, grandchildren, a fork race, a closed-stream background child; on Linux also `setsid` and double fork. Checked by process identity, not only by the status record |
| Descriptors | A descriptor-listing fixture sees 0, 1 and 2 only |
| Arbitrary executables and shells | Negative compilation, plus registration and startup refusals |
| Production | No grant, wrong program, expired and reused grant; a grant that expires between admission and start; no subreaper or list of children; schema-valid discovery output with programs, with endpoints, with both and with neither |
| Redaction | Sentinels in arguments, input and output appear in no error, log or discovery output |

Every task runs in development and release on macOS and on Linux in local containers. Each control named in this table is also a mutant: removing it must fail a test. The group kill is judged on macOS, because on Linux the child-by-child cleanup also covers the group. Start cost and throughput at the cap are measured.

## 8. Out of scope

Shells, pipelines, interactive or terminal programs, long-running daemons, file path arguments, running as another user, container or namespace isolation, streaming results to the caller, production scopes for HTTP handlers and jobs, and shared recording doubles (`outbound-03`). `storage-03` must decide in its own design whether image decoding needs stronger isolation and how it is admitted in production.

## 9. Review record

The independent review of the first draft (`7dca9c9d`) returned FAIL. All 26 findings were accepted, and none was argued away. The main changes:

- cancellation structure, observer record and time bounds (C1);
- order of killing and reaping, own-children cleanup and platform-specific states (I1, I2);
- guard signals, readiness, dumpability and record rules (I3, I4);
- changed files disable the program (I5), bounded draining (I6), one outcome table (I7), identity (I8), text classes (I9);
- the `sendmail` conflict recorded (I10); the per-run working directory replaced by one read-only directory, so nothing has to be deleted recursively (I11);
- named constructor, option, settings and codes (I12), and tests for every control (I13).

## Amendment 1 (2026-12-25): points settled after the second review

The re-review of `05550965` returned PASS with 14 Minor findings. Controller decisions:

- **N1, N2, N13** are corrected in section 2.4 above.
- **N3 Drain.** When the 0.5 s drain expires, the application does one last non-blocking read of each output. Only an output that then has neither data nor an end is judged open.
- **N4 Forged records.** On Linux a program of the same user may also reach the application's own descriptors through `/proc`. An added record can only turn a run into `Cleanup_unconfirmed`, never into a success. A service running as root, or with `CAP_SYS_PTRACE`, loses the non-dumpable protection: production refuses to start the runner as root.
- **N5 Capacity.** Slots kept after `Cleanup_unconfirmed` stay counted against the program, and at most one of them against the process-wide cap, because the program is disabled at the same time.
- **N6 Disabled reasons:** `Not_configured`, `Program_file_invalid`, `Path_refused`, `Not_native`, `Name_refused`, `Digest_mismatch`, `Guard_refused`, `Containment_unavailable`, `Changed`, `Cleanup_unconfirmed`. Containment is probed once at startup by a run of the guard.
- **N7 Working directory.** Before each run its owner, mode and emptiness are checked. A difference is `Guard_refused` and disables every program until restart.
- **N8 Descriptors and frame.** The program descriptor is passed as descriptor 5 and set close-on-exec again by the guard; control is 3 and the ready byte and record are 4. The environment is at most 32 entries and 16 KiB. The whole frame is at most 96 KiB. A stop byte or end of stream inside the frame ends the guard before the fork, without a record.
- **N9 Observer.** `on_end` is called once per started run, after cleanup and before `run` returns or raises, in the calling fiber and protected from cancellation. It must not block; an exception from it is counted and dropped.
- **N10 Arguments.** Option names match `-[A-Za-z0-9]` or `--[a-z0-9][a-z0-9-]*`. Only `--name` options take the `=` form. An `option_pair` whose `int` range includes negative values, and a `choice` whose text starts with `-` in a position that could be read as an option, are refused at declaration. U+2028 and U+2029 are control characters here. `Line` also refuses `|`.
- **N11** After setting its parent-death signal, the program checks that the guard is still its parent and otherwise exits before `execveat`.
- **N12 Tests** are added for `Changed`, the parent-death signal, a tampered working directory, a raising observer, and the exit codes and audit outcomes of `process:check`, which follow `outbound:check`.
- **N14** The refused names are `sh bash dash zsh ksh mksh fish csh tcsh ash busybox toybox env xargs nohup nice timeout setsid sudo su doas ssh perl python ruby node php lua tclsh awk gawk mawk sed find make git tar rsync`, with or without a trailing version. Declared output buffers are added up at registration: the largest sum over the process-wide cap may not exceed 256 MiB. A second-check refusal is an error before the start.
- **Start.** The run is marked started before the first write is attempted, and `Cleanup_unconfirmed` overrides `Start_failed`.

## Amendment 2 (2026-12-25): rules settled by the Task 2 review

Controller decisions:

- **Opaque invocations.** An `invocation` carries the caller's input and values, so ordinary code must not be able to read them back through polymorphic comparison, hashing, printing or serialization. The type is built like the outbound request, and tests cover both the input and the arguments.
- **Address space** is a whole number of MiB. Anything else is `Invalid_limits`, so no value is rounded.
- **Text classes.** Every class also refuses U+200B, U+2060 to U+2064, U+FEFF, tag characters (U+E0000 to U+E007F) and noncharacters. U+200C and U+200D stay allowed, because ordinary Persian, Indic and emoji text needs them. `Line` also refuses a leading `+` and the slash and dot look-alikes that the outbound path rules refuse. Other punctuation, such as `% , ; * [ ] { }`, stays allowed in `Line`: whether a program gives it a meaning is part of reviewing the declaration.
- **`argv0`.** Without a declared value it is the base name of the operator's path. A declared value is one base name of printable ASCII without `/`, spaces or a leading `-`, and the refused names of N14 apply to it, because a multi-call program chooses its behaviour from it.
- **A lone `-`** is allowed only as a compiled `literal`, never as a caller's value.
- **Impossible templates.** A template whose constants alone exceed the argv caps is refused at declaration.
- **Documented, not enforced:** a constant option directly before `terminator` may take the terminator as its value and then read the next value as an option. Choice keys must be plain, acyclic values.
- **Interface.** `invoke ?stdin program` takes the input first. `Registry.make` takes `?max_concurrent`, because the output sum is bounded over the process-wide cap.

## Amendment 3 (2026-12-25): points left by the Task 2 re-review

Controller decisions, done first in Task 4:

- **Unfinished calls.** `invoke ~stdin program` before its last argument is a closure, and hashing a closure can depend on what it holds. The input and the collected arguments are therefore kept in an opaque object inside it, so that a short secret cannot be guessed from the hash.
- **Refused names** also cover `nodejs rbash pwsh luajit gmake bsdtar`. A name is refused, ignoring letter case, when it equals a listed name or continues it with a digit, `.`, `-` or `_`, for example `python3.13t` and `python3-dbg`. This also refuses some harmless names; the operator can install such a program under another name.
- **Documentation.** The checker's refusal of `Marshal` is what stops serialization with closures. `compare` on these values has no meaningful order. Argument templates can be compared, hold only constants and must not hold secrets.

## Amendment 4 (2026-12-25): cleanup time and the guard's record

Controller decisions from the Task 3 reviews and Linux runs:

- **Cleanup time.** The guard has 5 s to end the tree, not 2 s, and the application waits 7 s after a stop, not 4 s. Measured on Linux 6.8 (arm64, 3 CPUs) with 40 busy processes on the host: against bursts of up to 1,024 processes, the 2 s limit gave `unconfirmed` in 1 of 312 runs, and the 5 s limit in none, the slowest taking 3.4 s. Without that load the same cleanup took at most about 33 ms. The time goes to processes that are already signalled and wait for a CPU to exit, so a longer pause between rounds does not help, and it lets a fast fork chain live longer. A host that is slower still gets `Cleanup_unconfirmed`, never a false success.
- **A byte after a whole frame** is a stop and gives a record. It cannot be told from a stop, so it is not a malformed frame.
- **`children`** means that a process of the tree was seen alive after the program had ended, or that a new one arrived while the guard looked. A process that outlives the program only until the guard looks, and that starts nothing, counts as ended with it: programs commonly leave such dead children, and nothing tells the two apart. More than 4,096 children count as `children` without a look at each.
- **Probe.** The caller judges it by exit status 0 together with the expected clean line. Some refusals write no line.
- **After SIGKILL of the guard** on Linux only the program itself is sure to end with it. Its descendants survive, as on macOS.

## Amendment 5 (2026-12-26): points left by the Task 4 review

Controller decisions, done first in Task 5:

- **Freshly changed files.** On Linux 6.8 a rewrite right after a check left every compared field unchanged in 3,989 of 4,000 tries, because change times move in steps of milliseconds. Startup therefore trusts a program file, and the guard's source, only when its change time is at least 1 s older than the start of its check. For younger files it waits, at most 1 s in all, and then checks from the beginning. A file whose change time is still too young, for example one in the future, is disabled as `Changed`. After that, a later ordinary write on a local file system gets a different change time. Amendment 6 states what this does not find.
- **One judged identity.** The recorded identity of a program is itself judged by the file rules, so a file that becomes setuid, writable or linked between two looks cannot be admitted.
- **The guard's copy** is checked by identity before each run. A difference is `Guard_refused` and disables every program until restart. A declared program runs as the same user, so this finds a replaced copy but is no sandbox (section 6).
- **Order at the end.** The held descriptors are closed only after the last run has ended, so that a number never names another file.
- **Startup time** has no fixed bound: it grows with the size of the program files. Cancellation is honoured between files, and the guide states the cost.

## Amendment 6 (2026-12-26): what the change check does not find

The digest is checked at startup. Before each run only the file's identity and times are compared, and these do not show every change:

- **A write through a memory mapping** that was opened before the check. Measured on Linux 6.8: on tmpfs neither the open nor the closed mapping changed any compared field, even 3 s later; on the container's overlay the change showed only once the mapping was closed.
- **A clock that is turned back**, or a network file system whose server clock is more than 1 s behind.

Only someone who may write the file can do any of this: its owner or root. So after startup the runner trusts the owner of each program file. The guide tells operators to install program files owned by root, not by the user that runs the service, and the interface and the trusted-modules row claim no more than this.

## Amendment 7 (2026-12-26): points settled by the Task 5 review

- **Could not look is not a difference.** When a check before a run fails because the system refuses to look, for example with no free descriptor, that run is refused with `Guard_broken` and nothing is disabled. Only a check that did look and found a difference disables a program (`Changed`) or all of them (`Guard_refused`). At startup the same failure refuses to start. No system error text or path leaves the framework in either case.
- **The runner ends during a run.** A run that has started and is stopped because its runner ends returns `Outcome_unknown` for both effects; `Cleanup_unconfirmed` still takes precedence.
- **A blocked domain** must not turn a healthy run into a failure where that can be avoided. As much of the frame as fits is written in the first call, so that the guard's 3 s for the rest of a frame rarely matter. Before an idle or total limit is declared, the engine looks once at what is ready: progress that had already happened counts for the idle limit. The total limit stays strict.
- **Waits without a bound of their own:** the system call that starts the guard, and the kernel's reaping of a guard that was killed. The interface states both, and that an answer after a limit can take the application's 7 s wait and the drain in addition.

## Amendment 8 (2026-12-26): points settled in Task 7

- `process:check` stops at the first run whose outcome or cleanup is unknown and starts no further program (*controller*). Its message names that program and the ones it did not start. This replaces the part of N12 that follows `outbound:check` there; exit codes and audit outcomes stay as they are.
- A run needs 14 free descriptors: one pipe of the engine's own shows that the scheduler has looked at descriptors before a late bound is judged.
- The core limit is tested by its value in the program and by a guard that refuses to start when it cannot set it. No test reaches the limit, because whether a core is written depends on the host. This row of section 7 is partly met (*controller*: accepted, and stated in the evidence).

## Amendment 9 (2026-12-26): looks on io_uring, and points settled in Task 8

- **Limits do not depend on a cancelled wait.** With io_uring, Eio ends a cancelled wait for a descriptor only when it handles completions, and due timers come before those. While the application's timers starve Eio, a look that gives up by cancelling its wait for the marker therefore does not end, and the idle limit came only with the end of the starvation (seen on Linux: the total limit ended the run instead). The time limit of a look must end a wait that needs no completion, such as one for a promise that another fiber of the run resolves; an outstanding wait for the marker is used again by the next look (*controller*).
- What has to be on time on both backends is the decision and the stop byte to the guard. The answer to the caller can come later on io_uring: it needs the cancelled reads to end, and so waits for the end of the starvation. The interfaces and the guide say this. The guard's own deadline does not depend on Eio.
- `process:check` also names the programs that ran before the one with the unknown outcome, each with its code. This completes Amendment 8.
- Until 8ef6ec29 the process tests dropped `EIO_BACKEND`. No Linux run of them before that commit counts as evidence for the posix backend.

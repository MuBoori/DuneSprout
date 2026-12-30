# Bounded multicore compute

Install the optional `framework-compute` package for reviewed CPU work in
an OCaml application. The ordinary facade accepts an injected pool, a typed
job identity and an input value. Reviewed startup links
`framework-compute.bootstrap` to declare kernels and open the pool. The
default web stack and its separate account crypto executor require no
changes.

For example, register an application-authored prime-counting kernel during
startup.

```ocaml
module B = Framework_compute_bootstrap
module C = Framework_compute

let startup domain_mgr application =
  let input = Option.get (B.integer ~min:2 ~max:5_000_000) in
  let output = Option.get (B.integer ~min:0 ~max:5_000_000) in
  let job =
    Result.get_ok (B.job ~name:"primes.count" ~input ~output Prime_kernel.count)
  in
  B.with_pool ~domain_mgr ~workers:2 ~max_waiting:4 [B.Job job] (fun pool ->
    application (C.run pool job))
```

The reviewed application can pass `pool` and `job` separately to ordinary
code. Registration binds the exact typed declaration. Another declaration
with the same name has no access to its slot. A registry accepts one to 32
distinct names. Names start with a lowercase ASCII letter and contain at
most 64 lowercase ASCII letters, digits, periods, underscores or hyphens.

Choose an integer range or immutable string byte bound independently for
each input and output. A string bound is between zero and 262,144 bytes.
Inputs must satisfy their bounds before admission. The worker checks its
result before delivery. The pool takes one to four worker domains, with
zero to 64 waiting positions. It admits at most `workers + max_waiting`
submitted jobs, including any that have reserved a worker position while
dispatch starts. Excess requests return `Busy` immediately. Invalid input
and unknown job identities produce typed errors. Worker exceptions report
`Worker_failed` without including the exception payload. Eio infrastructure failures propagate
through the startup or owning scope.

A live handle only accepts submissions on its owning Eio domain. Open a
long-lived pool during startup and lend it only to code allowed to consume
its budget. Each separately opened pool has its own admission budget. A caller
that is cancelled stops waiting immediately and propagates cancellation.
An admitted job's slot stays occupied until the service observes cancellation
before starting the kernel or the kernel returns. A caller deadline supplied
through Eio therefore bounds the wait for a result. Leaving the startup
callback closes admission and drains accepted work before joining the
domains. The running kernel is not interrupted. A kernel that never returns
prevents shutdown.

## Review the kernel at build time

Put each kernel in a separate library with a typed interface. Register the
module's top-level function once, from reviewed bootstrap. The example
library declares no application dependencies. Its linked executable
depends on a passing `framework-policy` check of both compiler artifacts.
The negative installation test modifies the source to use an ambient
effect and observes the executable build fail at the policy gate.

The pool sends only the registered kernel, its bounded typed value and an
internal cancellation flag to the executor. Callers submit no closures.
Pool, request, transaction and session handles cannot be passed as task
values or returned as results. The pool does not serialize code or data.
The process and heap are shared across domains. The compiler checks types,
and the artifact checker blocks its known restricted references and
unsafe declarations. Review must still establish that the registered
function has no I/O, mutable shared captures or ambient capabilities and
that its runtime, allocations and stack use are bounded over the declared
input. Output checks occur after computation. They cannot limit memory
consumed by the kernel. An arbitrary or untrusted kernel requires stronger
isolation and hard execution limits outside this package.

## Reproduce the example and lifecycle checks

```sh
opam exec --root .opam-root --switch . -- dune build --profile release \
  examples/compute/main.exe @test/compute/runtest
_build/default/examples/compute/main.exe 1 16 5000000
_build/default/examples/compute/main.exe 2 16 5000000
opam exec --root .opam-root --switch . -- python3 -B test/compute/check_install.py --profile release
```

The release example ran four alternating one- and two-worker pairs on
arm64 macOS 27.2 with OCaml 5.5.2. Each executable warmed one job per worker,
then counted primes up to 5,000,000 in sixteen independent submissions.
Every submission returned 348,513. Timing covers the measured submissions
including scheduler and GC costs. The one-worker wall time ranged from
333.9 to 588.4 ms and the two-worker wall time from 209.4 to 275.0 ms.
Process CPU time divided by wall time was 0.54–0.93 and 1.17–1.55
respectively. Other processes on the host were active during the samples.
The lifecycle test independently held two jobs at a barrier and observed
two distinct worker domain IDs before either could return. These
observations are local to the example workload and host.

The installed check builds the example against a disposable package prefix.
It also runs the lifecycle fixture in native and bytecode code paths and
checks closed handles, worker failures, typed limits, cross-domain
submissions, overflow admission, running and queued cancellation, and
normal and cancelled shutdown. Its lifecycle test uses controlled test-only
kernels with synchronization to observe those transitions.

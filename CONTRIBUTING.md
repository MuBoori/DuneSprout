# Contributing to the framework

This is a development preview of a full-stack web framework built with OCaml 5
and Eio. Interfaces can change. Read the [license and notices](THIRD_PARTY_NOTICES.md)
and [code of conduct](CODE_OF_CONDUCT.md) before sharing work.

For a suspected vulnerability, follow [private reporting](SECURITY.md).
For a regular bug, include a minimal example with synthetic data. For a
feature, describe the application you want to build and the smallest API
that would help. Check the [feature inventory](docs/laravel-parity.md) first.

## Run a first example

1. Follow [new checkout setup](docs/development.md#new-checkout) through
   dependency installation. Use a local switch with the pinned native
   dependencies. Keep the exported variables in your shell. On Linux set
   the documented library path before building.
2. From the repository root, build and inspect the demo offline.

   ```sh
   opam exec --root .opam-root --switch . -- dune build @all
   opam exec --root .opam-root --switch . -- dune exec framework-demo -- inspect --json
   opam exec --root .opam-root --switch . -- dune exec framework-demo -- capabilities --json
   ```

3. Start the loopback demo with an unused port.

   ```sh
   FRAMEWORK_ENV=development opam exec --root .opam-root --switch . -- dune exec framework-demo -- serve --port 8080
   ```

4. In a second terminal, run `curl -i http://127.0.0.1:8080/health`.
   Expect HTTP 200. Stop the demo with Ctrl-C. The health check needs
   no application database or credentials.

## Keep your commit email private

Use your own GitHub no-reply address for commits, merges and co-author
credits. Copy it from [GitHub email settings](https://github.com/settings/emails).
Enable **Keep my email addresses private** for web merges and **Block command
line pushes that expose my email**. Each contributor keeps their own identity.

In a full clone, replace the sample address with yours. Review the
[hook code](scripts/ci/commit_email.py) before installing it.

```sh
git config --local user.email '12345+your-login@users.noreply.github.com'
python3 scripts/ci/commit_email.py install
python3 scripts/ci/commit_email.py check HEAD
```

The installer copies the checks into this clone's Git hooks directory. It
refuses to overwrite different hooks. If you manage your own hooks, run
the history check on each outgoing tip before pushing. Check first because
a branch push makes commit metadata public before CI runs. Push your topic
branch and wait for **GitHub no-reply emails** before merging into main.

## Make a change

Start a topic branch from current main. For a first contribution, try a
documentation correction or a focused regression test. Use the public
`.mli` interfaces and compiled manifests to check behavior. Follow
[AGENTS.md](AGENTS.md) for repository rules, including AI-assisted work.
Review generated changes yourself and keep private inputs out of prompts.

- Reproduce a bug before changing behavior. Include a test that fails on
  the old revision. Keep warnings 8 and 74 fatal.
- Keep application code on typed facades. Declare public routes explicitly.
  Explain any new authority in the [trusted module inventory](config/trusted-modules.md).
  Include rejection tests for boundary changes.
- Follow the [database guide](docs/postgresql.md) for new migrations. Leave
  applied migrations unchanged. Never blindly retry an unknown commit.
- Document new dependencies, versions, source, license and effects on
  generated projects. Only submit material you have permission to share.

## Verify and submit

Run the relevant focused test first. See [continuous integration](docs/continuous-integration.md) for the clean Linux check. The full checks use disposable PostgreSQL
clusters. Keep production URLs, application roles and real records out of
the test environment.

```sh
opam exec --root .opam-root --switch . -- dune build @test/discovery
opam exec --root .opam-root --switch . -- dune build @all
opam exec --root .opam-root --switch . -- dune runtest --force
opam exec --root .opam-root --switch . -- dune build --profile release @all
opam exec --root .opam-root --switch . -- dune runtest --profile release --force
git diff --check
```

Follow the [account runbook](docs/accounts.md) for the extra browser and
installed checks on account changes. See [development](docs/development.md)
for opt-in platform checks. Never run live deployment commands for a PR.

Open a pull request against main. Explain the user-visible change, how you
verified it, and any checks you could not run. Include upgrade notes for
breaking changes. Remove personal paths, keys and raw diagnostic dumps from
examples. Keep unrelated formatting and refactors separate.

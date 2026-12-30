# View extension source compatibility

The release gate archives the first view-extension generator snapshot
`c120de65957d7042bc85151eb888eac5a5c5ccfe` and the candidate Git commit.
The archive-isolated rerun used candidate revision
`335f1e1ddc31f9da5808da8238597a04dd204641` on Darwin arm64 with OCaml
5.5.2, Dune 3.25.0, and the Eio POSIX backend. The framework-core sources
differ between the revisions. Both framework snapshots use package
version `0.1.0~dev`.

The installed historical starter generated an extension once. The test
authored its typed heading in that package and captured the complete
source tree, including its interface, marker, opam pin and build files.
Each independently staged kit built the same source tree, with normalized
path-and-file SHA-256
`631e36787061869d856034399f840049dda51282aecf5815f30854cc9905a075`.
The framework core, view and HTTP libraries came from each stage. The
candidate starter consumed the same authored extension source bytes.

Both applications rejected an unlinked extension reference and an
unapproved compiler dependency. After explicit registration and policy
approval, each installed native command rendered the extension as
escaped content through its loopback HTTP listener. Registration
preserved each starter's compiled manifest. Both binaries served their
frozen v1 CLI and v7 inspect contracts and validated their selected
inspect output.

Run the same gate with the approved native dependency prefixes set and
the pinned baseline available in local Git history:

```sh
EIO_BACKEND=posix opam exec --root .opam-root --switch . -- \
  python3 -B test/package_scaffold/check_compatibility.py
```

CI fetches history at checkout. The gate compares schema files and builds
packages from the two filtered commit archives. The archive-isolated rerun
passed with a deliberately corrupted candidate working-tree schema, broken
view Dune file, and untracked OCaml source. A separate fast Git fixture also
checks that staged changes are excluded alongside unstaged and untracked
changes. Builds use local Git objects, disposable prefixes and loopback HTTP.
The qualification is a source rebuild of one pure view extension
across the two recorded revisions. A tagged or published release pair,
compiled-artifact reuse, and independent extension families such as route,
migration and command packages need separate qualification.

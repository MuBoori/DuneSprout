# Optional local object storage

Add `framework-storage` for typed access to bounded binary objects. Reviewed
composition additionally links `framework-storage.bootstrap` and uses
`Framework_storage_bootstrap.with_root` to inject a preauthorized scope. The
default application has no storage dependency.

```ocaml
module Storage = Framework_storage

let save_note store =
  Result.bind (Storage.Key.of_string "notes/first.txt") (fun key ->
    Storage.create store key "example")
```

The bootstrap path is an absolute path to an existing local directory. Supply
a canonical path with no symlink components. The root and every directory
traversed below it must be owned by the effective process user with all group
and other permission bits clear. Provision private subdirectories separately.
Keep this directory tree under the reviewed storage account and keep its
topology stable during operations. The scope belongs to the domain that opens
it and closes when the bootstrap callback leaves. Keep credential and system
files outside these storage directories.

Keys contain one to eight slash-separated components. Every component starts
with a lowercase ASCII letter or digit, uses up to 63 characters, and can also
contain periods, hyphens or underscores after the first character. Application
keys cannot address hidden staging files. Paths are resolved relative to open
directory descriptors. The backend refuses symlinks in every component, avoids
waiting on FIFOs, and only reads private owner-owned regular files without a
second hard link. Passing a key confers access only within the supplied scope.
APFS usually ignores case, so there a foreign file `Foo` can be read with the
key `foo`.

An object that is being read may be replaced, moved or removed meanwhile. The
reader gets the old bytes, complete, or an error, and never a mixture. So a
read can still deliver an object after its removal has returned. A second hard
link or rights for others that are found at the end give `Unavailable`, and so
does every error of the system after the opening.

The promise of whole bytes holds as long as nobody changes an object in place,
which the store never does. Such a change by a foreign writer is usually
noticed by the size and the modification time and then gives `Unavailable`,
but not always: not when it restores the time, comes through a shared mapping,
or falls into the same step of the file system's clock as the time that was
read. Foreign writers are not allowed in the directory tree.

The configured object limit is 1 byte to 1 MiB. Reads return the bounded object
as bytes in a string. A scope allows at most 16 concurrent in-progress
operations. `create_stream` takes up to 256 nonempty chunks of at most 64 KiB.
A chunk that would cross the object limit aborts the staging write. Empty
objects are supported. The basic `with_root` adapter makes synchronous local calls on its calling
domain. Use `with_offload` in an Eio bootstrap to provision an offloaded
provider. It admits 1 to 16 configured operations with zero waiting slots.
Excess operations return `Busy`. The reservation covers filesystem work,
producer callbacks and cleanup. Filesystem calls run on Eio system threads.
The producer callback stays in its originating fiber. The per-provider limits
are part of the deployment's overall concurrency budget.

`with_caller` lends the provider to one originating fiber and revokes the
loan on return, exception or cancellation. A revoked or foreign-fiber
handle returns `Closed`. Use `framework-storage-handlers` to inject such a
caller into a declared HTTP route or queue binding. The resolver selects an
already authorized offloaded provider from the prepared HTTP guard or the
decoded queue input. A missing provider produces HTTP 503 or rejects the
job before application code runs. Each attempt gets its own borrowed scope.

Filesystem latency is not bounded by transfer size. A submitted system call
owns its descriptors until completion. Cancellation stops further staging
at the next checkpoint and cleanup retains the reservation until it finishes.
A handler deadline cannot preempt an in-flight filesystem call or its cleanup.
An already submitted exclusive rename may finish even if the enclosing request
is cancelled. Reconcile uncertain state by reopening the object before
another write.

Publication writes a private same-directory temporary file, synchronizes it,
then atomically renames it with an exclusive destination requirement.
A competing publication gets `Exists`. Symlink destinations are treated as
occupied and stay untouched. A successful result confirms the containing
directory was synchronized after publication.

Keep a store on a local file system. Network file systems (NFS, SMB) and FUSE
are not supported: there an error can say that nothing changed although the
change took place.

Synchronizing means `fsync` on Linux and `F_FULLFSYNC` on macOS, where `fsync`
leaves the bytes in the cache of the drive. A macOS file system that does not
support `F_FULLFSYNC` gets `fsync` instead, with that weaker guarantee. Any
other error is a failure. A file that cannot be written or synchronized is not
published, and the result is `Unavailable`, whatever the error was.

`Commit_unknown` means that the change took place, or may have, and that
nobody confirmed it as durable: the synchronization of the directory failed,
or the rename or unlink itself gave an error that does not surely mean that
nothing changed. Examples are an I/O error and an interruption. An error such
as a full or read-only file system is a refusal: nothing changed. Reopen the
object before repeating the operation. That shows what is visible, not what is
durable, so do nothing irreversible on the strength of it.

A staging file is named `.fw-store-` and 128 random bits in hexadecimal.
Without a working random source nothing is written and the result is
`Unavailable`. After a failure, removal of the staging file is attempted.
Power loss, forced process termination, a removal that fails, and an error of
the call that made the file can leave such files. They never stand in the way
of a later write, but they take space, and the storage scope does not remove
them. To remove them, stop every process that uses the storage, check that
none is left, list the files with `find ROOT -type f -name '.fw-store-*'`,
and delete those after a look at the list. While a process runs, such a file
can be a write in progress.

## Explicit removal authority

Only reviewed composition can lend a removal handle with
`Framework_storage_bootstrap.with_delete provider`. Give it to a callback
that is meant to remove objects. The optional `framework-storage.delete`
facade accepts this handle. An ordinary read/create handle and default HTTP
or queue binding carry no deletion authority. The deletion handle is bound
to its originating Eio fiber and revoked when its callback leaves. Removal
shares the provider's in-flight budget and uses the existing offload path.

`Framework_storage_delete.remove deletion key` removes the object at the
validated name from its private directory. Only private, owner-owned regular
files with one hard link are eligible. A symlink, directory, FIFO, or multiply
linked file is refused. An absent key returns `Not_found`.
Participating removers take a nonblocking exclusive lock on the parent
directory during selection and unlink. A competing removal on that directory
may return `Busy`. The exclusive publication path cannot overwrite an
occupied name. Keep the root and directory tree under the reviewed account
and prevent out-of-band mutations during use. The advisory lock coordinates
this adapter's removals. A storage directory is unsuitable if another
writer can bypass the adapter's restrictions.

The removal takes effect at unlink. This is a name-based operation. A key may
be recreated after unlink, and an older observation of the same name confers
no object-identity fence. Use `remove` only where authority covers the object
currently named by the key. Success requires parent-directory
synchronization. `Commit_unknown` has the same meaning as for a write: the
object was removed, or may have been. An error of a step before the unlink
changed nothing and is a refusal. Reinspect the key through a fresh scope
before another removal. As after a write, that shows what is visible and not
what is durable. A cancelled caller may leave after unlink has been issued
and must likewise reconcile the observed state. The installed fixture injects
an error in directory synchronization after a real unlink, observes
`Commit_unknown`, and independently confirms absence on Darwin.

The reviewed native boundary exposes only descriptor-relative open,
validation, random staging names, synchronization, exclusive publication,
restricted object unlink and staging cleanup. Darwin uses `renameatx_np` with
`RENAME_EXCL`. Linux uses `renameat2` with `RENAME_NOREPLACE`. A filesystem
without the required primitive returns a storage error. File transfer uses
OCaml's Unix APIs. An open, a read, a write or a synchronization that a
signal interrupts is tried again. Darwin qualification exercises real
offloaded local files, cancellation cleanup and independent native and
bytecode processes racing to publish and reopening the winner after both
writers exit. The fixture checks system-call synchronization and persistence
across reopen, without simulating loss of power. Linux runtime qualification
is pending.

The current interface provides local read, exclusive create and separately
authorized removal. Listing, metadata operations, replacement, move, copy, remote stores,
temporary URLs, and upload or image tooling remain open. The ordinary facade
exposes no native descriptor, ambient directory opener or bootstrap entry
point. [Installed local qualification](../test/local_storage/check_install.py) ·
[Installed handler qualification](../test/storage_handlers/check_install.py)

## Bounded multipart uploads

The [multipart parser benchmark](verification/benchmark-multipart-parser.md) reports CPU and allocation for three upload sizes and includes a reproducible comparison with the buffered path.

Reviewed account composition can opt in to one multipart file and one
`_token` field per POST. Build a `Framework_core.Multipart.policy` with the
exact file field name, `Utf8_text` format, and file byte limit. The current
format admits a nonempty `text/plain` part with a safe ASCII basename ending
in `.txt`. Its content must be valid UTF-8. C0 and C1 controls and DEL are
rejected, with tab, CR and LF allowed. The parser refuses duplicate or
unknown fields and headers, unsupported part types and outer content
encodings, malformed boundaries, and extra parts. A browser or client sends
`multipart/form-data` with one boundary parameter, ordinary CRLF framing and
exactly the two declared parts. To render the picker, pass the same policy
to `Framework_view.View.Form.multipart` and to the reviewed POST decoder.
Bind the form with the normal `named_action` for its declared POST route
and approve it through the session's protected GET. The multipart renderer
supplies the encoding and a required single-file picker. The field name and
file chooser hint come from the policy. The server independently verifies
the selected content and byte limit. Existing text and checkbox forms keep
their URL-encoded submission behavior.

`Multipart.decode_detailed` offers typed diagnostics for callers that already
have a bounded multipart body. A diagnostic marks the request envelope,
CSRF part or file field and carries a closed reason. The only string in
a file location is the field name from the reviewed policy. Unknown or
additional parts are request-level failures. Submitted names, filenames,
media values, token values and file bytes never appear in the diagnostic.
For example, a file with a wrong media type at the declared `document`
field reports `File "document"` with `Invalid_file_media`. A third part
reports `Part_limit` as soon as its boundary is seen. The decoder preserves
the two-part limit and does not inspect the extra part to refine the error.

`Multipart.decode` preserves the original coarse error categories.
`Multipart.Stream` applies the same parser to ordered slices and yields
an opaque upload only when finished. The installed storage handler fixture
builds both entry points against the public core interface in native and
bytecode modes.

Register a reviewed upload with `Contract.bind_linked_multipart` using the
same policy supplied during form preparation. On the exact registered
POST, the loopback listener enforces HTTP framing and feeds the multipart
parser incrementally for fixed-length and chunked bodies. The parser
retains the bounded file and token, a part header line and delimiter
matching state. It applies the smaller of 65,536 bytes and the policy file
limit plus 2,048 bytes to framing plus content. A nominal 65,536-byte file
limit still leaves less room for file bytes once the envelope is counted.

The listener requires the bound Origin and supported media before retaining
multipart parts. It completes HTTP framing under the original request
deadline before dispatch. An invalid multipart body is discarded within
that frame, and a framing failure closes the connection. The resulting
upload consumes the same one-shot input slot as the other browser body
formats. Rejected or interrupted body reads acquire no storage authority
and open no private staging. The qualified publication path is private.

In a reviewed protected browser route, `Account_service.Input.recipient_upload`
prepares a typed upload and the existing account change request. Invoke
`Account_service.Recipient.with_change` to verify the session pair and
submitted CSRF token before storage effects. Select both the private
provider and object key from reviewed application policy and verified owner
identity. `Framework_storage_handlers.create_upload` accepts the opaque
admitted upload and a separately selected storage key. The submitted
filename does not become a path. Keep the bounded provider private and
lend authority only inside the authorized callback.

The file is written in chunks to private staging and published once through
the normal storage operation. A competing publisher receives `Exists`.
Cancellation before final publication cleans up the staged object.
A later cancellation cannot undo an already published object, and
`Commit_unknown` retains its existing meaning. Account and filesystem
operations do not share a transaction. The qualified example checks fresh
owner authorization before opening staging. Revocation blocks later
requests and can race with an already admitted publication.

Run `dune build @test/multipart_upload/wire` with the repository's qualified
local dependencies and PostgreSQL binaries. The owned loopback test checks
the listener and route limits, separate authenticated accounts, forged CSRF,
malformed and interrupted bodies, private stage permissions and cleanup,
object limit and storage refusal, and competing promotion to one stable object.

Run `dune build @test/multipart_upload/browser` for the owned Chrome gate.
It selects actual files in a fresh profile and submits the rendered form
through the browser's native encoding. The test checks required selection,
server refusal of an empty file when browser validation is bypassed, wrong
format, malformed or oversized text, forged CSRF, a revoked session,
and exclusive publication of the original bytes. The same check participates
in `@test/account_browser`.

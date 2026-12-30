# Storage: order of work, and design of part 1 (local operations)

Status: revised after an independent design review; every Critical and Important finding of that review is taken. Base: outbound-03 as pushed.
*Controller* marks a decision taken without the user, who asked for that; where security is concerned the stricter option was chosen.

## 1. Order of work

| Part | Content | Items |
|---|---|---|
| 1 | Local operations: read streams, metadata, listing, copy, move, replace, created directories | storage-01 |
| 2 | Downloads: a streamed file response, temporary signed links to a stored object, private and public visibility | storage-01, storage-02 |
| 3 | Uploads: several files and fields, content types checked by content, streaming to staging, quotas | storage-02 |
| 4 | Images: decode, resize, crop and encode in an isolated program | storage-03 |
| 5 | Remote object storage over `framework-outbound`, tested with a local server | storage-01 |

Images come before remote storage, which can reach no public provider and no HTTP handler in production. How to isolate an image decoder is studied beside part 2, because `docs/processes.md` says that the program runner is no sandbox.

Known limits, so that nothing is promised:
- Remote storage accepts only servers with the post-quantum profile, and in production only a reviewed command with a grant may call. It need not share the type `Framework_storage.t`: a remote store has no atomic move and no exclusive directory lock.
- Parts 2 and 3 are not qualified for production until a listener is.

## 2. Goal of part 1, and what is out of scope

An application can do with a scoped local store what Laravel's local disk does, and keeps today's guarantees: no link is followed, no directory is used that was not reached from the root, no partial object is visible, nothing is overwritten unless the caller holds the authority for it, and authority is lent and revoked.

A foreign process of the same user that moves directories or changes objects in place is outside the guarantee, as today. **Written rule: the store itself never renames or removes a directory.**

Out of scope: content type, checksum, visibility, links, HTTP (part 2); quotas (part 3), for which the engine keeps one place where a change of size is known; explicit calls that create or remove a directory, removal of a tree, append, application locks, automatic removal of staging files (not planned).

## 3. Authorities

*Controller.* Each authority is lent separately, and none grows. `with_delete` was reviewed as the power to remove, so it does not gain the power to write.

| Library | Operations | Lent by |
|---|---|---|
| `framework-storage` (extended) | `read`, `create`, `create_stream`; new: `stat`, `with_reader`, `copy` | `with_caller` |
| `framework-storage.delete` (unchanged) | `remove` | `with_delete` |
| `framework-storage.replace` (new) | `replace`, `replace_stream`, `move` | `with_replace` (new) |
| `framework-storage.list` (new) | `list` | `with_list ?under` (new) |

`with_list ~under` lends a listing of one prefix only, so that a handler cannot show the names of another owner by leaving an argument out. The new loans are bound to domain and fiber and revoked like the present ones. The synchronous `with_root` offers none of delete, replace and list, as it offers no removal today. A route or job gets them when reviewed composition calls the loan in the handler's fiber.

## 4. Interfaces

```ocaml
(* Framework_storage.Key, new *)
val to_string : t -> string
val equal : t -> t -> bool
val compare : t -> t -> int                      (* component by component, in byte order *)
val basename : t -> string
val child : t -> string -> (t, error) result

(* Framework_storage, new *)
type stat = { bytes : int64; modified : float }  (* for display: no version and no identity *)
val stat : t -> Key.t -> (stat, error) result
val with_reader : t -> Key.t -> (stat -> (unit -> (string option, error) result) -> 'a) -> ('a, error) result
val copy : t -> source:Key.t -> destination:Key.t -> (unit, error) result

(* Framework_storage_replace *)
val replace : t -> Key.t -> string -> (unit, error) result
val replace_stream : t -> Key.t -> (unit -> (string option, error) result) -> (unit, error) result
val move : t -> source:Key.t -> destination:Key.t -> (unit, error) result

(* Framework_storage_list *)
type entry = Object of Key.t * stat | Directory of Key.t
type page = { entries : entry list; next : Key.t option; refused : int }
val list : t -> ?under:Key.t -> ?after:Key.t -> limit:int -> unit -> (page, error) result
```

No new error constructor (*controller*): the present ones cover every case, and a new one would break exhaustive matches in applications.

## 5. Semantics

### 5.1 Reading beside changes
For `read`, `stat`, `with_reader` and `copy`:
- An object that is open is read to its end although its name is replaced, moved or removed meanwhile. The reader gets the old bytes, complete, or an error, and never a mixture.
- After opening: a regular file, owned by the process user, no rights for others, readable by the owner, with a link count of 0 or 1. At the end: the same, with size and modification time (seconds and nanoseconds, compared natively) unchanged. The time of the last status change is not compared, because replace, move and remove change it.
- The look at the name before the opening only keeps other kinds (a FIFO, a device) from being opened. It is **not** compared with the opened file: every check is made on the descriptor. A link count of 0 means that the object was replaced or removed after it was opened, and it is read to its end. So there is nothing to try again. `Forbidden` stays for links, other kinds, two or more links, and rights.
- Every error of the system after the opening is `Unavailable`, whatever its number (*controller*).
- The promise of whole bytes holds as long as nobody changes an object in place, which the store never does. Such a change by a foreign writer is usually noticed, but not always: not when it restores the time, comes through a shared mapping, or falls into the same step of the file system's clock as the time that was read. Foreign writers are already forbidden.

This also corrects the present `read`, which fails in these cases today, sometimes with `Forbidden`.

### 5.2 `with_reader`
- `next` gives nonempty chunks of at most 64 KiB, in total never more than `stat.bytes`, and then `Ok None`, which comes only after the check at the end and one more read that shows no growth. `Ok None` and every error are sticky.
- `next` belongs to the domain that called `with_reader`, and with the offloaded provider to its fiber. It has an open flag and an in-progress flag; anyone else, and anyone later, gets `Closed`. The descriptor closes only when no read is in progress, so a late read can never reach a number that was given out again.
- If the last `next` gave an error, `with_reader` gives that error whatever `use` returned. Stopping early after good chunks is `Ok`.
- If `use` raises or is cancelled, descriptor and slot are released and the exception goes on.
- The slot is held until `use` ends. A call of the same store inside `use` takes a second one, so with `max_inflight` 1 it gives `Busy` and does not hang.
- The guide says that `with_reader` has to run under a deadline: a few slow consumers could otherwise hold every slot. A budget of its own for streams at a client's pace is decided in part 2, before any download uses this.

### 5.3 Size
- *Controller.* The limit of a store may be up to 64 MiB. `read`, `create` and `replace`, which hold a whole object in memory, stay at 1 MiB whatever the store allows (`Too_large`). A stream has at most 16,384 chunks of at most 64 KiB.
- An object above the limit of the store (a limit that was lowered) can be seen, listed, moved and removed; `read`, `with_reader` and `copy` give `Too_large`.
- Worst case on disk, for the guide: `max_inflight` times the limit for staging, and what crashes leave.

### 5.4 Synchronizing
One native function for files and directories: `fsync` on Linux; on macOS `F_FULLFSYNC`, and `fsync` where the file system refuses that, which the guide says. `EINTR` is tried again for open, read, write and synchronize.

`Commit_unknown` means that the change took place, or may have, and that nobody confirmed it as durable. Looking again shows what is **visible**, not what is durable. The guide says: do nothing irreversible on the strength of that look.

*Controller, after the review of Task 1.* The system call that makes or ends a name (rename, unlink) can report an error although it took place. Only errors that surely mean that nothing changed are a refusal: `EEXIST`, `ENOENT`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY`, `EXDEV`, `EACCES`, `EPERM`, `EROFS`, `ENOSPC`, `EDQUOT`, `EMLINK`, `ENAMETOOLONG`, `ELOOP`, `EINVAL`, `ENOSYS`, `ENOTSUP`, `EOPNOTSUPP`, `EBUSY`, `ENOMEM`, `EBADF` and `EFAULT`. Every other error of that call, `EIO` and `EINTR` among them, is `Commit_unknown`. The native code tells this error apart from one of the steps before it (open, lock, check), which changed nothing. Each new operation uses this one list.

The list is sure only on local file systems. On NFS, SMB and FUSE a repeated request or the server itself can give one of these errors after the change took place. *Controller:* such file systems are not supported for a store, and the guide says so.

An error of writing or synchronizing the staged file is always `Unavailable`, whatever its number: it says nothing about the key or its rights. So no `EACCES` there becomes `Forbidden`, and no `ENOENT` becomes `Not_found`.

### 5.5 Staging
A staging name has 128 random bits. What crashes leave can then never make a create `Busy`. Removal of a staging file after a failure is attempted, and the guide gives a procedure to remove leftovers while the application is stopped.

### 5.6 The lock
*Every operation that ends what a name stands for (remove, replace, the source side of move) holds the exclusive lock of that name's directory from its check to its system call. Exclusive publication needs no lock, because it can never end an existing name.*

The lock covers a directory, not a key. Replace, move and remove try for it for at most 100 ms and then give `Busy`. That can still happen when several processes change one directory without a pause (section 9), so callers have to expect it. No operation holds two locks, so none can wait for another in a circle. The lock binds only this adapter.

### 5.7 Copy
Source equal to destination is decided first, without a system call: `Not_found` when the source is absent, else `Exists`. Otherwise one operation and one slot: open the source, stage, copy in pieces of 64 KiB, check the source at the end as in 5.1, synchronize, publish exclusively. The copy has a new time.

### 5.8 Replace
Stages and synchronizes as `create` does. Under the lock an occupied name must be a private regular file with one link (else `Forbidden`), and one atomic rename puts the new object there. An absent name is published exclusively; if a name appears meanwhile, the check starts again, a bounded number of times. The last of two writers wins: this is no compare-and-set, and the guide says so.

### 5.9 Move
- The same name is decided first, as in 5.7, because macOS reports success for such a rename and Linux reports that the name exists.
- Under the lock of the source's directory, the source is checked as removal does it, and one exclusive rename with two directory descriptors moves it. An occupied destination gives `Exists` and changes nothing. Another file system, or one without the exclusive rename, gives `Unavailable`; there is no fallback.
- The destination's directory is synchronized first. If that fails, the source's is **not** synchronized, because that could make the disappearance durable without the arrival; the result is `Commit_unknown`. One directory for both needs one lock and one synchronization.
- After a crash the old or the new state is found only where such a rename is one journal transaction. The guide names the file systems that were tested and says that others are not.

### 5.10 Listing
- One directory, not recursive, in byte order of the names. `limit` is 1 to 1,000.
- `under` is a directory. An object, or a directory with other rights: `Forbidden`. Absent: `Not_found`. With 8 components, below which no key exists: `Invalid_key`. With a loan for a prefix, a missing `under` means that prefix, and one outside it is `Forbidden`.
- `after` is a direct child of `under`, or of the root; otherwise `Invalid_key`. It need not exist any more.
- `next` is the last **shown** key, and is given only if another shown entry follows. It never names a refused entry.
- Names that are no key are not shown, and neither is a directory at depth 8. Something with a valid name that the store would refuse is not shown but counted in `refused`, only within the range of this page.
- At most 100,000 names are read in one call, everything but `.` and `..` counted; above that `Too_large`. Only the `limit + 1` smallest names after `after` are kept, so memory depends on the page. Every page reads the whole directory again.
- Each entry is looked at with one `fstatat` that follows no link; objects are not opened. The directory is closed and native memory freed before OCaml values are allocated. A name seen twice is shown once.
- A listing is no snapshot. An entry can be missed on some file systems although it exists all the time, so a listing is no proof of absence. The guide forbids cleaning up on that ground.

### 5.11 Created directories
- *Controller.* `with_root` and `with_offload` get `?directories:[`Existing | `Create]`, by default `Existing`, which is today's behaviour.
- With `Create`, the operations that publish stage in the deepest directory that exists. Missing parents are made with mode 0700 only after the producer has ended and the staged file is synchronized, and for copy and move only after the source was checked. So a refused, cancelled or oversized upload leaves no directory.
- Each made directory is synchronized in its parent before it is used, and also when a competitor made it first. If that fails: `Unavailable`, and nothing is published. For directories that were there before, the store relies on ordered metadata journals; the guide says so.
- A failure after the directories were made can leave them empty.

### 5.12 The root and its ancestors
*Controller.* The opener applies the predicate of `Framework_custody` for trusted directories to every ancestor, by `fstat` on the descriptor that it opened: owner root or the process user, not writable for others, the sticky bit accepted only when root owns the directory. Reason: with a looser ancestor another user can direct the store to another private directory of the same user, or make it fail. The root itself must already be private.

This refuses setups that work today: external volumes on macOS with mode 0775, Homebrew's `var`, home projects with umask 002, and some container volumes. The guide lists them with the repair.

On macOS a directory below or at the root with an access control list that allows anything is refused as well (*controller*), because such a list can make objects readable for others although their mode says 0600.

### 5.13 Cancellation and the end of a scope
As today: the runner checks between steps, a system call that has begun ends, removal of staging is attempted, and `Closed` is given when the scope has ended.

## 6. Native code
One component in each name and the present copying rules. New: exclusive rename with two descriptors; replacing rename and exclusive move, each under the lock with its check; `mkdirat`; bounded reading of names; one synchronize function; random staging names from `getentropy`; the check of access control lists on macOS. On Linux `renameat2` is called through the C library where that has it, so that the fault shims can stand in front of it. No new library.

## 7. Tests
Regressions are recorded failing first, or as guards where they already pass.

- Reading beside replace, move and remove, over many thousand reads: old or new bytes, complete, and no error. A change in place: `Unavailable`.
- Links, FIFOs, sockets, second hard links and foreign rights at source, destination, parent and listed entry.
- A parent moved away with a link put in its place, for each writing operation: the object lands in the directory that was opened, and nothing is written behind the link.
- Faults: no space, I/O error, a failed synchronization of the file and of each directory, on both systems. For each: the result, what is visible at both keys, and that no staging is left.
- `next`: a foreign fiber, a late call, two at once, an ignored error, growth and truncation, the count of descriptors.
- Cancellation at each step on both Eio backends; the end of a scope during a stream.
- Several processes: two moves of one source (exactly one succeeds), crossing moves, move against remove, create and replace, four writers with different keys of one directory.
- Two owners who share a provider: one cannot list the other's prefix.
- Authority: negative compilation in every direction of the table in section 3; revoked and foreign handles.
- Paging and its edges; 100,000 and 100,001 names; a name replaced during a scan.
- Installed native and bytecode consumers; macOS, and Linux on ext4, overlayfs and tmpfs; the default application links none of it.

## 8. Corrected on the way
- The guide says that Linux qualification is pending; part 1 replaces that by results.
- "Quota" in the guide and in the text of `storage-02` stands for a small object limit. It is corrected now; quotas come in part 3.
- `Framework_storage*` joins the inventory's list of optional modules.
- Two older records accept a failing `fsync` assertion of `local_storage`. Its cause is found first.
- The guide says that APFS usually ignores case, so that a foreign file `Foo` can be read as `foo`.

## 9. Experiments on Linux before Task 1

Run by the controller on 2026-12-27 with a C model, not with the engine: Linux 6.8 ARM64 in a container, on overlayfs, ext4 and tmpfs.

| Question | Result |
|---|---|
| Reading 64 KiB for 3 s while another process replaces, moves or removes the name, with today's rule | Failed reads in every run: 26 to 158,167. Never mixed bytes |
| The same with the rule of the design review (compare, 8 tries) | Still up to 57 failed reads in a run |
| The same with the rule in 5.1 | 0 failed, 0 mixed in all nine runs, and in three on macOS (APFS). This changed 5.1 |
| Exclusive rename across directories | Works; the status time changes, the modification time does not. A file, a dangling link, a directory and the same name give `EEXIST`; another mount gives `EXDEV` |
| Reading a directory of 2,000 fixed names beside one that is always replaced, at least 22,604 scans on each | No name missing, none twice |
| Four processes that replace different keys of one directory without a pause, 4,000 times | One try: 2,516 to 3,524 times busy. Up to 100 ms: 0 (tmpfs), 6 (overlayfs), 33 (ext4) |

Not run: xfs, network file systems, a rootless container, a power loss. The guide may name only file systems that the suites of Task 10 ran on.

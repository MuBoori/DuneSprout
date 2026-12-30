"""Mutants of the process guard: each removes one control, and a test must fail.

    guard_mutants.py GUARD_SOURCE --check
    guard_mutants.py GUARD_SOURCE [--only TEXT] -- CC...

--check only proves that each mutant still applies to the source (runtest).
The other form builds every mutant that this system can judge and runs its
cases of test_guard.py. A mutant is killed only when every case named for it
fails, each by an assertion and not by an error of the operating system or a
time limit of this script; the assertions are printed. One that does not
compile counts as a failure of this script. Nothing here needs a network.
test_guard.py ends every process of its own runs; this script sweeps once more.

These parts of the guard are known to have no mutant:
  - "size > c->left": all the rooms together end inside the buffer, and a frame
    that is read past its end never ends exactly;
  - on Linux "listed" in end_tree and the ECHILD in none_left: each alone would
    matter only when the kernel's list is unreadable or incomplete;
  - the owner of the working directory: an ordinary user cannot enter another
    user's directory of mode 0500, and these tests do not run as root;
  - CLD_DUMPED: whether a core is written depends on the host;
  - checked results of system calls that do not fail in any test.
"""
import argparse
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LINUX = sys.platform.startswith("linux")
STOPPED, CHAIN = "a stopped program has not ended", "a fork chain in the group"
HANDOVER, UNREAD = "a chain that hands over at every look", "a report that nobody reads"
MANY = "more dead children than the guard looks at"
ALONE = "a system without a subreaper or a list of children"
PRIOR = "processes that ended before the program are no survivors"
NO_FRAME = "no frame within 30 s"
PROMPT, HALTED = "a stop is answered at once", "the group is ended before the other children are looked at"
GROUP, LEFT = "children in the group", "children that left the group"
FRAMES = "malformed frames end the guard before the fork"
EDGES = "frames at the exact limits are accepted"
STATE, REACH = "program state", "no_new_privs and the parent-death signal reach the program"

SIGNALLED = "if (!t->reaped) (void)kill(-t->leader, SIGKILL);\n        "
LISTED = "int listed = end_children(t->leader, &found);"

# (name, system that can judge it or None for both, old text, new text, cases)
MUTANTS = [
    # The end of the tree
    ("no group kill", "darwin", SIGNALLED, "", [GROUP]),
    ("leader reaped first", "darwin", "            ended = 1;\n", "            ended = reap_leader(t);\n", [GROUP]),
    ("only the leader is ended", "darwin", SIGNALLED + LISTED,
     "if (!t->reaped) (void)kill(t->leader, SIGKILL);\n        " + LISTED + "\n        if (ended) found = 0;", [CHAIN, GROUP]),
    ("the group ended after the other children", None, SIGNALLED + LISTED, LISTED + "\n        " + SIGNALLED, [HALTED]),
    ("the group signalled 3 s late", None, SIGNALLED,
     "if (!t->reaped && now_ms() >= until - cleanup_ms + 3000) (void)kill(-t->leader, SIGKILL);", [PROMPT]),
    ("a pause of 1 s between rounds", None, "between = {0, 200000}", "between = {1, 0}", [PROMPT]),
    ("a stopped program called ended", "darwin", "info.si_pid == pid && has_ended(&info) ? dead", "info.si_pid == pid ? dead",
     [STOPPED]),
    ("a stopped child called ended", "darwin", "if (info.si_pid == 0 || !has_ended(&info)) busy = 0;",
     "if (info.si_pid == 0) busy = 0;", [STOPPED]),
    ("no sleep while the program is stopped", "darwin", "if (info.si_pid == 0 || !has_ended(&info)) busy = 0;",
     "if (info.si_pid == 0) busy = 0;\n            else if (!has_ended(&info)) continue;", [STOPPED]),
    ("a killed program not seen as ended", None, " || info->si_code == CLD_KILLED", "", ["exit status and signal"]),
    ("own children not ended", "linux", "if (sight == alive) (void)kill(pid, SIGKILL);", "", [LEFT]),
    ("own children not listed", "linux", "if (pid != l->leader) return (pid_t)pid;", "", [LEFT]),
    ("no subreaper", "linux", "prctl(PR_SET_CHILD_SUBREAPER, 1UL, 0UL, 0UL, 0UL)\n"
     "        || prctl(PR_GET_CHILD_SUBREAPER, &subreaper, 0UL, 0UL, 0UL)\n        || subreaper != 1",
     "subreaper", [LEFT]),
    ("cleanup in one round", None, "if (now_ms() >= until) break;", "if (until) break;", [GROUP]),
    ("cleanup without a time limit", None, "if (now_ms() >= until) break;", "",
     ["what cannot be ended is unconfirmed"]),
    ("lost program left running", None, "    int clean = end_tree(&tree);\n    if (ending == lost ||",
     "    int clean = ending == lost ? 0 : end_tree(&tree);\n    if (ending == lost ||",
     ["a guard that can no longer watch its children"]),
    ("lost program given a record", None, "if (ending == lost || !tree.reaped)", "if (!tree.reaped)",
     ["a guard that can no longer watch its children"]),
    ("unconfirmed called clean", None, "if (!t->reaped) (void)reap_leader(t);\n    return 0;",
     "if (!t->reaped) (void)reap_leader(t);\n    return 1;", ["what cannot be ended is unconfirmed"]),
    ("living children not reported", None, "t->others = others_left(t->leader);", "", [GROUP]),
    ("a child seen alive not reported", "linux", "if (pid <= 0 || look(pid) != dead) return 1;", "if (pid <= 0) return 1;", [GROUP]),
    ("a chain that hands over called alone", "linux", "return count_children(leader) != before;", "return 0;", [HANDOVER]),
    ("every dead child looked at", "linux", " || before > look_limit", "", [MANY]),
    ("one dead child too few looked at", "linux", "before > look_limit", "before >= look_limit", [MANY]),
    ("a child that ended before the program reported", "linux", "if (pid <= 0 || look(pid) != dead) return 1;",
     "if (pid != -2) return 1;", [PRIOR]),
    ("others looked at after the signal to the group", None, "        if (!ended && look(t->leader) == dead) {\n",
     "        (void)kill(-t->leader, SIGKILL);\n        if (!ended && look(t->leader) == dead) {\n",
     ["a child is looked at before the group is ended"]),
    ("orphans not reaped during the run", "linux", "waitid(P_ALL, 0, &info,", "waitid(P_PID, (id_t)t->leader, &info,",
     ["orphans are reaped while the program runs"]),
    # Stop and deadline
    ("stop byte ignored", None, "if (read(control, &byte, 1) >= 0 ||", "if (read(control, &byte, 1) == 0 ||",
     ["a stop byte, the stream still held"]),
    ("end of the control stream ignored", None, "if (read(control, &byte, 1) >= 0 ||", "if (read(control, &byte, 1) > 0 ||",
     ["the end of the control stream", "the application is killed"]),
    ("no deadline", None, "if (now_ms() >= until) return deadline;", "", ["the guard's own deadline"]),
    ("deadline called a stop", None, 'endings[ending]', 'endings[ending ? stopped : ended]', ["the guard's own deadline"]),
    ("a waiting stop before the end", None, "    for (;;) {\n        int busy = 1;",
     "    for (;;) {\n        char early;\n        if (read(control, &early, 1) >= 0) return stopped;\n        int busy = 1;",
     ["an end before a pending stop counts as an end"]),
    ("cleanup beyond the application's wait", None, "int64_t until = now_ms() + cleanup_ms;", "int64_t until = now_ms() + application_wait_ms + 500;",
     ["what cannot be ended is unconfirmed", UNREAD]),
    ("record beyond the application's wait", None, "int64_t until = now_ms() + report_ms;", "int64_t until = now_ms() + application_wait_ms;",
     [UNREAD]),
    # Isolation of the guard
    ("signals not ignored", None, "if (!handle(ignored[i], SIG_IGN)) return 0;", "if (!ignored[i]) return 0;",
     ["signals to the guard"]),
    ("an ignored SIGCHLD kept", None, "if (!handle(SIGCHLD, child_ended) || sigemptyset", "if ((void)child_ended, sigemptyset",
     [STATE]),
    ("SIGCHLD not blocked", None, " || sigaddset(&blocked, SIGCHLD)", "", ["an end just before the guard sleeps"]),
    ("guard without its own session", None, "    if (setsid() < 0) return 0;\n    for (size_t i",
     "    for (size_t i", ["signals to the guard"]),
    ("descriptors not closed", None, "    for (int pass = 0; pass < 16; ++pass) {", "    if (last) return 1;\n"
     "    for (int pass = 0; pass < 16; ++pass) {", ["descriptors 0, 1 and 2 only"]),
    ("control given to the program", None, "close_on_exec(control) && ", "", ["descriptors 0, 1 and 2 only"]),
    ("report given to the program", None, "close_on_exec(report) && ", "",
     ["descriptors 0, 1 and 2 only", "the program cannot add a record"]),
    ("program file given to the program", None, " || !close_on_exec(program_file)", "", ["descriptors 0, 1 and 2 only"]),
    ("streams kept", None, "for (int fd = 0; fd <= STDERR_FILENO; ++fd) (void)close(fd);", "",
     ["the guard gives up the program's streams"]),
    ("program file kept by the guard", None, "    (void)close(program_file);\n", "", ["the guard gives up the program file"]),
    ("missing descriptors accepted", None, "if (fcntl(fd, F_GETFD) < 0) return 0;", ";", ["missing and wrong descriptors"]),
    ("any program file accepted", None, " || !S_ISREG(file.st_mode)", "", ["missing and wrong descriptors"]),
    ("report may block", None, "\n        && nonblocking(report)", "", ["a report that nobody reads"]),
    ("working directory not checked", None, " || (!probing && !working_directory())", " || (0 && !working_directory())",
     ["working directory must have mode 0500"]),
    ("a guard without containment goes on", "linux", "else if (!contain()) status = exit_containment;",
     "else if (!contain() && argc < 0) status = exit_containment;", [ALONE]),
    ("dumpable", "linux", "prctl(PR_SET_DUMPABLE, 0UL, 0UL, 0UL, 0UL) == 0 && prctl(PR_GET_DUMPABLE, 0UL, 0UL, 0UL, 0UL) == 0",
     "1", ["the program cannot add a record", "the guard's descriptors are closed to the same user"]),
    ("no no_new_privs", "linux", " || prctl(PR_SET_NO_NEW_PRIVS, 1UL, 0UL, 0UL, 0UL)\n"
     "        || prctl(PR_GET_NO_NEW_PRIVS, 0UL, 0UL, 0UL, 0UL) != 1", "", [REACH, "probe"]),
    # The program's state and limits
    ("no parent-death signal", "linux", "prctl(PR_SET_PDEATHSIG, (unsigned long)SIGKILL, 0UL, 0UL, 0UL) || ", "",
     [REACH, "the program dies with its guard"]),
    ("parent not checked", "linux", " || getppid() != guard", " || !guard",
     ["a guard that died before the parent-death signal was set"]),
    ("program without its own session", None, "    if (setsid() < 0) return 0;\n    (void)umask", "    (void)umask", [STATE]),
    ("umask kept", None, "    (void)umask(077);\n", "", [STATE]),
    ("dispositions kept", None, "!handle(i, SIG_DFL) && errno != EINVAL", "!i", [STATE]),
    ("mask kept", None, "sigprocmask(SIG_SETMASK, &none, NULL) == 0;", "1;", [STATE]),
    ("no core limit", None, "return limit(RLIMIT_CORE, 1);", "return 1;", [STATE]),
    ("core limit 0", None, "return limit(RLIMIT_CORE, 1);", "return limit(RLIMIT_CORE, 0);", [STATE]),
    ("no CPU limit", None, "!limit(RLIMIT_CPU, f->cpu_seconds) || ", "", ["limits are the frame's"]),
    ("no file limit", None, "!limit(RLIMIT_FSIZE, f->file_bytes)\n        || ", "", ["limits are the frame's", "file limit"]),
    ("no open files limit", None, "\n        || !limit(RLIMIT_NOFILE, f->open_files)", "",
     ["limits are the frame's", "open files limit"]),
    ("no address space limit", "linux", "if (!limit(RLIMIT_AS, (rlim_t)f->address_mib * 1024 * 1024)) return 0;", "",
     ["limits are the frame's", "address space limit"]),
    ("refused limits ignored", None, "return setrlimit(resource, &both) == 0;", "return setrlimit(resource, &both) <= 0;",
     ["a limit that cannot be set stops the start"]),
    ("path not compared", "darwin", " || held.st_dev != named.st_dev\n        || held.st_ino != named.st_ino", "",
     ["the path must name the open file"]),
    ("path executed instead of the file", "linux", "syscall(SYS_execveat, program_file, \"\", f->argv, f->environment, AT_EMPTY_PATH)",
     "execve(f->path, f->argv, f->environment)", ["the open file is executed, not the path"]),
    ("environment inherited", None, "if (program_state(f, guard)) execute(f);",
     "extern char **environ;\n    struct frame g = *f;\n    g.environment[0] = environ[0];\n    g.environment[1] = NULL;\n"
     "    if (program_state(f, guard)) execute(&g);", ["environment is exactly the declared one"]),
    ("argument lost", None, "    f->argv[argc] = NULL;", "    f->argv[argc - 1] = NULL;", ["arguments byte for byte"]),
    # Records
    ("failed execution reported as an exit", None, "write_record(&tree, failed == 0, ending, clean)",
     "write_record(&tree, 1 + (int)failed, ending, clean)", ["failed execution"]),
    ("two records", None, "    return n > 0 && (size_t)n < sizeof(line) && tell(line, (size_t)n) ? exit_reported : exit_record;\n"
     "}\n\nstatic int run", "    (void)tell(line, (size_t)n);\n"
     "    return n > 0 && (size_t)n < sizeof(line) && tell(line, (size_t)n) ? exit_reported : exit_record;\n}\n\nstatic int run",
     ["exit status and signal"]),
    ("lost record ignored", None, "tell(line, (size_t)n) ? exit_reported : exit_record;\n}\n\nstatic int run",
     "(tell(line, (size_t)n), 1) ? exit_reported : exit_record;\n}\n\nstatic int run", ["both ends closed at each phase"]),
    ("probe ends nothing", None, "    int clean = end_tree(&tree);\n    if (!clean || ready", "    int clean = 1;\n"
     "    if (!clean || ready", ["probe"]),
    # The frame
    ("version not checked", None, "!number(&c, 1, 1, &version)", "!number(&c, 0, UINT32_MAX, &version)", [FRAMES]),
    ("magic not checked", None, 'memcmp(bytes, "FWPG", 4)', 'memcmp(bytes, "FWPG", 3)', [FRAMES]),
    ("frame limit", None, "!number(&c, header_size, frame_limit, &size)", "!number(&c, header_size, frame_limit + 1, &size)",
     [FRAMES]),
    ("trailing bytes accepted", None, "return c->left == 0;", "return 1;", [FRAMES]),
    ("NUL accepted", None, " || memchr(c->at, 0, size)", "", [FRAMES, "a stop byte inside a frame"]),
    ("empty text accepted", None, "!number(c, 1, frame_limit, &size)", "!number(c, 0, frame_limit, &size)", [FRAMES]),
    ("room not checked", None, " || size > *room", "", [FRAMES]),
    ("argument bytes", None, "argv_room = argv_bytes,", "argv_room = argv_bytes - 1,", [EDGES]),
    ("environment bytes", None, "environment_room = environment_bytes;", "environment_room = environment_bytes - 1;", [EDGES]),
    ("argument bytes over", None, "argv_room = argv_bytes,", "argv_room = argv_bytes + 1,", [FRAMES]),
    ("environment bytes over", None, "environment_room = environment_bytes;", "environment_room = environment_bytes + 1;",
     [FRAMES]),
    ("relative path", None, " || f->path[0] != '/'", "", [FRAMES]),
    ("argc over", None, "!number(c, 1, argv_limit, &argc)", "!number(c, 1, argv_limit + 1, &argc)", [FRAMES]),
    ("argc 0", None, "!number(c, 1, argv_limit, &argc)", "!number(c, 0, argv_limit, &argc)", [FRAMES]),
    ("envc over", None, "!number(c, 0, environment_limit, &envc)", "!number(c, 0, environment_limit + 1, &envc)", [FRAMES]),
    ("environment names not checked", None, " || !environment_entry(f->environment[i])",
     " || (0 && !environment_entry(f->environment[i]))", [FRAMES]),
    ("LD_ accepted", None, ' && strncmp(entry, "LD_", 3)', "", [FRAMES]),
    ("DYLD_ accepted", None, '\n        && strncmp(entry, "DYLD_", 5)', "", [FRAMES]),
    ("a digit first", None, " && !(entry[0] >= '0' && entry[0] <= '9')", "", [FRAMES]),
    ("no time limit for a frame", None, "int64_t until = now_ms() + frame_ms;", "int64_t until = now_ms() + 60000;",
     ["a stop byte inside a frame"]),
    ("frame beyond the application's wait", None, "int64_t until = now_ms() + frame_ms;", "int64_t until = now_ms() + application_wait_ms + 500;",
     ["a stop byte inside a frame"]),
    ("no time limit for the first byte", None, "first_byte_ms = 30000", "first_byte_ms = 60000", [NO_FRAME]),
]
for text, low, high in (("&f->deadline_ms", 50, 600000), ("&f->cpu_seconds", 1, 300), ("&f->open_files", 8, 256)):
    whole = f"number(c, {low}, {high}, {text})"
    MUTANTS += [(f"{text} from {low - 1}", None, whole, whole.replace(f" {low},", f" {low - 1},"), [FRAMES]),
                (f"{text} to {high + 1}", None, whole, whole.replace(str(high), str(high + 1)), [FRAMES]),
                (f"{text} to {high - 1}", None, whole, whole.replace(str(high), str(high - 1)), [EDGES])]
MUTANTS += [("file size over", None, "0, 1024 * 1024 * 1024, &f->file_bytes", "0, 1024 * 1024 * 1024 + 1, &f->file_bytes", [FRAMES]),
            ("address space over", "linux", "address_low = 64, address_high = 8192", "address_low = 64, address_high = 8193", [FRAMES]),
            ("address space under", "linux", "address_low = 64, address_high = 8192", "address_low = 63, address_high = 8192", [FRAMES]),
            ("address space on macOS", "darwin", "address_low = 0, address_high = 0", "address_low = 0, address_high = 1", [FRAMES])]


# The compiler must refuse each: the bounds have to stay below the application's.
REFUSED = [("frame_ms = 3000", "frame_ms = 6600"), ("cleanup_ms = 5000", "cleanup_ms = 5600"),
           ("report_ms = 1000", "report_ms = 1600"), ("application_wait_ms = 7000", "application_wait_ms = 6400")]


def sweep(tag):
    """Ends live processes whose arguments hold the tag: only fixtures of that test process have it."""
    if LINUX:
        found = []
        for entry in Path("/proc").iterdir():
            try:
                if entry.name.isdigit() and tag.encode() in (entry / "cmdline").read_bytes():
                    found.append(int(entry.name))
            except OSError:
                pass
    else:
        listing = subprocess.run(["/bin/ps", "-axww", "-o", "pid=,stat=,args="], capture_output=True, text=True,
                                 errors="replace", check=True).stdout
        found = [int(line.split()[0]) for line in listing.splitlines() if tag in line and "Z" not in line.split()[1]]
    for pid in found:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    return found


def run_tests(directory, only):
    test = subprocess.Popen([sys.executable, "-B", HERE / "test_guard.py",
                             *(directory / name for name in ("guard", "fixture", "unkillable", "late", "unwatched", "drowsy", "sleepy", "halting", "unadopted", "unlisted", "few")),
                             *(part for name in only for part in ("--only", name))], stdout=subprocess.PIPE, text=True)
    try:
        output, _ = test.communicate(timeout=600)
    except subprocess.TimeoutExpired:
        test.kill()
        output, _ = test.communicate()
        output += "TIMEOUT\n"
    return test.returncode, output, sweep(f"fwguard-{test.pid}-")


def build_all(source, directory, compiler, extra=()):
    from guard_build import build
    for variant in ("guard", "unkillable", "late", "unwatched", "drowsy", "sleepy", "halting", "unadopted", "unlisted", "few"):
        build(variant, source, directory / variant, compiler, extra)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--only", default="")
    arguments = sys.argv[1:]
    compiler = arguments[arguments.index("--") + 1:] if "--" in arguments else []
    options = parser.parse_args(arguments[:len(arguments) - len(compiler) - 1] if compiler else arguments)
    source = options.source.read_text()
    stale = [(name, source.count(old)) for name, _, old, new, _ in
             [*MUTANTS, *((new, None, old, new, []) for old, new in REFUSED)] if source.count(old) != 1 or old == new]
    assert not stale, ("mutants that no longer apply", stale)
    names = [name for name, *_ in MUTANTS]
    assert len(set(names)) == len(names), "two mutants with one name"
    if options.check:
        print(f"{len(MUTANTS)} mutants apply ({sum(m[1] == 'linux' for m in MUTANTS)} for Linux only)")
        return 0
    assert compiler, "Pass the C compiler after --"
    assert os.geteuid() != 0, "run as an ordinary user"
    sys.path.insert(0, str(HERE))
    from guard_build import build
    here, bad = "linux" if LINUX else "darwin", []
    with tempfile.TemporaryDirectory(prefix="fw-mutants-") as directory:
        work = Path(directory)
        build("fixture", HERE / "guard_fixture.c", work / "fixture", compiler)
        chosen = [m for m in MUTANTS if m[1] in (None, here) and options.only in m[0]]
        build_all(options.source, work, compiler)
        code, output, left = run_tests(work, sorted({case for m in chosen for case in m[4]}))
        print("unchanged guard:", "pass" if code == 0 and not left else "FAIL\n" + output, flush=True)
        if code or left:
            return 1
        for old, new in REFUSED:
            (work / "mutant.c").write_text(source.replace(old, new))
            built = subprocess.run([*compiler, "-std=c11", "-fsyntax-only", work / "mutant.c"], capture_output=True, text=True)
            refused = built.returncode != 0 and "ends in time" in built.stderr
            print("refused by the compiler" if refused else "NOT REFUSED", new, flush=True)
            if not refused:
                bad.append(new)
        for name, _, old, new, only in chosen:
            mutant = work / "mutant.c"
            mutant.write_text(source.replace(old, new))
            try:
                # Warnings are allowed here: a removed use leaves unused names.
                build_all(mutant, work, compiler, ["-Wno-error"])
            except subprocess.CalledProcessError:
                bad.append(name)
                print("DID NOT COMPILE", name, flush=True)
                continue
            code, output, left = run_tests(work, only)
            failed = [line[5:] for line in output.splitlines() if line.startswith("FAIL ")]
            missed = [case for case in only if not any(line.startswith(case + " AssertionError(") for line in failed)]
            other = [line for line in failed if not any(line.startswith(case + " AssertionError(") for case in only)]
            killed = code == 1 and not missed and not other and "TIMEOUT" not in output
            if not killed:
                bad.append(name)
            print("killed  " if killed else "SURVIVED" if not failed else "UNCLEAR ", name,
                  f"SWEPT {len(left)}" if left else "", flush=True)
            for line in failed:
                print("    ", line[:260], flush=True)
            if not killed:
                print("     no assertion from:", missed, "exit", code, output[-300:], flush=True)
        for name, judge, *_ in MUTANTS:
            if judge not in (None, here):
                print("NOT RUN ", name, f"({judge} only)")
        print(f"{len(chosen) - len(bad)} of {len(chosen)} killed", *(["not:", bad] if bad else []))
    return bool(bad)


if __name__ == "__main__":
    sys.exit(main())

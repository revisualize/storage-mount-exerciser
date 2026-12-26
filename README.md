# storage-mount-exerciser

[![ci](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/ci.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/ci.yml)
[![test](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/test.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/test.yml)
[![shellcheck](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/shellcheck.yml)
[![bash-compat](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/bash-compat.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/bash-compat.yml)
[![markdown-lint](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/markdown-lint.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/markdown-lint.yml)
[![links](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/links.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/links.yml)
[![content-policy](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/content-policy.yml/badge.svg)](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/content-policy.yml)
[![license: all rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey)](LICENSE)

**Project page:** [revisualized.com/projects/storage-mount-exerciser](https://revisualized.com/projects/storage-mount-exerciser)

A data-path canary for NFS exports and SMB shares. It mounts, writes, reads back, verifies byte for byte, deletes, and unmounts, timing every phase in milliseconds and appending the result to a CSV history, so "the share feels slow" becomes a question with a baseline instead of a vibe.

This is a canary, not a benchmark. If you need controlled I/O characterization with queue depths and block size sweeps, that tool exists and it is called `fio`.

## Usage

```sh
# One time, on the monitoring client, through a mount: bless the scratch
# area, deliberately, by hand. Use the same server and export the
# exerciser is configured for.
mkdir -p /mnt/check &&
    mount -t nfs storage01.example.net:/export/data /mnt/check &&
    findmnt -T /mnt/check &&
    mkdir -p /mnt/check/monitoring/exerciser_scratch &&
    touch /mnt/check/monitoring/exerciser_scratch/.mount_exerciser_scratch_area &&
    umount /mnt/check
```

Each step runs only if the one before it worked, so a failed mount stops there and no marker lands on the client's own disk. If a step after the mount fails, the share stays mounted at `/mnt/check` until you unmount it.

Then schedule it from the system crontab (`/etc/crontab` or a file in `/etc/cron.d/`, where the sixth field names the user):

```text
*/15 * * * * root /bin/bash -p /usr/local/sbin/storage_mount_exerciser.sh
```

Run it with `bash -p`. Privileged mode stops Bash from reading `SHELLOPTS`, `BASHOPTS`, `BASH_ENV`, and exported functions at startup. A setting such as `SHELLOPTS=noexec` acts before the first line of the script runs, so the script cannot refuse it from inside; only the interpreter can. The script still removes inherited functions and resets the options it relies on when it starts, for runs started without `-p`.

The tool takes no arguments. Everything is set through the environment variables under Configuration, and a command line argument is refused with exit 2.

One target per history: give each share its own `EXERCISER_HISTORY_FILE`, `EXERCISER_LOG_FILE`, and `EXERCISER_LOCK_FILE`. The defaults are shared, so two targets left on them collide on the lock, and a row names the protocol but not the server or share, so rows from two exports cannot be told apart in one file.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Every phase passed |
| 1 | A phase failed (mount, write, read, verify, delete, unmount), or cleanup could not detach the mount or remove what the run created |
| 2 | A configuration, dependency, lock, or safety refusal: nothing was written to the share. A line on stderr says why |
| 3 | **Integrity mismatch**: bytes read back differ from bytes written |
| 128 plus the signal number | A signal ended the run (143 for SIGTERM, 130 for SIGINT, 129 for SIGHUP). The command that was running is killed, then cleanup runs. No history row is added. SIGKILL runs nothing |

Exit 3 is deliberately distinct. A latency problem and a corruption problem are not the same finding, and the alerting that routes them should not be the same either. It is raised only when `cmp` itself reports that the bytes differ. A comparison that could not run, or that the phase timeout cut off, is a verify failure and exits 1.

A run that would compare nothing is a refusal, never a pass. A payload of zero kilobytes, a phase timeout that is not a whole number of seconds, a lock already held, and `EXERCISER_LIB_ONLY` set in the environment of an executed run all exit 2 with a line naming the cause. So does a variable that is set but empty: only an unset one takes its default. A cleanup that fails after a refusal turns that exit 2 into exit 1, because the run left something behind. Exit 3 is kept even when cleanup fails, with the cleanup failure on stderr.

## The write safety contract

Any tool that writes to production storage on a schedule needs a mechanism, not a convention, standing between it and the wrong directory. On the share, the exerciser writes only inside a directory containing a marker file named `.mount_exerciser_scratch_area`, placed there once, by a human, on purpose. No marker, no writes, hard exit. A typo in the scratch path fails closed instead of scattering test files through a production tree. On the client it also writes its own history, log, lock, and staging files, outside the share.

These checks stand between the configuration and the first write:

- `EXERCISER_SCRATCH_RELATIVE` is a relative path made of segments of letters, digits, dot, underscore, and hyphen. A leading or trailing slash, an empty, `.`, or `..` segment, or a variable that is set but empty is refused before anything is mounted.
- After mounting, the scratch directory must resolve to exactly the mount point plus that relative path, so a link anywhere along the path, even one that stays inside the share, is refused. `findmnt -T` must then name the exerciser's own mount as the filesystem holding the directory. The refusal message names which of these failed.
- The marker must be a regular file, not a link.
- The test file gets a fresh, unpredictable name from `mktemp`, which creates it exclusively, so a link planted in the scratch area under a guessed name is never written through. A test file that is a link, is not a regular file, or has a second hard link when the write starts is refused, and `dd` opens it with `nofollow` for both the write and the read back. That refusal is a write failure (exit 1), because the empty test file already exists by then.

Every handled failure path, and a run ended by SIGHUP, SIGINT, or SIGTERM, tries to remove the test file. A removal that fails, or a delete that reports success while the file is still there, is reported on stderr, and cleanup tries the removal again.

The scratch directory must be writable only by the exerciser. A user who can write in it on the server side can still swap a directory along the path for a link, or the test file for a hard link to another file, between these checks and the write. The checks close a planted test file and a bad configured path; they do not close that window, and `nosymfollow` on the exerciser's own mounts is not added yet.

## The CSV history

```text
timestamp,protocol,outcome,failed_phase,mount_ms,write_ms,read_ms,verify_ms,delete_ms,unmount_ms
```

The outcome is `PASS`, `FAIL`, `INTEGRITY_MISMATCH`, or `REFUSED`. The timestamp is local time in ISO 8601 with its numeric offset. The header is written when the file is missing or empty.

Failed runs are recorded too. A history that contains only successes cannot answer "how often does this break," which is half the question the CSV exists to answer. A phase that ran records how long it ran, whether it passed or failed, so a mount that hung for the whole timeout and one that failed at once read differently. A phase that was never attempted is an empty field, never zero, because zero is a latency claim and empty is not. A phase whose clock reading was unusable (the clock failed, or stepped backward during the phase) is empty too, and a warning on stderr says so.

A refusal after the mount phase (the scratch path failed its checks, or the marker is missing) records a `REFUSED` row with `failed_phase` set to `scratch` and the mount duration, so a marker that disappears shows up in the history. Refusals before any phase have no phase result, so they add no row; they print a line on stderr and, once logging is set up, write it to the log. A row that cannot be appended is reported on stderr. A run whose phases all passed keeps its `PASS` row even if cleanup then fails; that run exits 1, with the cleanup failure on stderr.

Files the run creates are not writable by other users: under any inherited umask, the history and log are created 0644, their directories 0755, and the lock file 0600, so no other local user can open the lock to hold it. Existing files keep their modes.

The history, log, and lock must be three different regular files. A path that is a link, or anything else that is not a regular file, is refused before anything is written to it, because root would write through a link and opening a named pipe can block for good.

## Configuration

| Variable | Default |
|----------|---------|
| `EXERCISER_PROTOCOL` | `nfs` (or `smb`) |
| `EXERCISER_NFS_SERVER` | `storage01.example.net` |
| `EXERCISER_NFS_EXPORT` | `/export/data` (an absolute path) |
| `EXERCISER_SMB_SERVER` | `storage01.example.net` |
| `EXERCISER_SMB_SHARE` | `data` |
| `EXERCISER_SMB_CREDENTIALS` | `/etc/storage_mount_exerciser/smb_credentials` (no comma: `mount -o` splits on commas) |
| `EXERCISER_SCRATCH_RELATIVE` | `monitoring/exerciser_scratch` (relative to the mount; rules above; set but empty is refused) |
| `EXERCISER_PAYLOAD_KB` | `1024` (a whole number from 1 to 1048576) |
| `EXERCISER_WARN_MS` | `2000` (a whole number from 0 to 3600000). A passing phase slower than this adds a `WARN` line to the log and changes nothing else |
| `EXERCISER_HISTORY_FILE` | `/var/lib/storage_mount_exerciser/history.csv` |
| `EXERCISER_LOG_FILE` | `/var/log/storage_mount_exerciser.log` |
| `EXERCISER_LOCK_FILE` | `/var/lock/storage_mount_exerciser.lock` |
| `EXERCISER_PHASE_TIMEOUT` | `30` (seconds, a whole number from 1 to 3600) |

None of these may be set but empty. Server, export, and share names may not start with a hyphen, or hold control characters; the mount source is passed after `--`. Numbers are checked as text before any arithmetic, so a value too long for Bash's integers is refused instead of wrapping to another number.

Keep the history, log, lock, and `TMPDIR` in directories on the client's own disk that only root can write to: the marker guards the test file on the share and nothing else, and file locks on a network filesystem can fail. `TMPDIR` holds the payload and its read back together, so it needs twice `EXERCISER_PAYLOAD_KB`.

`EXERCISER_LIB_ONLY` is for the test suite, which sources the script to call its functions. Sourcing defines the functions and sets the configuration variables above in the caller's shell; it runs nothing and leaves the caller's shell options and umask alone. An executed run with `EXERCISER_LIB_ONLY` set to anything other than empty or `0` refuses with exit 2.

## Design notes

**The write number includes a flush.** A plain write into a mounted filesystem can land in the client page cache and return in microseconds, telling you nothing about the storage. The write phase uses `dd conv=fsync`, so the measured time is client-observed write-plus-flush latency: it includes the round trip to the server. What the server does with a flush (when the bytes reach its own disks) depends on the protocol and the server, and this tool does not see it. It is the slower number, so do not compare it against cached-write figures from other tools.

**The read back can be cache-warm.** The client that just wrote the file may still hold its pages, so the read phase measures the client's read path, which can be served from local memory, not a cold server read. `cmp` proves the bytes this client gets back are the bytes it wrote, through this client's path; it is not an independent check of the server's disks. `verify_ms` is local work: it compares two files in the local staging directory.

**The payload is generated once, locally, before the clock starts.** Reading `/dev/urandom` during a timed phase would bill entropy generation to the storage.

**Verification is `cmp`, not a checksum comparison.** It proves the bytes that came back are the bytes that went in, byte for byte, and stops at the first difference.

**Soft mount with bounded timeouts, because a hung canary is worse than a dead one.** Production data wants hard mounts. A monitoring tool wants the opposite: it is built to end, report, and release its mount point. Every phase command, the payload staging, the external commands that look at the share, and every cleanup command run under the phase timeout, and one that ignores the timeout's signal is killed five seconds later. After a timeout, anything the command started that is still in its process group is killed as well, because neither `timeout` implementation guarantees it: uutils `timeout` 0.10.0 sends its kill only to the command it started, and GNU `timeout` returns as soon as that command ends, so a child that ignored the signal could otherwise keep running. The timeout is per command and a run has more than a dozen, so keep it well below the schedule's interval. The shell's own checks of the scratch path, and local logging, are not under it. A process stuck in an uninterruptible kernel wait on a dead server can outlast even that kill; no user-space timeout can end it, and the scheduler should watch for runs that do not finish.

**Every phase result records a row.** The caller owns the exit, phases return rather than exiting, and the history is a record of what was measured rather than a highlight reel. The start of a failing phase's own output goes to the log, on one line cut at 300 bytes.

**An executed run does not trust inherited shell functions or options.** Before anything else it removes every inherited shell function named like a command or builtin it uses, resets the shell options that would change its logic, and sets its umask, locale, and `IFS`, so a function exported into cron's environment cannot answer for `date` or `dd`. `bash -p` (Usage) covers what the script cannot reach from inside.

**Capabilities are checked by trying them, not by vendor.** Before mounting, the run checks that the protocol's mount helper exists, that `date` gives a whole number for `+%s%N` and a timestamp for `--iso-8601=seconds`, that `dd` accepts both `nofollow` flags, and that `timeout` accepts `--kill-after`. GNU coreutils and uutils coreutils both pass today; a build that does not exits 2 and names what is missing.

## Known limitations

- The real mount and unmount commands and their options are not covered by the test suite, which needs no storage. The suite runs the data path against a local directory and whole scheduled runs against a stand-in share, covering phase order, the refusals it builds, cleanup, and exit codes. Shake the mount path down in a lab before trusting it in production.
- `nosymfollow` is not yet on the exerciser's mounts, and a writer on the server side can still swap paths or links in the scratch directory between the checks and the write (The write safety contract).
- A run killed with SIGKILL, or a client that loses power mid-run, runs no cleanup. What existed by then stays: the test file on the share, and the mount point and staging directory on the client. After SIGKILL the mount stays too, until someone detaches it. Nothing in this version reclaims them. The kernel releases the lock when the last process holding it ends, so the next run proceeds.
- If the timeout or a signal cuts off `mktemp` after it created the test file but before it printed the name, that file stays in the scratch directory untracked.
- A child of a phase command that moves itself into a new process group or session escapes the kill that follows a timeout.
- Durations are wall-clock. A clock that steps back during a phase leaves that field empty, with a warning. A step forward cannot be told from a slow phase and is recorded as one.
- The mounts are soft, and nfs(5) says a soft timeout can cause silent data corruption in some cases. Repeat the run before reading an exit 3 as a fault in the storage.
- One small file through one code path. It detects that the end-to-end client experience changed. It cannot isolate which component changed.
- The exerciser records; it does not judge. Deciding whether a number is bad against trailing history is a separate concern.

## Requirements

- Root on the client: mounting and unmounting need it, so run the tool from the system crontab as root, with `bash -p`.
- Bash 4.2 or newer.
- Coreutils, GNU or uutils, with: `date` (`+%s%N` and `--iso-8601=seconds`), `dd` (`oflag=nofollow`, `iflag=nofollow`), `timeout` (`--kill-after`), `mktemp`, `stat`, `rm`, `rmdir`, `mkdir`, `dirname`. The run checks the first three by trying them.
- diffutils: `cmp`.
- util-linux: `flock`, `mountpoint`, `findmnt`, `mount`, `umount`.
- `mount.nfs` (nfs-utils or nfs-common) for NFS, or `mount.cifs` (cifs-utils) for SMB. The run checks for the one its protocol needs.
- Optional: `hostname`, which names the test file. Without it the name uses `host`.

## Tests

```sh
bash test/run_all_tests.sh
```

## Continuous integration

Each badge above except the license is its own GitHub Actions workflow in `.github/workflows/`. Every workflow runs on each push and pull request, can be re-run by hand from the Actions tab, and links to its run history. The workflow files are shared across repositories and state their own exclusions in their headers.

| Workflow | A green badge means |
|---|---|
| [`ci`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/ci.yml) | `bash test/run_all_tests.sh` passed in both jobs of the shared workflow matrix (Python 3.9 and 3.12; this tool itself uses no Python) and reported a non-zero count of executed tests, and shellcheck found nothing at style severity. |
| [`test`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/test.yml) | `bash test/run_all_tests.sh` passed in both jobs of the shared workflow matrix (Python 3.9 and 3.12; this tool itself uses no Python). The run fails if any suite fails or if zero tests executed, and the job summary lists each suite with its test count. |
| [`shellcheck`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/shellcheck.yml) | Every shell script outside `test/fixtures/` parses with `bash -n` and has no shellcheck findings at style severity. |
| [`bash-compat`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/bash-compat.yml) | The test suite passed under each of seven Bash releases from the floor stated in Requirements through 5.3 (4.2, 4.3, 4.4, 5.0, 5.1, 5.2, 5.3), each built from a pinned release commit. |
| [`markdown-lint`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/markdown-lint.yml) | Every Markdown file outside `examples/` and `test/fixtures/` passes markdownlint with three rules adjusted (line length and table padding off, duplicate headings checked among siblings only). |
| [`links`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/links.yml) | Every checked link in the Markdown files resolved on the latest run. Private addresses, the reserved example domains, `.internal` hosts, `examples/`, and `test/fixtures/` are left out, and a rate-limited answer (HTTP 429) counts as reachable. It also runs weekly, because a link can break with no commit here. |
| [`content-policy`](https://github.com/revisualize/storage-mount-exerciser/actions/workflows/content-policy.yml) | Every tracked text file meets the publishing rules: UTF-8, LF line endings, no em dashes, scripts documented as `bash name.sh`, and vendor-neutral wording. |

A badge reports the latest run of those checks. What the tool needs on your own host is listed under Requirements.

## License

See [LICENSE](LICENSE). All rights reserved, with one permission: you may clone this repository and run its code in a lab of your own, as the project page and this README describe.

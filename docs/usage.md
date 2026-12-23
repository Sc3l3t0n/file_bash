# Usage

Run `fb`, `fb -h`, or `fb --help` for general help. Run `fb run --help`
(also `fb run` or `fb run -h`) for run options and examples. General help
lists commands without listing run options. Help exits successfully without
running a shell command or creating output files.

## Running commands

`run` is the default command. If the first argument matches a command name, it
selects that command; otherwise it is passed to `run`. An explicit `run` treats
the next argument as shell source, even if it matches a command name.

Quote the entire command. A second command argument is an error. Standard input
is the null device (`/dev/null`, or `NUL` on Windows), so commands that read it
get end-of-file immediately.

```sh
fb 'echo hello; echo error >&2; exit 7'
fb run 'echo hello'
```

The runner prints the absolute paths to separate `stdout` and `stderr` files in
a unique directory under `file_bash/` in the temporary directory. Once the
command finishes, it prints a summary header with the exit code and duration,
the command, each stream's size and file path, and any requested excerpts. A
single-line command follows `command:`; a multi-line command is enclosed
between `>>> command` and `<<<` markers. Runs saved by an older `fb` omit the
command.
Output goes directly to the files while the command runs, and the files remain
until you remove them or the system cleans its temporary directory.

With `--async` (short form `-a`), paths are printed before the command starts so
the files can be followed while it runs. The summary header, file sizes, and
requested excerpts are printed after the command finishes.

## Named and recent runs

Use `--name <name>` (or `-n`, also `--name=<name>`) to choose a stable run
directory such as `/tmp/file_bash/build/`:

```sh
fb run --name build 'zig build'
```

Names contain 1–64 ASCII letters, digits, hyphens, or underscores. `last` is
reserved case-insensitively. Windows binaries also reserve device names.
Reusing a name overwrites its stdout, stderr, command, and completion status. While a
command runs, its directory holds a `lock` file containing the Unix seconds at
which it started; the file is removed when the run finishes. Reusing a name
whose lock still exists fails with exit code 1 and reports how long ago the
lock was written, so a still-running command is not clobbered. Wait for the
run to finish. Use `--overwrite` only after confirming the lock is stale, for
example because `fb` itself was killed with `SIGKILL` or the process no longer
exists; an overwrite while the old command is still writing corrupts its output
and lets the old run remove the new lock when it exits. `--overwrite` requires
`--name`. Unnamed runs use random IDs.
`fb last`, `fb print`, and `fb clean` also work with named runs.

Run `fb last` to report the latest run's output again without rerunning the
command. `fb last --help` explains this behavior and where the run ID is stored.
It accepts `--json` and all head/tail options supported by `run`, including
per-stream options and short aliases. Each invocation uses its own excerpt
options rather than reusing the original run's settings.

```sh
fb last --tail 20
fb last --json --out:head 3 --err:tail 10
```

Run `fb print [options] <id>` to report any saved run by its ID. It accepts the
same JSON and excerpt options as `last`, returns the saved command's exit code,
and does not rerun the command or change which run `last` selects.

```sh
fb print --tail 20 build
fb print --json 0123456789abcdef0123456789abcdef
```

`last` and `print` also report any run that has not finished, so output can be
checked while the command continues. The header reads `[fb running]` with
the time since the run started, sizes and excerpts cover the output written so
far, JSON reports `exit_code` as `null`, and `fb` returns 0 after a note on
stderr. A run whose `fb` process was killed with `SIGKILL`, or stopped in any way
on Windows, keeps its lock and reports as running indefinitely. A run that
stopped without a status and without a lock, because `fb` failed before the
command finished, reports an error and returns 1.

Each run writes only its ID to `file_bash/last` after successfully starting the
shell. A failed start leaves the previous run ID unchanged. The run directory
retains stdout, stderr, a `command` file holding the shell source, and an
eleven-byte `status` file containing the exit
code, the timeout flag, the oversized stream (0 for none, 1 for stdout, 2 for
stderr), and the duration in nanoseconds. `run`, `last`, and `print` build
reports from these files and return the command's exit code. Overlapping runs select the most recently started run. If
no run is saved or its completion status is unavailable, `last` reports an
error and returns 1.

Run `fb clean` to remove all children of the temporary `file_bash` directory,
including every run's output, completion status, and the `last` file, while
keeping the directory itself. It succeeds if `file_bash` is already absent.
Stop running commands before cleaning their output. Use `fb clean --help` (or
`-h`) for help.

## Output excerpts

`--head <n>` and `--tail <n>` (short `-d`, `-l`) print the first or last `n`
lines of both output files after the command exits, each enclosed between
`>>> <stream> <head|tail> <n>` and `<<<` markers.
`--out:head`, `--out:tail`, `--err:head`, and `--err:tail` (short `-o:d`,
`-o:l`, `-e:d`, `-e:l`) restrict this to one file.

For each of head and tail, use either its general flag for both files or its
individual flags. Combining `--head` with `--out:head` or `--err:head`, or
`--tail` with `--out:tail` or `--err:tail`, is an error in either order. Either
individual flag can be used alone, or both can be used with different counts.
Head and tail are independent, so `--head 3 --err:tail 10` is valid.

```sh
fb run --tail 20 'zig build test'
fb run -o:l 5 -e:l=50 'make'
```

## JSON output

`--json` prints one JSON object on completion instead of the text report. It
cannot be combined with `--async`. `command` holds the shell source exactly as
passed to `fb run`, or `null` for runs saved by an older `fb`. Both streams contain `path` and `size` in
bytes, plus `head` and/or `tail` when requested. The result includes `exit_code`,
`timed_out`, `oversized` (`"stdout"`, `"stderr"`, or `null`), and `duration_ns`,
the command's run time in nanoseconds; `fb` still returns the command's exit
code. For a run that has not finished, `exit_code` is `null` and `duration_ns`
is the time since it started. Diagnostics go to stderr.

```sh
fb run --json --head 3 'echo hello'
```

Excerpts keep the text style's final newline. Paths and excerpts are always JSON
strings: valid UTF-8 is preserved, and invalid bytes become `\u00XX` escapes.
These escapes map bytes to Unicode characters for display rather than providing
a lossless binary encoding. Both output styles stream excerpts without
buffering the entire value. The saved files always retain the original bytes.

## Timeouts and size limits

`--timeout <duration>` kills a command that runs too long. `-t` is the short
form, and both accept a separate value or `=`:

```sh
fb run --timeout 30s 'zig build'
fb run -t 500ms 'sleep 5'
fb run -t=2m 'zig build test'
```

The duration is a positive count with an `ms`, `s`, `m`, or `h` suffix; a bare
count means seconds. A timed command is killed with `SIGKILL` once the duration
elapses, reports the timeout on stderr, and exits with 124, matching
`timeout(1)`. Output written before the kill stays in the files. On Linux and
macOS, the command leads its own process group and the whole group is killed.
On Windows, the shell and all processes it started are terminated. Without
`--timeout` and with `--unlimited`, the command runs unbounded and keeps
receiving the terminal's signals.

A command whose `stdout` or `stderr` file exceeds the output size limit is
killed the same way, reports the oversized stream on stderr and in the summary
header (`oversized=stdout`), and exits with 153. The limit defaults to 256M per
file; `FILE_BASH_MAX_SIZE` changes it and `--unlimited` (short `-u`) disables it
for one run. See [Configuration](configuration.md#output-size-limit).

```sh
fb run -u 'tar cf - . | base64'
```

## Stopping fb

On Linux and macOS, when `fb` receives `SIGINT`, `SIGTERM`, or `SIGHUP`, it kills
the command's process group with `SIGKILL`, names the signal on stderr, saves and
reports the run, and exits with 128 plus the signal: 130, 143, or 129. The lock is
removed, so the name can be used again. A signal that was ignored when `fb`
started, for example by `nohup`, stays ignored.

A command without any limit (`--unlimited` without `--timeout`) shares `fb`'s
process group and ends itself: `fb` passes `SIGTERM` and `SIGHUP` on to the
shell, waits for it to exit, and then exits with the same codes. Ctrl-C reaches
the command from the terminal, so `fb` only waits; to stop such a run from
another process, send `SIGTERM` rather than `SIGINT`. Processes the shell started
may survive a `SIGTERM` sent to `fb`.

On Windows, stopping `fb` terminates a command that has a timeout or size limit
together with all processes it started, but the run keeps its lock and has no
saved status.

## Exit codes

The runner returns the command's exit code, or 128 plus the signal capped at
255 when terminated by a signal. Missing or invalid arguments return 2; runner
errors return 1.

Print the program version with `fb --version` or `fb -v`.

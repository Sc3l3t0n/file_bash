# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- `fb install --print` writes the `fb` instruction section, markers included,
  to standard output without touching any file.

### Changed

- With `--unlimited` and without `--timeout`, `fb` stays until the command ends
  after a signal instead of exiting at once. It passes `SIGTERM` and `SIGHUP` on
  to the command; Ctrl-C reaches the command from the terminal as before.

### Fixed

- A command run with `--timeout` on a machine with one or two CPUs no longer
  takes the full timeout when it finishes earlier.
- A command that exits just as its timeout or size limit fires is reported with
  its own exit code instead of failing with `ProcessNotFound` and no saved
  status.
- Stopping `fb` with `SIGINT`, `SIGTERM`, or `SIGHUP` on Linux and macOS no
  longer leaves the command running and the run's name locked. `fb` kills the
  command, saves 128 plus the signal as its status, removes the lock, and exits
  with that code. Signals ignored when `fb` starts, as under `nohup`, stay
  ignored.
- On Windows, a command with a timeout or size limit no longer keeps running
  after `fb` is terminated. The run's lock still remains there.

## [0.2.1] - 2026-12-13

### Fixed

- `fb install` and `fb uninstall` keep the permissions of an existing
  instruction file, so a private `0600` file no longer becomes `0644`.
- An unknown or unsupported `FILE_BASH_SHELL` fails before a named run's saved
  output is touched, so its previous command, output, status, and `fb last`
  stay intact.
- `fb uninstall` restores the exact bytes the file had before `fb install`
  instead of leaving an extra blank line behind with each cycle. A file without
  a final newline keeps it that way after install.
- Of several runs of the same name started at once without `--overwrite`, only
  one runs its command. The others fail with the lock conflict message and
  leave its lock and saved output intact.

## [0.2.0] - 2026-10-13

### Added

- `fb install codex` and `fb install antigravity` manage the `fb` section in
  `~/.codex/AGENTS.md` and `~/.gemini/GEMINI.md`.
- `fb install custom <path>` manages the `fb` section in any instruction file.
  `uninstall` accepts the same targets.
- Reports include the shell source that was run: a `command:` line in the text
  report and a `command` field in `--json`. Each run saves it to a `command`
  file in its directory.

### Changed

- `fb install` and `fb uninstall` report the full path of the edited file.
- Installed agent instructions clarify that options precede the quoted command,
  show `fb run -l 20 -t 30s 'zig build'`, and document `fb last [options]` and
  `fb print [options] <id>`.
- Building `fb` now requires Zig 0.17.0. The Nix flake pins Zig 0.17.0.

### Security

- On Linux and macOS, saved output moves from the shared `file_bash` directory
  to a per-user `file_bash-<uid>` directory under the temporary directory. fb
  refuses to use it, failing with `OutputDirectoryNotPrivate`, when another
  user owns it, when group or others have any permission on it, or when a
  symlink or file takes its place. Windows keeps `%TMP%\file_bash`, which is
  already per user. `fb clean` does not remove the old `/tmp/file_bash`; delete
  it by hand.

### Fixed

- Commands read end-of-file from standard input instead of failing with
  `Bad file descriptor`. Standard input is now the null device rather than a
  closed descriptor, and the usage docs no longer claim it is inherited.
- `fb print` and `fb last` report a run that is still running instead of
  failing with `InvalidRunStatus`. The header reads `[fb running]` with the
  time since the run started, JSON reports `exit_code` as `null`, and `fb`
  returns 0. A run that stopped without saving its status reports a clear error.
- On Windows, `fb install` and `fb uninstall` report named instruction files
  with backslashes only, such as `C:\Users\me\.gemini\GEMINI.md`, instead of
  mixing `\` and `/`.
- On Windows, a timeout or size limit kills the whole command tree, not only
  the shell. Before, processes started by the command kept running and held
  fb's output open, so a caller reading fb's output through a pipe hung.
- On Windows, the size limit works instead of failing with `AccessDenied` and
  leaving the command running. If fb fails while waiting for a bounded
  command, it kills the command first.

## [0.1.0] - 2026-09-11

First usable release. `fb` runs a shell command, writes stdout and stderr to
separate files, and prints a compact report so long or noisy output stays easy
to inspect. Aimed at coding agents, but works for humans too.

### Added

- `fb run` (default command) captures stdout and stderr into
  `/tmp/file_bash/<id>/` and prints the paths, sizes, exit code, and duration.
- `--tail <n>` / `-l` and `--head <n>` / `-d` print the last or first n lines of
  both files inline. `--out:tail`, `--out:head`, `--err:tail`, and `--err:head`
  target one stream. Mixing head and tail options is rejected.
- `--timeout <duration>` / `-t` kills the command when it runs too long.
- `--async` prints the file paths before the command finishes so they can be
  read while it runs.
- `--name <name>` / `-n` writes to a stable directory, `/tmp/file_bash/<name>/`.
  Reruns overwrite the previous output.
- Named runs hold a `lock` file while running. Reusing the name fails with exit
  code 1 and reports the lock age. `--overwrite` forces the reuse when the lock
  is known to be stale.
- `-C <dir>` sets the working directory for the command; `FILE_BASH_CWD`
  provides a default.
- `--json` emits the report as one JSON line.
- `fb last` reprints the report of the most recent run.
- `fb print <id>` reprints the report of any saved run by ID or name.
- `fb clean` removes all saved run directories.
- `fb install [agents|claude]` (alias: `init`) and `fb uninstall` manage a global
  `fb` section in `~/.agents/AGENTS.md` or `~/.claude/CLAUDE.md`. Edits are
  reversible and idempotent.
- Per-file output size limit (default 256M) kills the command before it fills
  the disk. Configure with `FILE_BASH_MAX_SIZE`, disable with `--unlimited`.
- `FILE_BASH_SHELL` selects the shell. Defaults to `sh` on Linux and macOS,
  `cmd.exe` on Windows.
- Child processes run with stdin closed and non-interactive environment
  variables set, so commands waiting for input fail fast instead of hanging.
- `--help` / `-h` and `--version` / `-v`.
- Nix flake and package.

### Platforms

Linux, macOS, and Windows. Temporary directory resolution follows each
platform's conventions.

[Unreleased]: https://github.com/Sc3l3t0n/file_bash/compare/v0.2.1...HEAD
[0.2.1]: https://github.com/Sc3l3t0n/file_bash/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/Sc3l3t0n/file_bash/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/Sc3l3t0n/file_bash/releases/tag/v0.1.0

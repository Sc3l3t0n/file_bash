# Agent instructions

With `fb` available on `PATH`, `fb install [target]` adds its minimal
instructions to a global agent instruction file, and `fb uninstall [target]`
removes them again. `init` is an alias for `install`. The target defaults to
`agents`.

| Target          | File                  |
| --------------- | --------------------- |
| `agents`        | `~/.agents/AGENTS.md` |
| `claude`        | `~/.claude/CLAUDE.md` |
| `codex`         | `~/.codex/AGENTS.md`  |
| `antigravity`   | `~/.gemini/GEMINI.md` |
| `custom <path>` | the given file        |

```sh
fb install
fb install codex
fb install custom ~/.config/rules.md
fb uninstall claude
fb install --print
```

Named targets install globally only. Home lookup uses `HOME` on Unix and
`USERPROFILE` on Windows. Missing, empty, or relative home paths are errors.
`custom` takes the path of the instruction file itself; a relative path is
resolved against the current working directory.

Install creates missing directories and files, and adds or updates a section
between `<!-- fb:begin -->` and `<!-- fb:end -->`. Uninstall removes only that
section, preserving surrounding content and leaving the file in place.
Uninstall after installing into a file without an fb section restores its
original bytes.
`fb install --print` writes that section, markers included, to standard output
instead of a file, for adding it to an instruction file by hand.
Repeated installs and uninstalls are safe. Malformed or duplicate markers
produce an error that names the file, without modifying it.

If the instruction file is a symbolic link, including a chain of links, install
and uninstall update the file it finally points to and keep the links and that
file's permissions. A link to a missing file is an error and is left unchanged.

Run `fb install --help` or `fb uninstall --help` (also `-h`) for help. An unknown
target is an argument error and exits with 2.

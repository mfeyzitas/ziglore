# Failure messages do not say which file or which cause

- Severity: low
- Status: fixed
- Location: `src/docs.zig:19` (open `std_dir`), `src/docs.zig:99-102` (read `langref.html`), `src/docs.zig:23` (parse), `src/main.zig:14`, `src/main.zig:28`

## Problem

`zigEnv` and the "not found" case of `readLangref` log a clear message before they
return an error. The other failures in `Docs.load` return the bare error, and
`main` returns it too. The user then sees only the name of the error.

At exit the same thing happens with the pipes. `rpc.serve` returns
`error.WriteFailed` or `error.ReadFailed`. These are the generic errors of
`std.Io.Writer` and `std.Io.Reader`. The real cause is stored in the `err` field of
`std.Io.File.Writer` and `std.Io.File.Reader`, and nothing prints it.

## Reproduction

A fake `zig` prints paths into a test installation. `$R` is the real `lib_dir`
(`/opt/homebrew/Cellar/zig/0.17.1/lib/zig`), `$BIN` is ziglore, `$D` is an empty
scratch directory.

```
mkdir -p $D/bin $D/inst/lib $D/inst/doc && cd $D && ln -sfn $R/std inst/lib/std
printf '#!/bin/sh\necho ".{ .lib_dir = \\"%s/inst/lib\\", .std_dir = \\"%s/inst/lib/std\\", .version = \\"0.17.1\\" }"\n' $D $D > bin/zig && chmod +x bin/zig
run() { PATH=$D/bin:/usr/bin:/bin $BIN </dev/null; echo "exit=$?"; }

cp $R/../../doc/langref.html inst/doc/ && chmod 000 inst/doc/langref.html; run          # case 2
chmod 644 inst/doc/langref.html; mv inst/doc/langref.html inst/doc/real.html; mkdir inst/doc/langref.html; run   # case 3
rmdir inst/doc/langref.html; echo '<html></html>' > inst/doc/langref.html; run          # case 4
cp inst/doc/real.html inst/doc/langref.html; unlink inst/lib/std; run                   # case 5
ln -sfn $R/std inst/lib/std
printf '{"jsonrpc":"2.0","id":1,"method":"x"}\n' | PATH=$D/bin:/usr/bin:/bin $BIN >&-; echo "exit=$?"   # case 6
PATH=$D/bin:/usr/bin:/bin $BIN < $D; echo "exit=$?"                                     # case 7
```

Observed (the `info:` line of a successful start is left out):

| Case | Situation | Complete output on stderr |
|---|---|---|
| 2 | `langref.html` is not readable | `error: AccessDenied` |
| 3 | `langref.html` is a directory | `error: IsDir` |
| 4 | `langref.html` has another format | `error: UnexpectedLangrefFormat` |
| 5 | `std_dir` does not exist | `error: FileNotFound` |
| 6 | the client closed stdout | `error: WriteFailed` |
| 7 | stdin cannot be read | `error: ReadFailed` |

All cases exit with code 1. A Debug build adds a stack trace, which shows the line
in ziglore but still not the path.

For comparison, these cases are clear today: `zig` is not in PATH
(``error: cannot run `zig env`: FileNotFound. Is zig in PATH?``), `zig env` fails
(its stderr is shown), the output is not ZON (line and column are shown), and no
`langref.html` exists (`error: no doc/langref.html near <lib_dir>`).

## Why it matters

An MCP client shows only "failed to connect" and a log of stderr. `error:
FileNotFound` or `error: AccessDenied` without a path makes the user guess. Case 6
happens each time a client stops without closing stdin first, and then the log
shows an error although nothing is wrong with the server.

## Suggested fix

- In `Docs.load`, log the path together with the error for `openDir`, for the read
  of `langref.html`, and for `Langref.parse` (same style as `zigEnv`).
- In `main`, catch the result of `rpc.serve`. For `error.WriteFailed`, read
  `out.err`: treat `error.BrokenPipe` as a normal end (exit code 0, no message) and
  log other causes by name. For `error.ReadFailed`, log `in.err`.

## Resolution

`Docs.load` logs the path together with the error for each file and directory that it
uses. `main` logs the cause that the stdin reader or stdout writer stored, and treats
`BrokenPipe` on stdout as a normal end with exit code 0.

Two cases differ from the text above:

- Case 6 closes stdout before the start, which gives `NotOpenForWriting` and is still
  an error. `BrokenPipe` is the case of a client that exits while the server runs.
- A `std_dir` without `std.zig` had the same problem (`error: StdNotFound`) and now
  names the directory too.

There is no unit test, because the test runner counts each logged error as a failure.
All cases were checked with the reproduction above, for example:

```
error: cannot open <std_dir>: FileNotFound
error: cannot write to stdout: NotOpenForWriting
error: cannot read stdin: IsDir
```

The cases 2 to 4 are no longer errors since `server-04-missing-langref-stops-everything.md`.

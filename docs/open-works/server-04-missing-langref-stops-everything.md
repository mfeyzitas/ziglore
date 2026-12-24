# A missing or unusual `langref.html` stops the whole server, including the std tools

- Severity: low
- Status: fixed
- Location: `src/docs.zig:18` (`try readLangref`), `src/docs.zig:23` (`try .parse`), `src/docs.zig:91-94` (`langref_paths`)

## Problem

`Docs.load` needs the language reference before it builds the std index. If
`langref.html` is not at `<lib_dir>/../doc/` or `<lib_dir>/../../doc/`, or if
`Langref.parse` does not find `<main>` and at least one heading, startup fails.
`search_std` and `show` for std names do not depend on that file, but they are lost
too.

The std side is tolerant already: `DirLoader.read` logs an unreadable file and
continues, and a file with syntax errors is skipped. The language reference has no
such tolerance.

Only two layouts are known: the official tarball and Homebrew. Not verified: which
real packages put the file in another place (for example a Linux distribution
package with `/usr/lib/zig` and `/usr/share/doc/...`, or a build from source without
the docs). The reproduction uses a fake installation.

## Reproduction

Same setup as in `server-03-failure-messages-hide-cause.md` (`$D`, `$R`, `$BIN`,
fake `zig`), with a complete std and an empty `inst/doc`:

```
REQ='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"show","arguments":{"name":"std.mem.eql"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
printf '%s\n' "$REQ" | PATH=$D/bin:/usr/bin:/bin $BIN; echo "exit=$?"
```

Observed (no line on stdout):

```
error: no doc/langref.html near /private/tmp/claude-501/s/780158971057/scratchpad/review-server/repro/inst/lib
error: LangrefNotFound
exit=1
```

With `langref.html` copied into `inst/doc`, the same request returns the source of
`std.mem.eql`. With a std directory in which `mem.zig` is unreadable and `fmt.zig`
has syntax errors, the server starts, logs 2 warnings and serves 18,975 declarations.

## Why it matters

The value that PLAN.md gives for the server is to check the std API of the installed
version. A user whose Zig installation has no docs, or a future Zig release that
changes the HTML of the language reference, gets no server at all.

## Suggested fix

If the language reference cannot be found or parsed, log a warning with the paths
that were tried and continue with zero sections. Then make `search_langref` and
`show langref:...` return an `isError` text that says that the language reference
was not found for this installation.

## Resolution

`Docs.load` logs a warning and continues with zero sections if `langref.html` is not
found, cannot be read, or has another format. `Docs.langref_problem` keeps the reason.
`search_langref`, and `show` for each name that does not start with `std.`, then return
an `isError` text:

```
The language reference of this Zig installation is not available: no doc/langref.html near <lib_dir>. search_std, and show for names that start with std., still work.
```

A missing standard library still stops the server, because then `zig` itself does not work.

The test "the language reference is found in both layouts, and is optional" uses a
temporary directory, so it also covers the Homebrew path in `langref_paths`, which
`server-07-untested-server-behavior.md` lists as hard to test.

# ziglore: plan for version 0.1

Status: approved. Steps 1 to 4 are done.

An MCP server, written in Zig, that serves the documentation of the Zig version
installed on this machine. It reads local files only and has no dependencies.

## Scope

Three read-only tools:

| Tool | Input | Output |
|---|---|---|
| `search_langref` | `query`, optional `limit` | Matching sections of the language reference: id, title, excerpt |
| `search_std` | `query`, optional `limit` | Matching public declarations: full name, signature, first doc line, `file:line` |
| `show` | `name` | One item in full: a langref section (`langref:defer`) or a declaration (`std.ArrayList`) with its doc comment and source |

Not in 0.1: HTTP transport, resources, prompts, fuzzy or semantic search, an
on-disk index, support for several Zig versions at once.

## Facts measured on 2026-12-24

- `zig env` prints `lib_dir`, `std_dir` and `version` as ZON.
- `langref.html` is 985,457 bytes, with 354 `h2`/`h3`/`h4` headings that have an `id`.
- The language reference uses 5 distinct HTML entities.
- `std` has 563 `.zig` files, 17,210,039 bytes. `std.zig.Ast.parse` parses all of
  them with no errors.
- Walk + read + parse, one run each: 0.45 s in ReleaseSafe, 0.79 s in Debug,
  about 84 MB peak memory. File cache state was not controlled.
- Claude Code 2.1.357 sends `server/discover` (protocol 2026-07-28) first. If that
  fails, it falls back to `initialize` (2025-11-25).
- A server that supports only 2026-07-28 connects, and Claude Code then sends
  `tools/list`. `tools/call` was not tested.

## Decisions

1. **Protocol 2026-07-28 only.** It has no handshake and no session state, so
   each request is handled on its own. Cost: clients that only know older
   revisions cannot connect. They get an error that names the supported version.
2. **Locate the docs with `zig env`**, run once at startup. No hard-coded Homebrew
   path, so the docs follow the active compiler. The language reference is looked
   up relative to `lib_dir`; Homebrew and the official tarball use different layouts.
   If it is missing or has another format, the server starts without it and its tool
   results say why.
3. **Build the index in memory at startup.** An on-disk cache would need
   invalidation, and the measured parse time does not justify that.
4. **Parse `std` with `std.zig.Ast`**, not with text search. It gives exact
   declaration boundaries and doc comments.
5. **Sequential request loop.** One client, short requests.
6. **Two allocators.** An arena that lives as long as the process holds the index.
   A second arena is reset after each request.
7. **stdout carries only protocol messages.** Logs go to stderr.

## Files

| File | Responsibility |
|---|---|
| `src/main.zig` | Startup, wiring, stdin/stdout loop |
| `src/rpc.zig` | JSON-RPC and MCP: parse a request, dispatch, write a response |
| `src/docs.zig` | Run `zig env`, find and load the documentation |
| `src/tools.zig` | Tool definitions, argument checks, text output |
| `src/langref.zig` | HTML to sections, HTML to text, search |
| `src/match.zig` | How a word of a query fits a name or a text, for both searches |
| `src/std_index.zig` | Walk `std`, parse, collect declarations, search |

## Steps

Each step ends with a passing check before the next one starts.

1. **Skeleton.** `zig init`, trimmed, plus `.gitignore`.
   Check: `zig build test` passes.
2. **Protocol.** `server/discover`, `tools/list`, `ping`-style unknown methods, version
   errors, malformed JSON, end of input.
   Check: unit tests on message strings, then `claude mcp list` with an isolated
   config reports "Connected".
3. **Language reference.** Section split, text conversion, `search_langref`, `show`.
   Check: tests on small HTML samples; the real file yields 354 sections minus the
   two page-header entries (`zig-version`, `table-of-contents`).
4. **Standard library.** Index, `search_std`, `show`.
   Check: tests on small Zig samples; `std.ArrayList`, `std.mem.eql` and
   `std.Io.File.stdout` resolve in the real library.
5. **Real use.** Add the server to Claude Code and call all three tools in a session.

## Risks

- **Aliases are the hard part.** `std.ArrayList(T)` is a function that returns
  `array_list.Aligned(T, null)`, so its methods live under another name.
  0.1 follows `@import` and simple `a.b.c` aliases. For a function that returns a type,
  it shows the returned expression as a pointer and indexes the methods inside
  the function that defines the struct. It does not evaluate comptime code.
- **Large results.** `show` on a big struct could return thousands of lines.
  Containers list member signatures instead of full bodies, and output has a size cap
  that says when text was cut.
- **Zig upgrades.** The AST and I/O APIs change between minor versions. `zig` is
  pinned at 0.17.1 in Homebrew, and `build.zig.zon` records the minimum version.

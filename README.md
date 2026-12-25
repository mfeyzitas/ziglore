# ziglore

An MCP server, written in Zig, that gives AI coding assistants the documentation of
the Zig version installed on your machine.

Zig changes its language and standard library between versions, so a model often
suggests APIs that no longer exist. ziglore answers from the files of your own
compiler: the language reference and the source of `std`.

- **Follows the active compiler.** It asks the `zig` in `PATH` where its files are.
- **Local and read-only.** It reads files on disk and makes no network requests.
- **No dependencies.** Only the Zig standard library.

> **This project is written entirely by AI.** The code, the tests and the
> documentation, including this file, were written by Claude Code, the coding agent
> from Anthropic. Review the code before you rely on it.

## Tools

| Tool | Input | Returns |
|---|---|---|
| `search_langref` | `query`, optional `limit` | Matching sections of the language reference, with an excerpt |
| `search_std` | `query`, optional `limit` | Matching public declarations: full name, signature, first doc line, location |
| `show` | `name` | One item in full: a language reference section, or a declaration with its documentation and its source or members |

`limit` is 1 to 50, and 10 by default.

Example: `search_std` with the query `ArrayList append` and the limit 1 returns

```
std.ArrayList.append (function, array_list.zig:1026)
    pub fn append(self: *Self, gpa: Allocator, item: T) Allocator.Error!void
    Extend the list by 1 element. Allocates more memory as necessary.
```

`show` accepts the names that the searches return, such as `std.ArrayList.append` or
`langref:errdefer`.

## Requirements

- Zig 0.17.1 or later, with `zig` in `PATH` when the server runs. Only 0.17.1 has
  been tested.
- An MCP client that supports protocol revision **2026-07-28** over stdio. Clients
  that know only older revisions cannot connect; they get an error that names the
  supported version.

## Build

```sh
zig build -Doptimize=ReleaseSafe
```

The executable is `zig-out/bin/ziglore`.

## Use with Claude Code

From the root of the repository:

```sh
claude mcp add --scope user ziglore -- "$PWD/zig-out/bin/ziglore"
claude mcp get ziglore
```

The second command shows whether the server connects.

## Use with other clients

Configure a stdio server that runs the executable without arguments. Many clients use
a JSON block like this one; the location of the file and the exact keys depend on the
client.

```json
{
  "mcpServers": {
    "ziglore": {
      "command": "/absolute/path/to/ziglore/zig-out/bin/ziglore"
    }
  }
}
```

## Tell the agent to use it

An agent can still write Zig from memory. To prevent that, add a rule to the
instruction file of your project, such as `CLAUDE.md` or `AGENTS.md`:

```markdown
Before you write Zig code, use `search_std` or `search_langref` of the ziglore MCP
server to check that an API exists in the installed Zig version. Use `show` to read
its signature and source.
```

## How it works

1. At startup the server runs `zig env` to find the library directory.
2. It splits `langref.html` into sections. If that file is missing or has an unknown
   format, the server starts without it, and `search_langref` says why.
3. It parses `std` with `std.zig.Ast` and builds an index in memory. Nothing is
   written to disk.
4. It answers newline-delimited JSON-RPC requests on stdin and stdout, one at a time.
   Logs go to stderr.

## Limits

- Search matches words, not meaning. `square root` does not find `std.math.sqrt`.
- ziglore does not evaluate comptime code. `search_std` does not find members that
  exist only inside the branches of an `if` or `switch`.
- One result holds about 40 kB at most. Longer output is cut, and the result says so.
- A query or name can have at most 200 bytes.

## Development

```sh
zig build test
```

[PLAN.md](PLAN.md) records the design decisions. [docs/open-works](docs/open-works)
holds the issues that were found in review, each with its status.

## License

Public domain, under the [Unlicense](LICENSE). Anyone can use, change, sell and
share this project for any purpose, without credit.

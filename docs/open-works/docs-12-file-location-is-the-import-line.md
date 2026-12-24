# The location of a file namespace is the line of its `@import`, not the file

- Severity: low
- Status: fixed
- Location: `src/std_index.zig:516-520` (`writeLocation`), `src/std_index.zig:561-562` and `src/tools.zig:115` (callers that pass the declaration)

## Problem

For a struct, the header of a result shows where the struct is. For a declaration
whose value is a file (`pub const Allocator = @import("mem/Allocator.zig");`), the
header shows the line of the import in the parent file. The path of the file that
holds the fields and members is only in the `@import` text, and that path is
relative to the parent file.

The location is correct for all other kinds: for each of the 19,369 entries, the
reported line of the reported file starts a declaration.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call show '{"name":"std.Io.Reader.Limited"}' | head -4
call search_std '{"query":"Allocator","limit":1}'
```

Observed:

```
std.Io.Reader.Limited (file, Io/Reader.zig:14)

pub const Limited = @import("Reader/Limited.zig")

std.mem.Allocator (file, mem.zig:22)
    pub const Allocator = @import("mem/Allocator.zig")
    The standard memory allocation interface.
```

The members of `std.Io.Reader.Limited` are in `Io/Reader/Limited.zig`. The output
names `Io/Reader.zig:14`, and the reader must join `Io/` and `Reader/Limited.zig`
to get the real path.

## Why it matters

A model that wants to read the source opens the file in the header. For the 328
entries of kind `file`, that is the wrong file. These include the most used types:
`std.mem.Allocator`, `std.Io`, `std.Io.Reader`, `std.Io.Writer`, `std.Io.File`,
`std.Io.Dir`, `std.Build`, `std.Thread`.

## Suggested fix

If `decl.namespace` is the root of a file (`namespace.node == .root`), print
`namespace.file.path` as the location, for example
`std.mem.Allocator (file, mem/Allocator.zig)`. `kind` already makes this test at
`src/std_index.zig:511`.

## Resolution

The location of a declaration that stands for a whole file is the path of that file:
`std.mem.Allocator (file, mem/Allocator.zig)`. This includes `pub const Self = @This();`
at the top level of a file. The line of the import is no longer printed, but the import
itself is, and its parent file is the namespace before the last part of the name.

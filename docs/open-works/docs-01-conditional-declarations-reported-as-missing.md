# Members of a conditional declaration are reported as missing

- Severity: high
- Status: fixed
- Location: `src/std_index.zig:274-288` (`followAliases` stops), `src/std_index.zig:314-360` (`resolve` returns null for `if` and `switch`), `src/std_index.zig:510` (`kind` prints `const`), `src/tools.zig:136-139` (the "Nothing is named" message), `src/tools.zig:103-105` (the "No public declaration" message)

## Problem

A declaration whose value is an `if` or a `switch` is listed but not followed. This
is the documented design (`src/std_index.zig:9-10`). The problem is what the tools
say next:

- `show` prints such a declaration as a plain `const`, with no note that it has
  members that the index cannot list.
- `show` on one of its members answers `Nothing is named "..."`. The name exists.
- `search_std` cannot find the members. Containers that are written inside a branch
  (`.macos => struct { pub const READ = -1; ... }`) are not indexed at all.
- An alias of such a declaration has the same result: `std.posix.AF = system.AF`.

Measured against the compiler on this machine (aarch64-macos), for the names that
the index lists and that the compiler can evaluate:

| Area | Namespaces that the index did not follow | Public declarations inside them |
|---|---|---|
| all of `std` except `std.c` | 154 | 1831 |
| `std.c` (constants only) | 90 | 639 |

Examples: `std.posix.system` (901 members), every `std.posix.X = system.X`
(131 declarations, for example `AF`, `SOCK`, `O`, `S`, `SIG`), `std.c.AF`,
`std.c.SOCK`, `std.c.NOTE`, `std.Io.Evented`, `std.Io.File.Permissions`,
`std.Io.Dir.Permissions`, `std.debug.SelfInfo`, `std.elf.Sym`.

In the namespaces that the index does follow, the result is correct: 3564 non-generic
namespaces and 34 generic types have exactly the public names that the compiler
reports.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call show '{"name":"std.posix.AF.INET6"}'
call show '{"name":"std.Io.Evented.init"}'
call show '{"name":"std.posix.AF"}'
call search_std '{"query":"NOTE EXIT","limit":2}'
call search_std '{"query":"AF INET6","limit":3}'
```

Observed:

```
Nothing is named "std.posix.AF.INET6". Use search_std or search_langref to find the name.
Nothing is named "std.Io.Evented.init". Use search_std or search_langref to find the name.
std.posix.AF (const, posix.zig:76)

pub const AF = system.AF

std.crypto.sign.Ed25519.KeyPair.fromSecretKey (function, crypto/25519/ed25519.zig:354)
    pub fn fromSecretKey(secret_key: SecretKey) (NonCanonicalError || EncodingError || IdentityElementError)!KeyPair
    Create a key pair from an existing secret key.

std.os.linux.AF.INET6 (const, os/linux.zig:5131)
    pub const INET6 = PF.INET6
std.os.windows.ws2_32.AF.INET6 (const, os/windows/ws2_32.zig:65)
    pub const INET6 = 23
```

The compiler says that the names exist:

```
const std = @import("std");
pub fn main() void {
    std.debug.print("{d} {d} {d} {s} {s}\n", .{ std.posix.AF.INET6, std.c.SOCK.STREAM, std.c.NOTE.EXIT, @typeName(std.Io.Evented), @tagName(std.Io.File.Permissions.default_file) });
    std.debug.print("{any}\n", .{@hasDecl(std.Io.Evented, "init")});
}
```

`zig run` prints:

```
30 1 2147483648 Io.Dispatch default_file
true
```

## Why it matters

The description of `search_std` tells the model to use it "to check that an API
exists". For the POSIX and libc constants and for `std.Io.Evented`, the answer is
"it does not exist", which is false. The search for `AF INET6` returns only the
Linux and Windows constants, so a model on macOS gets a wrong name with no warning.

## Suggested fix

1. Say it. If the value of a declaration is an `if`, a `switch`, or a path that
   cannot be resolved, mark it in `kind` (for example `const, not followed`) and add
   one line to `show`: "The value depends on a compile-time condition. Its members
   are not listed."
2. Make the not-found message exact. `StdIndex.find` can return the longest prefix
   that resolved. If that prefix is a declaration that was not followed, answer
   "std.posix.AF exists, but its members cannot be listed", and print its
   definition. Do not answer "Nothing is named".
3. Optional, larger: index the container literals inside the branches of an `if` or
   `switch`, and show them as alternatives with the text of their condition. This
   makes `READ`, `EXIT` and `INET6` searchable. It does not need compile-time
   evaluation.

## Resolution

Parts 1 and 2 are done.

- A declaration whose value is an `if`, `switch` or `orelse`, or a path through one
  (`system.AF`), has the kind `conditional const`. `show` says that its members are not
  listed, and for a path also where the condition is.
- `StdIndex.lookup` returns how far a name could be followed. If it stops at a
  declaration without known members, `show` answers "std.posix.AF exists, but its
  members cannot be listed, so "INET6" can exist too" and prints that declaration.
  This also covers values such as `std.testing.allocator` and error sets.

A declaration with a type annotation other than `type` is a value and is not marked.

Part 3 stays open: the containers inside the branches are not indexed, so `search_std`
does not find `INET6` in `std.c.AF`. One declaration would need several namespaces, and
both `find` and the entry names assume that it has one. `show std.c.AF` prints all
branches in full.

# A re-exported function shows the alias line, not its signature

- Severity: medium
- Status: fixed
- Location: `src/tools.zig:117` (`writeSignature(out, decl)` in `writeMatch`), `src/std_index.zig:616` (the same call in `writeMembers`)

## Problem

`search_std` and the member list of `show` print the signature of the declaration
itself. If the declaration is an alias, that is the alias line:
`pub const parseFromSlice = @import("json/static.zig").parseFromSlice`. The header
of the same result uses the target (`function, json/static.zig:74`), so the two
lines of one result describe different declarations.

The index has 472 public aliases of functions. Many are the names that users call:
`std.json.parseFromSlice` and the other 8 `std.json.parse*` functions,
`std.fmt.parseFloat`, `std.math.sqrt`, `std.log.info`, `std.log.err`,
`std.hash.autoHash`, `std.sort.pdq`.

`PLAN.md` says that `search_std` returns the "signature".

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call search_std '{"query":"parseFromSlice","limit":1}'
call search_std '{"query":"sqrt","limit":1}'
call show '{"name":"std.json"}' | grep -n "parseFromSlice ="
```

Observed:

```
std.json.parseFromSlice (function, json/static.zig:74)
    pub const parseFromSlice = @import("json/static.zig").parseFromSlice
    Parses the json document from `s` and returns the result packaged in a `std.json.Parsed`.

std.math.sqrt (function, math/sqrt.zig:15)
    pub const sqrt = @import("math/sqrt.zig").sqrt
    Returns the square root of x.

34:    pub const parseFromSlice = @import("json/static.zig").parseFromSlice  // Parses the json document from `s` and returns the result packaged in a `std.json.Parsed`.
```

## Why it matters

The description of the tool says "how to call it". For these functions the model
gets no parameters and no return type, and needs one `show` call for each function.

## Suggested fix

In `writeMatch` and `writeMembers`, if `decl.target != decl` and the target is a
function, write the signature of the target. The alias line adds nothing there,
because the header already gives the public name and the real location. Keep the
alias line for `show` of the alias itself (`src/std_index.zig:564-568` does this
already).

## Resolution

`search_std` and the member lists of `show` write the signature of the function, with
the name of the alias, because that is the name to call: `pub const lastIndexOfAny =
findLastAny` becomes `pub fn lastIndexOfAny(comptime T: type, ...) ?usize`. In 104 of
the 513 aliases the two names differ. `show` of the alias itself still has the
line "Alias: ...".

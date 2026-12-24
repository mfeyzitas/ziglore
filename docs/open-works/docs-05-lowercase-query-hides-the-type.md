# A lower-case query puts small functions above the main type

- Severity: medium
- Status: fixed
- Location: `src/std_index.zig:131-134` (110 points for the same case, 100 for another case), `src/std_index.zig:152` (the only other term is depth)

## Problem

A word that is equal to the last part of a name gets 110 points if the case is the
same and 100 if it is not. Nothing in the score separates a type or a file from a
one-line function. So for the query `allocator`, 11 declarations with the name
`allocator` are above `std.mem.Allocator`. With the default limit of 10
the type is not in the result.

Position of the main type in the result:

| Query | Type | Position |
|---|---|---|
| `allocator` | `std.mem.Allocator` | 12 |
| `random` | `std.Random` | 13 |
| `reader` | `std.Io.Reader` | 6 |
| `io` | `std.Io` | 6 |
| `Allocator` | `std.mem.Allocator` | 1 |

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call search_std '{"query":"allocator","limit":3}' | grep -v '^    '
call search_std '{"query":"allocator","limit":50}' | grep -v '^    ' | grep -n '^std.mem.Allocator ('
call search_std '{"query":"random","limit":50}' | grep -v '^    ' | grep -n '^std.Random ('
```

Observed (the number before the colon is the position in the result):

```
std.BufSet.allocator (function, buf_set.zig:69)
std.testing.allocator (const, testing.zig:21)
std.Io.Dispatch.allocator (function, Io/Dispatch.zig:292)

12:std.mem.Allocator (file, mem.zig:22)
13:std.Random (file, std.zig:26)
```

## Why it matters

`allocator` is one of the first words that a user of Zig searches for. A model
writes lower-case words in most queries. The answer that it needs is the type and
its methods, and it gets `std.BufSet.allocator`.

## Suggested fix

Tested on a copy of the source, with these 2 changes in `scoreEntry`:

- 101 points for the same case, in place of 110. The case then decides only between
  equal candidates.
- `if (entry.decl.namespace != null) score += 5;` so that a type or a file wins over
  a function or a constant with the same name.

Result of the trial: the first hit is `std.mem.Allocator` for `allocator`,
`std.Random` for `random`, `std.Io.Reader` for `reader` and `std.Io` for `io`. The
first hits for `print`, `append` and `eql` did not change. `zig build test` passed.

## Resolution

The new ranking of docs-02 fixes this issue too. Case does not count at all, and a
declaration that has members gets 10 % more. `std.mem.Allocator`, `std.Random`,
`std.Io.Reader` and `std.Io` are the first result for `allocator`, `random`, `reader`
and `io`.

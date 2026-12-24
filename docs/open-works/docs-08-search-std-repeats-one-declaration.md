# `search_std` lists one declaration several times, once for each alias

- Severity: low
- Status: fixed
- Location: `src/std_index.zig:98-117` (`search` has no check for equal targets)

## Problem

Each public name is an entry. `std.StringHashMap` and `std.hash_map.StringHashMap`
are 2 entries for 1 function, and both are in the result. Each copy uses one of the
positions of `limit`. The header of both lines shows the same `file:line`, so the
second line gives the model nothing.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call search_std '{"query":"StringHashMap","limit":10}' | grep -v '^    '
call search_std '{"query":"hash map","limit":3}' | grep -v '^    '
```

Observed:

```
std.StringHashMap (generic type, hash_map.zig:64)
std.hash_map.StringHashMap (generic type, hash_map.zig:64)
std.StringHashMapUnmanaged (generic type, hash_map.zig:70)
std.hash_map.StringHashMapUnmanaged (generic type, hash_map.zig:70)

std.HashMap (generic type, hash_map.zig:135)
std.hash_map (file, std.zig:86)
std.hash_map.HashMap (generic type, hash_map.zig:135)
```

Other pairs that were seen: `std.json.Token` and `std.json.Scanner.Token`,
`std.json.Diagnostics` and `std.json.Scanner.Diagnostics`, `std.zig.parseNumberLiteral`
and `std.zig.number_literal.parseNumberLiteral`.

## Why it matters

With the default limit of 10, each copy removes one different declaration from the
result. The cost is small for one query, and it is present in most queries for a
type that `std.zig` re-exports.

## Suggested fix

After the sort in `search`, skip a match whose `entry.decl.target` is equal to the
target of a match that is already in the result. The sort order already puts the
shorter name first. Stop when `limit` matches are collected.

## Resolution

As suggested: after the sort, `search` skips a match whose target is already in the
result. The name that fits the query best stays, so a query for the name of an alias
still finds that alias.

# `show` gives the model little help after a near miss or a cut

- Severity: low
- Status: fixed
- Location: `src/tools.zig:50` (description of `show`), `src/tools.zig:127` (lookup), `src/tools.zig:132` (cut message), `src/tools.zig:137` (error message)

## Problem

Three cases, all seen with the real documentation of Zig 0.17.1.

1. **A std name without `std.`** is not found, and the error does not say that the
   prefix is required. A model writes `ArrayList` or `mem.eql` as often as
   `std.ArrayList`.
2. **`std` itself** cannot be shown. The description says that `show` works "for a
   type or file", `show std.mem` works, and `std` is the root file.
3. **A cut hides member names.** `show` prints the list of public members and cuts
   the text at 40,000 bytes. The message then says "Use show with the full name of
   one member", but the names after the cut are exactly the ones that the model
   cannot see. Of the 20,073 names that can be shown, 19 are cut.

## Reproduction

`$BIN` is ziglore. Each call of the helper is one `show` request; it prints the
start and the end of the result text.

```
show() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"show","arguments":{"name":"%s"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" | $BIN 2>/dev/null | python3 -c 'import json,sys; r=json.load(sys.stdin)["result"]; t=r["content"][0]["text"]; print("isError:", r["isError"], "| bytes:", len(t.encode())); print(t[:90]); print("...", t[-110:]) if len(t) > 200 else None'; }
show ArrayList; show mem.eql; show std; show std.os.linux
```

Observed:

```
isError: True | bytes: 80
Nothing is named "ArrayList". Use search_std or search_langref to find the name.
isError: True | bytes: 78
Nothing is named "mem.eql". Use search_std or search_langref to find the name.
isError: True | bytes: 74
Nothing is named "std". Use search_std or search_langref to find the name.
isError: False | bytes: 40093
std.os.linux (file, os.zig:5)

This file provides the system interface functions for Linux
... rinfo = extern st

[Cut: the first 40000 of 54800 bytes are shown. Use show with the full name of one member.]
```

## Why it matters

The model recovers from cases 1 and 2 with an extra `search_std` call, so the cost
is one wasted round trip and some context. In case 3 it does not know that
`search_std` is the way to reach the hidden members, and it can conclude that a
declaration does not exist.

## Suggested fix

- If the name is not found and does not start with `std.` or `langref:`, try it
  again with `std.` in front. Or add to the error text: "Names of the standard
  library start with `std.`".
- Make `std` resolve to the root file.
- Change the cut message to: "Use search_std to find the other members of <name>,
  then show with the full name of one member."

## Resolution

- A name that is neither in `std` nor in the language reference is tried again with
  `std.` in front. The language reference goes first, so `log` is `@log`, and
  `std.log` needs its full name. `C` and `debug` are the only other names of this kind.
- `show std` lists the public members of `std.zig`.
- The message after a cut list names `search_std` as the way to the other members.
  docs-10 covers the items that have no members.

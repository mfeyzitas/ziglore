# `show` says "Nothing is named" for fields and for `Type(args)`

- Severity: low
- Status: fixed
- Location: `src/std_index.zig:81-93` (`find`), `src/tools.zig:136-139` (the message)

## Problem

`show` has one answer for every name that `find` does not resolve. In 2 cases the
name is reasonable and the answer misleads:

1. **A field or an enum tag.** `std.ArrayList.items` and `std.math.Order.gt` exist.
   They are not declarations, so they have no entry. `show` of the parent prints
   them under "Fields".
2. **A name with arguments.** `std.ArrayList(u8).append` is how the name is written
   in code. The index name is `std.ArrayList.append`.

Related cases are in other files: members of a declaration that the index cannot
follow (docs-01), and a name without `std.` and the name `std` itself
(`server-06-show-guidance-for-the-model.md`).

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call show '{"name":"std.ArrayList.items"}'
call show '{"name":"std.math.Order.gt"}'
call show '{"name":"std.ArrayList(u8).append"}'
```

Observed:

```
Nothing is named "std.ArrayList.items". Use search_std or search_langref to find the name.
Nothing is named "std.math.Order.gt". Use search_std or search_langref to find the name.
Nothing is named "std.ArrayList(u8).append". Use search_std or search_langref to find the name.
```

## Why it matters

A model reads "Nothing is named std.ArrayList.items" as "this field does not exist
in this version", and that is false. The next step that the message proposes,
`search_std`, does not find fields either.

## Suggested fix

- Let `find` report how far it came: the last declaration that resolved and the
  first segment that did not. The message can then say: "std.ArrayList has no public
  declaration `items`. Use show std.ArrayList to see its fields and members."
- Before the lookup, remove each `(...)` group from the name, so
  `std.ArrayList(u8).append` becomes `std.ArrayList.append`.

## Resolution

- `show` of a field or an enum tag prints the field with its doc comment and location.
- Each `(...)` group is removed from the name before the lookup, for `std` and for the
  language reference.
- `error` also finds a member or field with the name `@"error"`.
- Any other name gets "std.Io has no public declaration or field "nope"", with the last
  part of the name that exists (added with docs-01).

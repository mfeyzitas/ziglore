# The size cap of `show` gives wrong advice for a function and hides the members of a large enum

- Severity: low
- Status: fixed
- Location: `src/tools.zig:127-133` (the cut and its message), `src/std_index.zig:592-621` (`writeMembers`: all fields first, then the members)

## Problem

The sizes are good in general. Of 19,369 entries, the output of `show` has a median
of 224 bytes, 99% are below 7,000 bytes, and 19 are above the cap of 40,000 bytes.
The largest section of the language reference is 23,144 bytes, so no section is
cut.

`server-06-show-guidance-for-the-model.md` reports that the cut hides member names
of a large namespace such as `std.os.linux`. 2 more cases have another cause:

- **Functions and constants.** 11 of the 19 are one function or one constant, such
  as `std.zig.llvm.Builder.toBitcode` (103,970 bytes) and
  `std.Target.x86.all_features`. The message says "Use show with the full name of
  one member". They have no members, so the model has no next step.
- **Enums with many fields.** `writeMembers` prints all fields before the first
  member. For `std.os.windows.Win32Error` and `std.os.windows.NTSTATUS` the fields
  alone are larger than the cap, so the heading "Public members" and every member
  are removed.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call show '{"name":"std.zig.llvm.Builder.toBitcode"}' | tail -1
call show '{"name":"std.os.windows.Win32Error"}' | grep -c "Public members"
call show '{"name":"std.os.windows.Win32Error"}' | tail -1
```

Observed:

```
[Cut: the first 40000 of 103970 bytes are shown. Use show with the full name of one member.]
0
[Cut: the first 40000 of 159759 bytes are shown. Use show with the full name of one member.]
```

## Why it matters

11 functions or constants and 4 names of large enums are affected, and none of
them is a common one. The message is the
only guide that the model has at that point, and for these names it cannot be
followed.

## Suggested fix

- For a declaration without a namespace, cut at the end of a line and use another
  message: "Cut: the first N of M bytes are shown. The source is at file:line."
- For a namespace, print the public members before the fields, or give the fields
  a part of the cap (for example a half) and say how many fields were left out.

## Resolution

- A cut result ends at the end of a line. For a declaration without members, the message
  names the source: "The source is at zig/llvm/Builder.zig:14607 in the standard library."
- The fields of one type get at most 35,000 bytes. After that, `show` says how many
  fields are left out and prints the public members. `show` of one field works
  (docs-09). The limit is below the cap of 40,000 so that the members fit, and above
  the size of the largest enum that was complete before, `std.zig.Ast.Node.Tag`.

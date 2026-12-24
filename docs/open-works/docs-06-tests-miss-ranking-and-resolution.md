# The tests still pass when ranking, naming or `@This()` is broken

- Severity: medium
- Status: partly fixed (search is done; see Resolution)
- Location: `src/std_index.zig:824-844` (search test), `src/std_index.zig:735-763` (names test), `src/tools.zig:205-217` (`search_std` test), `src/langref.zig:413-417` and `src/langref.zig:447-461` (list and search tests)

## Problem

14 one-line changes were made, one at a time, on a copy of the source, and
`zig build test` was run for each. 2 changes made a test fail. With the other 12
all 26 tests passed, so no test checks that behavior.

`server-07-untested-server-behavior.md` has the same kind of table for the server.
It already covers the size cap of `show` and the indentation of subsections, so
they are not repeated here.

| Change | Line | Tests |
|---|---|---|
| `@This()` resolves to nothing | `src/std_index.zig:348` | pass |
| A namespace that only a deprecated name reaches gets no name | `src/std_index.zig:224` | pass |
| No penalty for a deprecated name | `src/std_index.zig:153` | pass |
| No penalty for depth | `src/std_index.zig:152` | pass |
| Same case: 100 points in place of 110 | `src/std_index.zig:132` | pass |
| Start of a name: 40 points in place of 50 | `src/std_index.zig:136` | pass |
| Whole path segment: 15 points in place of 35 | `src/std_index.zig:140` | pass |
| No doc comment from the target of an alias | `src/std_index.zig:268` | pass |
| A long value is never cut in a signature | `src/std_index.zig:538` | pass |
| No cap on the count of a word in a section | `src/langref.zig:139` | pass |
| The excerpt is never cut | `src/langref.zig:168` | pass |
| The list depth never goes down | `src/langref.zig:268` | pass |
| The first `return` of a type function is used, not the last | `src/std_index.zig:462` | fail |
| The title of a section has no weight | `src/langref.zig:140` | fail |

Two tests pass for another reason than their text says:

- `src/std_index.zig:824` has the name "search prefers names, then short and current
  ones". No case in it needs the "short" rule (line 152) or the "current" rule
  (line 153): both can be removed.
- `src/tools.zig:207` searches for `dynamic value`. The word `dynamic` matches no
  entry of the test library. The result is the result of `value` alone, and the query
  `zebra value` gives the same hits and the same scores.

## Reproduction

One change as an example. Work on a copy, not in the repository. `COPY` is an
empty scratch directory; run the first line in the repository root:

```
mkdir -p "$COPY" && cp -R src build.zig build.zig.zon "$COPY"/ && cd "$COPY"
sed -i '' 's|if (isDeprecated(entry.decl)) score -= 40;||' src/std_index.zig
zig build test; echo "exit code $?"
```

Observed:

```
exit code 0
```

For the second point, a test file that imports `src/std_index.zig` as the module
`idx` and prints the result of `StdIndex.search` on `TestLoader`:

```
query 'dynamic': 0 matches
query 'value': 2 matches std.json.Value(194) std.json.Value.dump(26)
query 'dynamic value': 2 matches std.json.Value(94) std.json.Value.dump(26)
query 'zebra value': 2 matches std.json.Value(94) std.json.Value.dump(26)
```

## Why it matters

The ranking has 10 hand-chosen numbers (`src/std_index.zig:131-153`). The open issues docs-02 and docs-05 change
them. Without tests on the order of results, a change that fixes one query can
break another, and nothing reports it. The `@This()` case is the base of every
`const Self = @This();` alias in the library, and it is untested.

## Suggested fix

- Search: add cases to the table at `src/std_index.zig:829` where two entries
  compete and only one rule decides: a deprecated name against a current one with
  the same last part, a deep name against a short one, the same case against another
  case, a start of a name against a middle. This needs 3 or 4 more declarations in
  `TestLoader`.
- `@This()`: add `pub const Self = @This();` to a container of `TestLoader` and
  check that `find("std.ArrayList.Self.append")` returns the same declaration.
- Deprecated-only name: add a file that only a deprecated declaration imports, and
  check that its members have entries.
- The cut of a long value in a signature (`src/std_index.zig:538`): add one
  constant with a value above 160 bytes to `TestLoader`.
- `src/tools.zig:207`: use a query whose 2 words both match, for example `json value`.

## Resolution

Search. The new ranking of docs-02 replaced the scoring rules in the table. The rules
that exist now have tests, and each test was seen to fail with its rule removed:

| Rule | Test |
|---|---|
| Deprecated name, depth, type before function, complete name, rare word, old name | "search order" in `src/std_index.zig`, one case for each |
| One result for each declaration | "search lists a declaration once, under the best name" |
| Whole word before start of a word before other places, abbreviations | "fitName prefers whole words, ..." in `src/match.zig` |
| Cap on the count of a word in a section | "a long section does not win only because ..." in `src/langref.zig` |
| Choice and length of the excerpt | "the excerpt is the line of the rarest word, ..." |

"Same case" has no test, because case has no effect on the order now. The competing
declarations are in `SearchLoader`, a separate library, so `TestLoader` did not change.
The two tests that passed for the wrong reason are corrected: "search order" replaces
the first, and `search_std` in `src/tools.zig` uses two words that both match.

Not part of this change, and done on other branches: `@This()`, names that only a
deprecated name reaches, the doc comment of an alias target, and the cut of a long
value (`fix/answers`); the list depth in the Renderer (`fix/server`).

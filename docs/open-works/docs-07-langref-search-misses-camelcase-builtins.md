# `search_langref`: words do not match inside the names of builtin functions

- Severity: low
- Status: fixed
- Location: `src/langref.zig:144-151` (`findTerm`), `src/langref.zig:99-101` (title weight)

## Problem

`findTerm` matches a word only at the start of a word, and a word starts after a
byte that is not a letter, a digit or `_`. The title `@intFromFloat` is then one
word, `intFromFloat`. The query word `float` does not match it, so the section
gets no title weight for `float`. Sections with a prose title, such as
"Type Coercion: Int to Float", get the title weight for every word.

Queries that describe a builtin function by its parts put that function low:

| Query | Section that answers it | Position |
|---|---|---|
| `float to int` | `@intFromFloat` | 19 |
| `pointer to int` | `@intFromPtr` | 23 |
| `compile error` | `@compileError` | 13 |

If the first part of the name is the first word of the query, the search works:
`size of type` gives `@sizeOf` at position 1, and `byte swap` gives `@byteSwap` at
position 1.

59 queries were tried in total. The others gave a good first page, so the ranking
method of this tool is sound.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
for q in "float to int" "pointer to int" "compile error"; do call search_langref "{\"query\":\"$q\",\"limit\":50}" | grep -v '^    ' | grep -n 'intFromFloat\|intFromPtr\|compileError' | head -1; done
call search_langref '{"query":"float to int","limit":3}' | grep -v '^    '
```

Observed:

```
19:langref:intFromFloat (@intFromFloat)
23:langref:intFromPtr (@intFromPtr)
13:langref:compileError (@compileError)
langref:Type-Coercion-Int-to-Float (Type Coercion: Int to Float)
langref:Out-of-Bounds-Float-to-Integer-Cast (Out of Bounds Float to Integer Cast)
langref:Type-Coercion-Integer-and-Float-Widening (Type Coercion: Integer and Float Widening)
```

## Why it matters

"How do I convert a float to an int" is a common first question, because Zig has no
cast syntax. The answer is `@intFromFloat`. The first hit, "Type Coercion: Int to
Float", is about the opposite direction.

## Suggested fix

In `findTerm`, also accept a match that starts at an upper-case letter that follows
a lower-case letter (`intFromFloat` has the word starts `int`, `From`, `Float`).
This is a general rule for camelCase and needs no list of names. Add a test with a
heading such as `@intFromFloat` and the query `float`. This was not tested.

## Resolution

Words start at capitals and after underscores now, in titles and in the text. The
title is scored with the rules for names in `src/match.zig`, which `search_std` uses
too: `@compileError` is a better answer for "compile error" than a longer title that
has the same words. Punctuation around a word is ignored ("int?"), and terms such as
`.?` still work.

| Query | Position before | Position after |
|---|---|---|
| `float to int` | 19 | 3 |
| `pointer to int` | 23 | 24 |
| `compile error` | 13 | 1 |

`pointer to int` needs the knowledge that `Ptr` means "pointer", which no general rule
gives. Of 46 queries with an expected answer, 41 have it in the first 3 results (32
before) and 44 in the first 10 (38 before). `comptime`, `what does orelse do` and
`anytype` each moved down one position.

# `search_std`: one extra word replaces the good results with unrelated ones

- Severity: medium
- Status: open
- Location: `src/std_index.zig:98-109` (only the entries with the most matched words stay), `src/std_index.zig:129` (the words), `src/std_index.zig:131-146` (each word is a plain substring; all words have equal weight)

## Problem

Three properties of the scoring act together:

1. **Hard filter on the number of matched words.** An entry that matches 2 words in
   the weakest way (a substring of a doc comment, 10 points each) removes every entry
   that matches 1 word exactly.
2. **Each word is a raw substring, of any length.** `a`, `I`, `to`, `u8` and `std`
   match thousands of names, paths and doc comments. `std` matches every entry,
   because every path starts with `std`.
3. **All words have equal weight.** A common word that is exactly equal to a name
   (`string`, 110 points) wins over a rare word that is the start of a name
   (`split`, 50 points).

The result: a query in the form that a model writes (`std.ArrayList(u8).append`), a
question in English, or a query of two common words returns unrelated declarations.
Each of these queries works if the extra word is removed.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call search_std '{"query":"std.ArrayList(u8).append","limit":3}' | grep -v '^    '
call search_std '{"query":"how do I append to an ArrayList","limit":3}' | grep -v '^    '
call search_std '{"query":"split string","limit":3}' | grep -v '^    '
call search_std '{"query":"random number","limit":10}' | grep -v '^    '
call search_std '{"query":"ArrayList append","limit":1}' | grep -v '^    '
```

Observed (one blank line between the queries):

```
std.debug.SelfInfo (const, debug.zig:64)

std.fs.path.relativeAppend (function, fs/path.zig:1644)
std.Build.findProgram (function, Build.zig:1621)
std.Build.findProgramLazy (function, Build.zig:1597)

std.dwarf.FORM.string (const, dwarf/FORM.zig:7)
std.zon.Serializer.string (function, zon/Serializer.zig:412)
std.Io.Threaded.WindowsPathSpace.string (function, Io/Threaded.zig:6996)

std.Io.random (function, Io.zig:2674)
std.Random.ChaCha (file, Random.zig:19)
std.Random.DefaultCsprng (file, Random.zig:19)
std.Random.DefaultPrng (file, Random.zig:24)
std.Random.Sfc64 (file, Random.zig:25)
std.Random.SplitMix64 (file, Random.zig:27)
std.Random.uintLessThan (function, Random.zig:159)
std.lang.CompilerBackend (enum, lang.zig:1280)
std.macho.uuid_command (struct, macho.zig:67)
std.crypto.nacl.Box (struct, crypto/salsa20.zig:488)

std.ArrayList.append (function, array_list.zig:1026)
```

- Query 1 and 2: `std.ArrayList.append` is absent. The last query proves that the
  two useful words alone find it.
- Query 3: `std.mem.splitScalar` is absent. With `"limit":50` the first
  `std.mem.split*` function is at position 24.
- Query 4: `std.Random` itself is absent, and `std.lang.CompilerBackend`,
  `std.macho.uuid_command` and `std.crypto.nacl.Box` are present.

87 queries were tried in total. Others that have the same cause: `ArrayList(u8)`,
`fs cwd`, `current time`, `format string`, `print to stdout`.

## Why it matters

The caller is a language model. It writes full expressions and short questions, not
tuned keywords. A result that is confident and unrelated costs a second call, or
the model accepts a wrong API.

## Suggested fix

Use the method that `src/langref.zig:85-135` already uses, so both tools behave the
same:

- Give each word a weight from its rarity: count the entries that it matches, and
  use a weight such as `log(1 + total / matches)`. `std`, `a` and `to` then get a
  weight near zero and need no stop list.
- Add the weighted scores. Do not filter on the number of matched words.
- Match a word in a doc comment only at the start of a word (the function
  `findTerm` in `src/langref.zig:144` does this).

This was not tested. Check it against the 7 cases of the present test and the
queries above.

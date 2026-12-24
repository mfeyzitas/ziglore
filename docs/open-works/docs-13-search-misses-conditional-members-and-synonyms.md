# Search cannot find members of conditional declarations, or synonyms

- Severity: medium
- Status: open
- Location: `src/std_index.zig` (`Builder.resolve`, `StdIndex.search`)

This file holds what the fixes of docs-01 and docs-02 left open.

## Problem

1. Containers inside the branches of an `if` or `switch` are not indexed (part 3 of
   docs-01). `show std.posix.AF.INET6` explains this, but `search_std` does not: `AF INET6`
   returns only the Linux and Windows names, also on macOS.
2. Search matches words, not meaning. These queries do not have the expected answer in
   the first 10 results: `square root`, `password hash`, `iterate over hash map`,
   `detect memory leak`, `compare strings`, `int to string`, `command line arguments`.

## Why it matters

A model can take a missing search result as proof that an API does not exist.

## Suggested fix

For 1, index the containers of each branch under the name of the declaration, and show
the condition. One declaration then has several namespaces, so `Decl.namespace` must
become a list. For 2, a short list of synonyms (`format` and `fmt`, `pointer` and `ptr`)
can help. Measure it with a set of queries before and after.

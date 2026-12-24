# Language reference text: tables with code or lists in a cell break into many lines

- Severity: low
- Status: open
- Location: `src/langref.zig:264-319` (`Renderer.tag`: `.pre` at 298-308, `.li` at 270-277, `.td` at 291-297, `.ul, .ol` at 266-269)

## Problem

The conversion is correct and readable for the usual content: paragraphs, code
blocks with their file name, shell output, inline code, simple tables (for example
"Primitive Types"), definition lists and nested lists. All 352 sections were
converted. No HTML entity is left in the output, and no tag is, except the tags that
are part of a code example.

3 details are weak:

1. **A code block or a list inside a table cell.** The cell keeps the line breaks
   and the fences of the block, so one table row becomes about 6 lines and the `|`
   separators are in the middle of lines. This affects "Table of Operators" (7,897
   bytes, 282 lines) and "Keyword Reference" (7,773 bytes). The excerpt of a search
   hit in such a table can then start with a fence and a `|`.
2. **The ordered list.** The one `<ol>` of the document (the "flow chart" in
   "Choosing an Allocator") is printed with `-` markers. The text calls it a flow
   chart, so the order has meaning.
3. **Links.** The text of a link is kept and its target is dropped. For the 38
   external links this loses the address: "Also see #5185" in "Primitive Types"
   gives no way to find issue 5185. Links to other sections work in practice,
   because `show` accepts the title of a section.

## Reproduction

```
call() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"%s","arguments":%s,"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}\n' "$1" "$2" | ziglore 2>/dev/null | jq -r '.result.content[0].text'; }
call show '{"name":"langref:Table-of-Operators"}' | sed -n 3,12p
call show '{"name":"langref:Choosing-an-Allocator"}' | sed -n 5,6p | cut -c1-80
call show '{"name":"langref:Primitive-Types"}' | grep 5185
grep -o '<a href="[^"]*">#5185</a>' "$(zig env | sed -n 's/.*\.lib_dir = "\(.*\)",/\1/p')/../../doc/langref.html"
```

Observed:

```
| Name | Syntax | Types | Remarks | Example |
| Addition | ```
a + b
a += b
``` | - Integers
- Floats | - Can cause overflow for integers.
- Invokes Peer Type Resolution for the operands.
- See also @addWithOverflow. | ```
2 + 5 == 7
``` |
- Are you making a library? In this case, best to accept an `Allocator` as a par
- Are you linking libc? In this case, `std.heap.c_allocator` is likely the right
| `usize` | `uintptr_t`, `size_t` | unsigned pointer sized integer. Also see #5185 |
<a href="https://github.com/ziglang/zig/issues/5185">#5185</a>
```

## Why it matters

A model can still read the operator table, so no fact is lost there. The cost is
tokens and a small risk that a row is read with the wrong column. The operator
table is one of the sections that a beginner opens first.

## Suggested fix

- Add a table-cell state to `Renderer`. Inside a cell, write a `<pre>` as inline
  code and join its lines with `; `, and join list items with `; ` in place of a
  line break. One row is then one line.
- Count the items of an `<ol>` and write `1.`, `2.` as the marker.
- For a link whose `href` starts with `http`, write the address in parentheses
  after the text.

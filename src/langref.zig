//! The language reference: splits `langref.html` into sections, converts each one to
//! plain text, and searches them.
//!
//! This is not a general HTML parser. It handles the tags and entities that the Zig
//! documentation generator emits, and ignores tags that it does not know.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const match = @import("match.zig");

pub const Section = struct {
    /// The HTML anchor, for example `Doc-Comments`.
    id: []const u8,
    title: []const u8,
    /// Heading level, 2 to 4. A section contains the deeper sections that follow it.
    level: u8,
    /// Text up to the next heading, so the text of subsections is not repeated here.
    text: []const u8,
};

pub const Match = struct {
    section: *const Section,
    score: f32,
    excerpt: []const u8,
};

pub const Langref = struct {
    sections: []const Section,

    /// The sections keep slices of `html`, so both `html` and `arena` must outlive
    /// the result.
    pub fn parse(arena: Allocator, html: []const u8) !Langref {
        // Headings before <main> belong to the navigation, not to the document.
        const main_start = mem.find(u8, html, "<main") orelse return error.UnexpectedLangrefFormat;
        const main_end = mem.findPos(u8, html, main_start, "</main>") orelse return error.UnexpectedLangrefFormat;
        const body = html[main_start..main_end];

        var sections: std.ArrayList(Section) = .empty;
        var next = findHeading(body, 0);
        while (next) |heading| {
            next = findHeading(body, heading.end);
            const text_end = if (next) |following| following.start else body.len;
            const title = try toText(arena, heading.content);
            try sections.append(arena, .{
                .id = heading.id,
                // Each heading ends with a "§" link to itself.
                .title = mem.trimEnd(u8, title, " §"),
                .level = heading.level,
                .text = try toText(arena, body[heading.end..text_end]),
            });
        }
        if (sections.items.len == 0) return error.UnexpectedLangrefFormat;
        return .{ .sections = sections.items };
    }

    /// Finds a section by id or title: `Doc-Comments`, `Doc Comments`,
    /// `addWithOverflow` and `@addWithOverflow` all work. Case matters only when
    /// needed: `struct` is the type and `Struct` is the builtin `@Struct`.
    pub fn find(langref: Langref, name: []const u8) ?*const Section {
        for (langref.sections) |*section| {
            if (mem.eql(u8, section.id, name) or mem.eql(u8, section.title, name)) return section;
        }
        for (langref.sections) |*section| {
            if (std.ascii.eqlIgnoreCase(section.id, name) or
                std.ascii.eqlIgnoreCase(section.title, name)) return section;
        }
        return null;
    }

    /// The direct and indirect subsections of `section`, which must come from this
    /// language reference.
    pub fn subsections(langref: Langref, section: *const Section) []const Section {
        const start = section - langref.sections.ptr + 1;
        var end = start;
        while (end < langref.sections.len and langref.sections[end].level > section.level) end += 1;
        return langref.sections[start..end];
    }

    /// Returns up to `limit` sections, best first.
    ///
    /// Ranking is TF-IDF: a term counts more if it is frequent in the section and rare
    /// in the whole document. Words like "the" are in most sections, so they get a
    /// weight near zero and need no stop list. A title counts like a name in the
    /// standard library, because `@intFromFloat` is one too.
    pub fn search(langref: Langref, arena: Allocator, query: []const u8, limit: usize) ![]const Match {
        const Score = struct {
            title: f32 = 0,
            text: f32 = 0,
            /// The part of the title that the terms so far cover.
            covered: u64 = 0,
            /// Where the rarest matching term is, to pick the excerpt.
            excerpt_weight: f32 = 0,
            excerpt_pos: usize = 0,

            /// The current term.
            fit: match.Fit,
            count: usize,
        };
        const sections = langref.sections;
        const scores = try arena.alloc(Score, sections.len);
        @memset(scores, .{ .fit = .{}, .count = 0 });

        for (try queryTerms(arena, query)) |term| {
            var sections_with_term: usize = 0;
            for (sections, scores) |section, *score| {
                score.fit = match.fitName(section.title, term);
                if (score.fit.kind == .inside or !score.fit.addsTo(score.covered)) score.fit = .{};
                score.covered |= score.fit.bytes;
                score.count = @min(countTerm(section.text, term), max_counted);
                if (score.fit.kind != .none or score.count > 0) sections_with_term += 1;
            }
            if (sections_with_term == 0) continue;

            const weight = match.rarity(sections.len, sections_with_term);
            for (sections, scores) |section, *score| {
                score.title += weight * score.fit.quality;
                score.text += weight * @as(f32, @floatFromInt(score.count));
                if (score.count > 0 and weight > score.excerpt_weight) {
                    score.excerpt_weight = weight;
                    score.excerpt_pos = match.findWord(section.text, 0, term).?;
                }
            }
        }

        var matches: std.ArrayList(Match) = .empty;
        for (sections, scores) |*section, score| {
            const total = score.text + score.title * title_weight * match.coverageWeight(section.title, score.covered);
            if (total == 0) continue;
            try matches.append(arena, .{
                .section = section,
                .score = total,
                .excerpt = lineAt(section.text, score.excerpt_pos),
            });
        }
        // Stable, so equal scores stay in document order.
        mem.sort(Match, matches.items, {}, struct {
            fn better(_: void, a: Match, b: Match) bool {
                return a.score > b.score;
            }
        }.better);
        return matches.items[0..@min(limit, matches.items.len)];
    }
};

/// Without this limit, a long section wins only because it is long.
const max_counted = 5;
const title_weight = 20;

/// Splits at whitespace, because `.?` and `+%` are terms too, and removes the
/// punctuation around words. The longest comes first, which `match.Fit.addsTo` needs.
fn queryTerms(arena: Allocator, query: []const u8) Allocator.Error![]const []const u8 {
    var terms: std.ArrayList([]const u8) = .empty;
    var words = mem.tokenizeAny(u8, query, &std.ascii.whitespace);
    while (words.next()) |word| {
        const trimmed = mem.trim(u8, word, ".,:;!?()[]{}\"'`");
        try terms.append(arena, if (trimmed.len == 0) word else trimmed);
    }
    match.sortLongestFirst(terms.items);
    return terms.items;
}

fn countTerm(text: []const u8, term: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (match.findWord(text, pos, term)) |found| : (pos = found + term.len) count += 1;
    return count;
}

/// The line of `text` that contains `pos`, shortened to a readable length.
fn lineAt(text: []const u8, pos: usize) []const u8 {
    const start = if (mem.findScalarLast(u8, text[0..pos], '\n')) |newline| newline + 1 else 0;
    const end = mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
    return truncateUtf8(text[start..end], 240);
}

/// Cuts `text` to at most `max` bytes without splitting a UTF-8 sequence.
pub fn truncateUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // Continuation bytes look like 0b10xxxxxx; step back to the start of a character.
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

const Heading = struct {
    /// Offsets of the whole element, from `<h2` to after `</h2>`.
    start: usize,
    end: usize,
    level: u8,
    id: []const u8,
    content: []const u8,
};

/// Finds the next `<h2 id="...">` to `<h4 id="...">` at or after `from`.
fn findHeading(html: []const u8, from: usize) ?Heading {
    var pos = from;
    while (mem.findPos(u8, html, pos, "<h")) |start| : (pos = start + 1) {
        const level = switch (html[start + 2 ..][0]) {
            '2'...'4' => |digit| digit - '0',
            else => continue,
        };
        const after_id = mem.cutPrefix(u8, html[start + 3 ..], " id=\"") orelse continue;
        const id, const rest = mem.cut(u8, after_id, "\">") orelse return null;
        const content, const after = mem.cut(u8, rest, "</h") orelse return null;
        const close = mem.findScalar(u8, after, '>') orelse return null;
        return .{
            .start = start,
            .end = html.len - after.len + close + 1,
            .level = level,
            .id = id,
            .content = content,
        };
    }
    return null;
}

/// Converts an HTML fragment to text that resembles Markdown.
fn toText(arena: Allocator, html: []const u8) ![]const u8 {
    var out: Writer.Allocating = .init(arena);
    var renderer: Renderer = .{ .out = &out };
    renderer.render(html) catch |err| switch (err) {
        // An allocating writer fails only if its allocator does.
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.written();
}

/// HTML collapses whitespace and has block elements that imply line breaks. The
/// renderer never writes a break when it sees one. It records the strongest break
/// since the last text, and writes that before the next text. So nested blocks and
/// trailing whitespace cannot produce extra blank lines.
///
/// A row of a table must stay on one line. So inside a cell each line break becomes
/// `<br>`, as is usual in Markdown, and each line of a code block becomes inline code.
const Renderer = struct {
    out: *Writer.Allocating,
    pending: Break = .none,
    /// Set after a list or cell marker, whose text must stay on the same line.
    after_marker: bool = false,
    in_pre: bool = false,
    /// Nested inline code elements produce one pair of backticks.
    code_depth: usize = 0,
    list_depth: usize = 0,
    /// For each open list, the number of its next item, or 0 if it has no numbers.
    /// Lists that are nested deeper than this get no numbers.
    next_numbers: [8]usize = @splat(0),
    in_cell: bool = false,
    /// The address of the open link, or empty if it stays inside the document.
    link: []const u8 = "",

    /// Ordered by strength.
    const Break = enum { none, space, line, paragraph };

    const Tag = enum { p, figure, figcaption, div, dl, table, aside, caption, ul, ol, li, dt, dd, tr, td, th, br, pre, code, kbd, samp, a };

    fn render(r: *Renderer, html: []const u8) Writer.Error!void {
        var rest = html;
        while (rest.len > 0) {
            if (rest[0] == '<') {
                const end = mem.findScalar(u8, rest, '>') orelse return;
                try r.tag(rest[1..end]);
                rest = rest[end + 1 ..];
            } else {
                const end = mem.findScalar(u8, rest, '<') orelse rest.len;
                try r.text(rest[0..end]);
                rest = rest[end..];
            }
        }
    }

    fn tag(r: *Renderer, source: []const u8) Writer.Error!void {
        const closing = mem.startsWith(u8, source, "/");
        var words = mem.tokenizeAny(u8, source, "/ \t\r\n");
        const kind = std.meta.stringToEnum(Tag, words.next() orelse return) orelse return;
        // Inside a code block only its end matters. The rest is highlighting.
        if (r.in_pre and kind != .pre) return;

        switch (kind) {
            .p, .figure, .figcaption, .div, .dl, .table, .aside, .caption => r.requestBreak(.paragraph),
            .ul, .ol => {
                r.requestBreak(if (r.list_depth > 1 or (r.list_depth == 1 and !closing)) .line else .paragraph);
                if (closing) {
                    r.list_depth -|= 1;
                } else {
                    if (r.list_depth < r.next_numbers.len) r.next_numbers[r.list_depth] = @intFromBool(kind == .ol);
                    r.list_depth += 1;
                }
            },
            .li => {
                r.requestBreak(.line);
                if (!closing) {
                    try r.flushBreak();
                    try r.out.writer.splatByteAll(' ', (r.list_depth -| 1) * 2);
                    const depth = r.list_depth -| 1;
                    if (depth < r.next_numbers.len and r.next_numbers[depth] != 0) {
                        try r.out.writer.print("{d}", .{r.next_numbers[depth]});
                        try r.marker(". ");
                        r.next_numbers[depth] += 1;
                    } else {
                        try r.marker("- ");
                    }
                }
            },
            .dt, .br => r.requestBreak(.line),
            .dd => if (!closing) {
                r.pending = .none;
                try r.marker(": ");
            },
            .tr => {
                r.requestBreak(.line);
                if (closing) {
                    r.pending = .none;
                    try r.out.writer.writeAll(" |");
                    r.requestBreak(.line);
                }
            },
            .td, .th => if (closing) {
                r.in_cell = false;
                r.after_marker = false;
                r.pending = .space;
            } else {
                try r.flushBreak();
                try r.marker("| ");
                r.in_cell = true;
            },
            .pre => if (closing) {
                r.in_pre = false;
                if (r.in_cell) {
                    // Drops the line break at the end of the block.
                    r.pending = .none;
                    try r.out.writer.writeByte('`');
                    return r.requestBreak(.paragraph);
                }
                if (!mem.endsWith(u8, r.out.written(), "\n")) try r.out.writer.writeByte('\n');
                try r.out.writer.writeAll("```");
                r.requestBreak(.paragraph);
            } else {
                r.requestBreak(.paragraph);
                try r.flushBreak();
                r.in_pre = true;
                if (r.in_cell) return r.marker("`");
                try r.out.writer.writeAll("```\n");
            },
            .code, .kbd, .samp => if (closing) {
                r.code_depth -|= 1;
                if (r.code_depth == 0) try r.out.writer.writeByte('`');
            } else {
                if (r.code_depth == 0) {
                    try r.flushBreak();
                    try r.out.writer.writeByte('`');
                }
                r.code_depth += 1;
            },
            // Links inside the document are left out, because `show` accepts their text.
            .a => if (!closing) {
                _, const href = mem.cut(u8, source, "href=\"") orelse return;
                if (mem.startsWith(u8, href, "http")) r.link, _ = mem.cut(u8, href, "\"") orelse return;
            } else if (r.link.len != 0) {
                // Not through `flushBreak`: a break that is pending belongs after the address.
                try r.out.writer.print(" ({s})", .{r.link});
                r.link = "";
            },
        }
    }

    fn text(r: *Renderer, source: []const u8) Writer.Error!void {
        var rest = source;
        while (rest.len > 0) {
            if ((!r.in_pre or r.in_cell) and std.ascii.isWhitespace(rest[0])) {
                r.requestBreak(if (r.in_pre and rest[0] == '\n') .line else .space);
                rest = rest[1..];
                continue;
            }
            try r.flushBreak();
            const decoded, const len = decodeEntity(rest);
            try r.out.writer.writeAll(decoded);
            rest = rest[len..];
        }
    }

    fn requestBreak(r: *Renderer, kind: Break) void {
        if (r.after_marker) return;
        if (@backingInt(kind) > @backingInt(r.pending)) r.pending = kind;
    }

    /// Writes the pending break. Every write of visible text goes through here first.
    fn flushBreak(r: *Renderer) Writer.Error!void {
        defer {
            r.pending = .none;
            r.after_marker = false;
        }
        if (r.out.written().len == 0) return;
        if (r.in_cell and @backingInt(r.pending) >= @backingInt(Break.line)) {
            return r.out.writer.writeAll(if (r.in_pre) "`<br>`" else "<br>");
        }
        try r.out.writer.writeAll(switch (r.pending) {
            .none => "",
            .space => " ",
            .line => "\n",
            .paragraph => "\n\n",
        });
    }

    fn marker(r: *Renderer, bytes: []const u8) Writer.Error!void {
        try r.out.writer.writeAll(bytes);
        r.after_marker = true;
    }
};

/// Decodes the entity at the start of `source`, or returns one byte unchanged.
/// The second value is the number of source bytes used.
fn decodeEntity(source: []const u8) struct { []const u8, usize } {
    const entities = [_]struct { []const u8, []const u8 }{
        .{ "&amp;", "&" },   .{ "&lt;", "<" }, .{ "&gt;", ">" },
        .{ "&quot;", "\"" },
        .{ "&mdash;", "—" },
    };
    if (source[0] == '&') for (entities) |entity| {
        if (mem.startsWith(u8, source, entity[0])) return .{ entity[1], entity[0].len };
    };
    return .{ source[0..1], 1 };
}

/// A small document with the same structure as the real one.
pub const test_html =
    \\<h2 id="table-of-contents">Table of Contents</h2>
    \\<main id="contents">
    \\<h2 id="Memory"><a href="#toc-Memory">Memory</a> <a class="hdr" href="#Memory">§</a></h2>
    \\<p>Choose an <em>allocator</em>.</p>
    \\<h3 id="defer"><a href="#toc-defer">defer</a> <a class="hdr" href="#defer">§</a></h3>
    \\<p>Runs an expression at scope exit.</p>
    \\<h3 id="errdefer"><a href="#toc-errdefer">errdefer</a> <a class="hdr" href="#errdefer">§</a></h3>
    \\<p>Like the other one, but only for errors in the scope.</p>
    \\<h2 id="addWithOverflow"><a href="#toc-addWithOverflow">@addWithOverflow</a> <a class="hdr" href="#addWithOverflow">§</a></h2>
    \\<p>Performs <code>a + b</code>.</p>
    \\</main>
;

fn expectText(html: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(expected, try toText(arena.allocator(), html));
}

test "whitespace collapses and paragraphs get one blank line" {
    try expectText("\n <p>\n  one\n\ttwo </p>\n\n <div><p>three</p></div> ", "one two\n\nthree");
}

test "inline code and entities" {
    try expectText("<p>Use <code><span class=\"tok-kw\">if</span> (a &lt; b &amp;&amp; c)</code>, &quot;ok&quot;&mdash;yes &copy;</p>", "Use `if (a < b && c)`, \"ok\"—yes &copy;");
}

test "code blocks keep their whitespace and lose their highlighting" {
    try expectText(
        "<figure><figcaption><cite>a.zig</cite></figcaption><pre><code><span>fn</span> f() {\n    <span>x</span>;\n}</code></pre></figure><p>end</p>",
        "a.zig\n\n```\nfn f() {\n    x;\n}\n```\n\nend",
    );
}

test "lists, definitions and tables" {
    try expectText("<p>a</p><ul>\n<li>\n<p>one</p></li>\n<li>two<ul><li>deep</li></ul></li></ul><p>b</p>", "a\n\n- one\n\n- two\n  - deep\n\nb");
    try expectText("<dl><dt>Robust</dt><dd>Is correct.</dd>\n<dt>Fast</dt><dd>Is quick.</dd></dl>", "Robust: Is correct.\nFast: Is quick.");
    try expectText("<table><tr>\n<th>Name</th>\n<th>Use</th>\n</tr><tr><td><code>u8</code></td><td>byte</td></tr></table>", "| Name | Use |\n| `u8` | byte |");
}

test "the end of a list restores the indentation of the outer one" {
    try expectText(
        "<ul><li>a<ul><li>b</li></ul></li><li>c</li></ul><p>d</p><ul><li>e</li></ul>",
        "- a\n  - b\n- c\n\nd\n\n- e",
    );
}

test "a table row is one line, also with code blocks and lists in its cells" {
    try expectText(
        \\<table><tr><td>Add</td><td><pre><code>a + b
        \\a += b</code></pre></td><td>
        \\  <ul>
        \\    <li><a href="#Integers">Integers</a></li>
        \\    <li>Floats</li>
        \\  </ul>
        \\</td><td>Same as:
        \\  <pre><code>
        \\{
        \\    x;
        \\
        \\}
        \\</code></pre>
        \\</td></tr><tr><td><p>one</p><p>two</p></td><td></td></tr></table><pre>a
        \\  b</pre>
    ,
        \\| Add | `a + b`<br>`a += b` | - Integers<br>- Floats | Same as:<br>`{`<br>`x;`<br>`}` |
        \\| one<br>two |  |
        \\
        \\```
        \\a
        \\  b
        \\```
    );
}

test "ordered lists have numbers" {
    try expectText(
        "<ol><li>one<ul><li>x</li></ul></li><li>two<ol><li>y</li></ol></li><li>three</li></ol><ul><li>z</li></ul>",
        "1. one\n  - x\n2. two\n  1. y\n3. three\n\n- z",
    );
}

test "external links keep their address" {
    try expectText(
        "<p>See <a href=\"https://z.org/a#b\">\n the <kbd>-I</kbd> flag </a> and <a href=\"#Floats\">Floats</a>, <a>this</a>.</p>",
        "See the `-I` flag (https://z.org/a#b) and Floats, this.",
    );
}

test "sections, lookup and subsections" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const langref: Langref = try .parse(arena.allocator(), test_html);

    try std.testing.expectEqual(4, langref.sections.len);
    const memory = langref.find("memory").?;
    try std.testing.expectEqualStrings("Memory", memory.title);
    try std.testing.expectEqualStrings("Choose an allocator.", memory.text);
    try std.testing.expectEqual(2, langref.subsections(memory).len);
    try std.testing.expectEqualStrings("defer", langref.subsections(memory)[0].id);
    try std.testing.expectEqual(langref.find("@addWithOverflow"), langref.find("addwithoverflow"));
    try std.testing.expectEqual(null, langref.find("table-of-contents"));
    try std.testing.expectError(error.UnexpectedLangrefFormat, Langref.parse(arena.allocator(), "<p>no</p>"));
}

test "an exact name wins over one that differs only in case" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const langref: Langref = try .parse(arena.allocator(),
        \\<main><h2 id="struct">struct</h2>type<h3 id="Struct">@Struct</h3>builtin</main>
    );
    try std.testing.expectEqualStrings("type", langref.find("struct").?.text);
    try std.testing.expectEqualStrings("builtin", langref.find("Struct").?.text);
    try std.testing.expectEqualStrings("builtin", langref.find("@struct").?.text);
    try std.testing.expectEqualStrings("type", langref.find("STRUCT").?.text);
}

test "search ranks titles first and matches at word starts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const langref: Langref = try .parse(arena.allocator(), test_html);

    const matches = try langref.search(arena.allocator(), "defer", 10);
    try std.testing.expectEqual(1, matches.len);
    try std.testing.expectEqualStrings("defer", matches[0].section.id);

    const scope = try langref.search(arena.allocator(), "SCOPE", 10);
    try std.testing.expectEqual(2, scope.len);
    try std.testing.expectEqualStrings("Runs an expression at scope exit.", scope[0].excerpt);
    try std.testing.expectEqual(1, (try langref.search(arena.allocator(), "scope", 1)).len);
    try std.testing.expectEqual(0, (try langref.search(arena.allocator(), "zebra", 10)).len);
}

test "search finds the words in the name of a builtin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const langref: Langref = try .parse(arena.allocator(),
        \\<main><h2 id="Time">Compile Time</h2>An error here is an error when you compile.
        \\<h2 id="Cast">Out of Bounds Float Cast</h2>A float to int cast.
        \\<h2 id="compileError">@compileError</h2>Stops.
        \\<h2 id="intFromFloat">@intFromFloat</h2>Converts.</main>
    );
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "compile error", "compileError" },
        .{ "How do I convert a float to an int?", "intFromFloat" },
        .{ "@intFromFloat", "intFromFloat" },
    };
    for (cases) |case| {
        const matches = try langref.search(arena.allocator(), case[0], 1);
        try std.testing.expectEqualStrings(case[1], matches[0].section.id);
    }
}

test "a long section does not win only because it repeats a word" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const langref: Langref = try .parse(arena.allocator(),
        \\<main><h2 id="long">Long</h2>loop loop loop loop loop loop loop loop loop loop
        \\<h2 id="short">Short</h2>loop loop loop loop loop label
        \\<h2 id="other">Other</h2>nothing</main>
    );
    const matches = try langref.search(arena.allocator(), "loop label", 1);
    try std.testing.expectEqualStrings("short", matches[0].section.id);
}

test "the excerpt is the line of the rarest word, cut to a readable length" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const filler: [300]u8 = @splat('x');
    const langref: Langref = try .parse(arena.allocator(), "<main><h2 id=\"a\">A</h2><p>common</p><p>scarcely " ++ filler ++
        "</p><h2 id=\"b\">B</h2>common</main>");
    const matches = try langref.search(arena.allocator(), "common scarcely", 1);
    try std.testing.expectEqualStrings("scarcely " ++ filler[0..231], matches[0].excerpt);
}

test "truncateUtf8 keeps characters whole" {
    try std.testing.expectEqualStrings("a", truncateUtf8("a—b", 3));
    try std.testing.expectEqualStrings("a—", truncateUtf8("a—b", 4));
    try std.testing.expectEqualStrings("a—b", truncateUtf8("a—b", 5));
}

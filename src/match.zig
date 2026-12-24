//! How well a word of a query fits a name or a text. Both searches use these rules.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;

/// Splits at every byte that cannot be in a name, so `std.ArrayList(u8).append` gives
/// four words. The longest comes first, which `Fit.addsTo` needs.
pub fn queryWords(arena: Allocator, query: []const u8) Allocator.Error![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (0..query.len + 1) |end| {
        if (end < query.len and (std.ascii.isAlphanumeric(query[end]) or query[end] == '_')) continue;
        const word = mem.trim(u8, query[start..end], "_");
        if (word.len != 0) try words.append(arena, word);
        start = end + 1;
    }
    sortLongestFirst(words.items);
    return words.items;
}

pub fn sortLongestFirst(words: [][]const u8) void {
    mem.sort([]const u8, words, {}, struct {
        fn longer(_: void, a: []const u8, b: []const u8) bool {
            return a.len > b.len;
        }
    }.longer);
}

/// The weight of a word that `matching` of `total` items contain. It is close to zero
/// for a word that is in all of them, so a query needs no stop list. It is not zero, so
/// such a word alone still finds something.
pub fn rarity(total: usize, matching: usize) f32 {
    const ratio = @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(matching));
    return @log(1 + ratio) - @log(2.0) + 0.01;
}

/// Whether a word starts at `pos`: after a byte that is not a letter or a digit, or at
/// a capital as in `intFromFloat` and `HTTPServer`. Other bytes are words of their own.
pub fn isWordStart(text: []const u8, pos: usize) bool {
    if (!std.ascii.isAlphanumeric(text[pos])) return true;
    if (pos == 0 or !std.ascii.isAlphanumeric(text[pos - 1])) return true;
    if (!std.ascii.isUpper(text[pos])) return false;
    return !std.ascii.isUpper(text[pos - 1]) or (pos + 1 < text.len and std.ascii.isLower(text[pos + 1]));
}

/// Finds `word` at the start of a word, ignoring case. "defer" does not match
/// "errdefer", but "pointer" matches "pointers".
pub fn findWord(text: []const u8, start: usize, word: []const u8) ?usize {
    var pos = start;
    while (std.ascii.findIgnoreCasePos(text, pos, word)) |found| {
        if (isWordStart(text, found)) return found;
        pos = found + 1;
    }
    return null;
}

/// How a word of the query fits a name.
pub const Fit = struct {
    kind: Kind = .none,
    /// From 0 to 1.
    quality: f32 = 0,
    /// One bit for each byte of the name that the word covers. Bytes after the first
    /// 64 are not tracked.
    bytes: u64 = 0,

    pub const Kind = enum {
        none,
        /// "alloc" in `realloc`.
        inside,
        /// The word begins with a word of the name: "directory" and `Dir`.
        abbreviation,
        /// "alloc" in `Allocator`, "arraylist" in `MultiArrayList`.
        start,
    };

    /// Whether the word tells something new about a name of which other words cover
    /// `covered`. After "allocator", "alloc" says nothing new about `Allocator`.
    pub fn addsTo(fit: Fit, covered: u64) bool {
        return fit.quality == 1 or fit.bytes & ~covered != 0;
    }
};

/// The best fit of `word` at any place in `name`.
pub fn fitName(name: []const u8, word: []const u8) Fit {
    var best: Fit = .{};
    for (0..name.len) |start| {
        const name_end, const word_end = skipEqual(name, start, word);
        if (word_end == 0) continue;
        var fit: Fit = .{ .bytes = bitRange(start, name_end) };
        const at_start = isWordStart(name, start);
        if (word_end == word.len) {
            var end = name_end;
            while (end < name.len and !isWordStart(name, end)) end += 1;
            fit.kind = if (at_start) .start else .inside;
            fit.quality = if (!at_start)
                0.3 * share(name_end - start, name.len)
            else if (end == name_end)
                1
            else
                0.8 * share(name_end - start, end - start);
        } else {
            // Shorter equal parts are more often a coincidence.
            if (word_end < 3 or !at_start or cutFirstPart(word) != null) continue;
            if (name_end < name.len and !isWordStart(name, name_end)) continue;
            fit.kind = .abbreviation;
            fit.quality = 0.5;
        }
        if (fit.quality > best.quality) best = fit;
    }
    return best;
}

/// Splits `getStdOut` into `get` and `StdOut`. Null if `word` has only one part.
pub fn cutFirstPart(word: []const u8) ?struct { []const u8, []const u8 } {
    for (1..word.len) |pos| {
        if (isWordStart(word, pos)) return .{ word[0..pos], mem.trimStart(u8, word[pos..], "_") };
    }
    return null;
}

/// Compares `name[start..]` with `word` and returns where the equal part ends in each.
/// Case and underscores do not count, so "arraylist" finds `ArrayList` and `array_list`.
fn skipEqual(name: []const u8, start: usize, word: []const u8) struct { usize, usize } {
    var name_end = start;
    var word_end: usize = 0;
    while (word_end < word.len) {
        const i = mem.findNonePos(u8, name, name_end, "_") orelse break;
        const j = mem.findNonePos(u8, word, word_end, "_") orelse break;
        if (std.ascii.toLower(name[i]) != std.ascii.toLower(word[j])) break;
        name_end = i + 1;
        word_end = j + 1;
    }
    return .{ name_end, word_end };
}

fn bitRange(start: usize, end: usize) u64 {
    var bits: std.StaticBitSet(64) = .empty;
    bits.setRangeValue(.{ .start = @min(start, 64), .end = @min(end, 64) }, true);
    return bits.mask;
}

/// `append` is a better answer for "append" than `appendSlice`, because the query
/// explains all of it. `covered` has a bit for each byte that the query explains.
pub fn coverageWeight(name: []const u8, covered: u64) f32 {
    return 0.5 + 0.5 * share(@popCount(covered), @min(name.len, 64));
}

fn share(part: usize, whole: usize) f32 {
    return @as(f32, @floatFromInt(part)) / @as(f32, @floatFromInt(whole));
}

test "queryWords" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const words = try queryWords(arena.allocator(), " std.ArrayList(u8).append_slice, _ ");
    const expected = [_][]const u8{ "append_slice", "ArrayList", "std", "u8" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |e, word| try std.testing.expectEqualStrings(e, word);
    try std.testing.expectEqual(0, (try queryWords(arena.allocator(), " .? ")).len);
}

test "rarity is highest for a rare word and never zero" {
    try std.testing.expect(rarity(100, 1) > rarity(100, 50));
    try std.testing.expect(rarity(100, 50) > 10 * rarity(100, 100));
    try std.testing.expect(rarity(100, 100) > 0);
}

test "words start at capitals and after underscores" {
    try std.testing.expectEqual(7, findWord("intFromFloat", 0, "float"));
    try std.testing.expectEqual(4, findWord("HTTPServer", 0, "server"));
    try std.testing.expectEqual(6, findWord("array_list", 0, "list"));
    try std.testing.expectEqual(4, findWord("the pointers", 0, "pointer"));
    try std.testing.expectEqual(null, findWord("errdefer", 0, "defer"));
}

test "cutFirstPart" {
    const cases = [_][3][]const u8{
        .{ "getStdOut", "get", "StdOut" }, .{ "read__line", "read", "line" }, .{ "HTTPServer", "HTTP", "Server" },
    };
    for (cases) |case| {
        const head, const rest = cutFirstPart(case[0]).?;
        try std.testing.expectEqualStrings(case[1], head);
        try std.testing.expectEqualStrings(case[2], rest);
    }
    try std.testing.expectEqual(null, cutFirstPart("word"));
}

test "fitName prefers whole words, then starts, then other places" {
    // Each word fits the first name better than the second.
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "map", "HashMap", "mapping" },
        .{ "array_list", "MultiArrayList", "ArrayListener" },
        .{ "alloc", "Allocator", "realloc" },
        .{ "directory", "Dir", "Dirty" },
        .{ "getStdOut", "getStdout", "get" },
    };
    for (cases) |case| {
        const word, const better, const worse = case;
        try std.testing.expect(fitName(better, word).quality > fitName(worse, word).quality);
    }
    try std.testing.expectEqual(Fit{ .kind = .start, .quality = 1, .bytes = 0b1110000 }, fitName("HashMap", "map"));
    try std.testing.expectEqual(Fit{}, fitName("HashMap", "tree"));
    try std.testing.expectEqual(Fit{}, fitName("to", "together"));

    const covered = fitName("Allocator", "allocator").bytes;
    try std.testing.expect(!fitName("Allocator", "alloc").addsTo(covered));
    try std.testing.expect(coverageWeight("append", 0b111111) > coverageWeight("appendSlice", 0b111111));
}

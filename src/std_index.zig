//! An index of every public declaration in the standard library, by the name that a
//! user writes: `std.ArrayList.append`, `std.Io.File.stdout`.
//!
//! Those names are not in the source. `std.zig` says `pub const Io = @import("Io.zig")`,
//! and `std.ArrayList` is a function that returns a struct from another file. So the
//! index starts at `std.zig` and follows what each declaration refers to. It understands
//! four kinds of expression: an `@import`, a path such as `a.b.c`, a container such as
//! `struct {...}`, and a call to a function that ends with `return` of one of these.
//! Anything else, such as `if (builtin.os.tag == ...)`, needs real compile-time
//! evaluation. Such a declaration is listed, but not followed. The members that it can
//! have are unknown here, so nothing may claim that they do not exist.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Node = std.zig.Ast.Node;
const Writer = std.Io.Writer;
const match = @import("match.zig");

const log = std.log.scoped(.std_index);

const File = struct {
    /// Relative to the `std` directory.
    path: []const u8,
    tree: Ast,
};

/// Something that has members: a file, or a struct, union, enum or opaque.
const Namespace = struct {
    file: *const File,
    /// The container declaration, or the root node of a file.
    node: Node.Index,
    /// The enclosing namespace, where names are looked up next. Null for a file.
    parent: ?*Namespace,
    /// The first public name that reached this namespace. Null until then.
    name: ?[]const u8 = null,
    members: std.array_hash_map.String(*Decl) = .empty,
};

const Decl = struct {
    name: []const u8,
    file: *const File,
    node: Node.Index,
    parent: *Namespace,
    is_pub: bool,

    /// The members that `name.member` refers to, if any. Valid once `state` is `done`.
    namespace: ?*Namespace = null,
    state: enum { unresolved, resolving, done } = .unresolved,

    /// The declaration at the end of a chain of aliases, or this one.
    target: ?*const Decl = null,
    /// The doc comment, or that of the target or the file if there is none here.
    doc: []const u8 = "",
    /// The declaration whose `if` or `switch` decides what this one is. It is this one,
    /// or `system` for `system.AF`. Null if the value does not depend on a condition.
    condition: ?*const Decl = null,
};

const Entry = struct {
    name: []const u8,
    decl: *const Decl,
};

/// How far a name could be followed.
pub const Lookup = struct {
    /// The last declaration that was found. Null stands for `std` itself.
    decl: ?*const Decl,
    /// The part of the name that leads to `decl`.
    name: []const u8,
    /// The rest of the name. Empty if all of it was found.
    missing: []const u8,
};

pub const Match = struct {
    entry: *const Entry,
    score: f32,
};

pub const StdIndex = struct {
    root: *const Namespace,
    entries: []const Entry,

    /// Builds the index. `loader.read(arena, path)` returns the source of a file in
    /// the `std` directory, or null if it is not available. Everything is allocated in
    /// `arena`, and the index does not change afterwards.
    pub fn build(arena: Allocator, loader: anytype) !StdIndex {
        var builder: Builder(@TypeOf(loader)) = .{ .arena = arena, .loader = loader };
        const root = try builder.fileNamespace("std.zig") orelse return error.StdNotFound;
        try builder.nameEverything(root);
        return .{ .root = root, .entries = builder.entries.items };
    }

    /// Finds a public declaration by a full name that starts with `std.`.
    pub fn find(index: StdIndex, name: []const u8) ?*const Decl {
        const found = index.lookup(name) orelse return null;
        return if (found.missing.len == 0) found.decl else null;
    }

    /// Follows a full name as far as possible. Null if it does not start with `std`.
    pub fn lookup(index: StdIndex, name: []const u8) ?Lookup {
        var segments = mem.splitScalar(u8, name, '.');
        if (!mem.eql(u8, segments.first(), "std")) return null;
        var found: Lookup = .{ .decl = null, .name = "std", .missing = segments.rest() };
        while (segments.next()) |segment| {
            const namespace = if (found.decl) |decl| decl.namespace orelse break else index.root;
            const decl = namespace.members.get(segment) orelse
                getQuoted(namespace, segment) orelse break;
            if (!decl.is_pub) break;
            const end = segments.index orelse name.len + 1;
            found = .{ .decl = decl, .name = name[0 .. end - 1], .missing = segments.rest() };
        }
        return found;
    }

    /// Like `writeDecl`, for `std` itself, which is a file and not a declaration.
    pub fn writeRoot(index: StdIndex, out: *Writer) Writer.Error!void {
        try out.print("std (file, {s})\n", .{index.root.file.path});
        try writeMembers(out, index.root);
    }

    /// Returns up to `limit` different declarations, best first, each under its best name.
    ///
    /// Each word of the query adds its rarity times how well it matches a declaration.
    /// So a word such as "to" or `std`, which matches almost everywhere, adds almost
    /// nothing and needs no stop list, and no word is required to match.
    pub fn search(index: StdIndex, arena: Allocator, query: []const u8, limit: usize) ![]const Match {
        const scoring: Scoring = .{
            .entries = index.entries,
            .totals = try arena.alloc(f32, index.entries.len),
            .covered = try arena.alloc(u64, index.entries.len),
            .fits = try arena.alloc(match.Fit, index.entries.len),
        };
        @memset(scoring.totals, 0);
        @memset(scoring.covered, 0);

        for (try match.queryWords(arena, query)) |word| {
            var rest = word;
            while (!scoring.add(rest)) {
                // No name contains it. It may come from an older version, such as
                // `getStdOut`, and then "get" and "StdOut" lead to the current name.
                const head, rest = match.cutFirstPart(rest) orelse break;
                _ = scoring.add(head);
            }
        }

        var matches: std.ArrayList(Match) = .empty;
        for (index.entries, scoring.totals, scoring.covered) |*entry, total, covered| {
            if (total == 0) continue;
            try matches.append(arena, .{ .entry = entry, .score = total * entryWeight(entry, covered) });
        }
        mem.sort(Match, matches.items, {}, struct {
            fn better(_: void, a: Match, b: Match) bool {
                if (a.score != b.score) return a.score > b.score;
                return mem.lessThan(u8, a.entry.name, b.entry.name);
            }
        }.better);
        // A second name for the same declaration would only take a place of the limit.
        var different: std.ArrayList(Match) = .empty;
        next: for (matches.items) |candidate| {
            if (different.items.len == limit) break;
            for (different.items) |better| {
                if (better.entry.decl.target == candidate.entry.decl.target) continue :next;
            }
            try different.append(arena, candidate);
        }
        return different.items;
    }
};

/// The member `@"error"` for the name `error`, which users write without the quotes.
fn getQuoted(namespace: *const Namespace, name: []const u8) ?*Decl {
    // Long enough for every quoted name in the library.
    var buffer: [128]u8 = undefined;
    const quoted = std.fmt.bufPrint(&buffer, "@\"{s}\"", .{name}) catch return null;
    return namespace.members.get(quoted);
}

/// A word in a doc comment often says little about the declaration itself.
const doc_weight = 0.2;

/// The scores of all entries while the words of a query are added one by one.
const Scoring = struct {
    entries: []const Entry,
    totals: []f32,
    /// The bytes of the last name that the words so far cover.
    covered: []u64,
    /// The fit of the current word.
    fits: []match.Fit,

    /// Returns whether any name contains `word`.
    fn add(scoring: Scoring, word: []const u8) bool {
        var in_name = false;
        var count: usize = 0;
        var abbreviation_count: usize = 0;
        for (scoring.entries, scoring.covered, scoring.fits) |entry, *covered, *fit| {
            const path, const last = mem.cutScalarLast(u8, entry.name, '.').?;
            fit.* = match.fitName(last, word);
            if (!fit.addsTo(covered.*)) fit.* = .{};
            covered.* |= fit.bytes;

            const in_path = fitPath(path, word);
            if (in_path.quality > fit.quality) fit.* = in_path;
            if (fit.kind != .none) in_name = true;
            if (fit.quality < doc_weight and match.findWord(entry.decl.doc, 0, word) != null) {
                fit.* = .{ .kind = .start, .quality = doc_weight };
            }
            switch (fit.kind) {
                .none => {},
                .abbreviation => abbreviation_count += 1,
                .inside, .start => count += 1,
            }
        }

        for (scoring.totals, scoring.fits) |*total, fit| {
            if (fit.kind == .none) continue;
            // `std` is in every name. As an abbreviation of "stdout" it must not make
            // that word common, nor get the high weight of a rare word itself.
            const matching = if (fit.kind == .abbreviation) abbreviation_count + count else count;
            total.* += fit.quality * match.rarity(scoring.entries.len, matching);
        }
        return in_name;
    }
};

/// The best fit of `word` in one of the names of `path`.
fn fitPath(path: []const u8, word: []const u8) match.Fit {
    var best: match.Fit = .{};
    var names = mem.splitScalar(u8, path, '.');
    while (names.next()) |name| {
        var fit = match.fitName(name, word);
        fit.quality *= match.coverageWeight(name, fit.bytes);
        if (fit.quality > best.quality) best = fit;
    }
    return best;
}

/// What counts for a declaration no matter which word matched.
fn entryWeight(entry: *const Entry, covered: u64) f32 {
    var weight = match.coverageWeight(entry.decl.name, covered);
    // Short names are what most users look for; std.os.linux and std.c are deep and large.
    const depth: f32 = @floatFromInt(mem.countScalar(u8, entry.name, '.'));
    weight *= 1 - 0.07 * @min(depth, 10);
    // The type `std.mem.Allocator` is a better start than a function `allocator`.
    if (entry.decl.namespace != null) weight *= 1.1;
    // Only a tie-break: a query with the exact deprecated name must still find it.
    if (isDeprecated(entry.decl)) weight *= 0.9;
    return weight;
}

fn isDeprecated(decl: *const Decl) bool {
    return std.ascii.startsWithIgnoreCase(decl.doc, "deprecated");
}

fn Builder(comptime Loader: type) type {
    return struct {
        const Self = @This();

        arena: Allocator,
        loader: Loader,
        /// Null marks a file that cannot be used, so that it is reported only once.
        files: std.StringHashMapUnmanaged(?*Namespace) = .empty,
        entries: std.ArrayList(Entry) = .empty,

        /// What an expression refers to.
        const Ref = union(enum) { decl: *Decl, namespace: *Namespace };

        /// Visits all namespaces that are reachable through public names, nearest first,
        /// and creates an entry for each public declaration.
        fn nameEverything(b: *Self, root: *Namespace) Allocator.Error!void {
            root.name = "std";
            var queue: std.ArrayList(*Namespace) = .empty;
            try queue.append(b.arena, root);
            var next: usize = 0;
            // Several names can reach one namespace, and its members are listed only under
            // the first. The order decides which: `std.ArrayList` must win over the
            // deprecated `std.ArrayListAligned`, and `Hmac` over `HmacMd5 = Hmac(Md5)`. So
            // the weaker names are used only if the whole library has no other.
            var deferred: std.ArrayList(Entry) = .empty;

            while (true) {
                while (next < queue.items.len) : (next += 1) {
                    const new_entries = try b.addEntries(queue.items[next]);
                    for ([_]Priority{ .direct, .alias, .generic_wrapper }) |priority| {
                        for (new_entries) |entry| {
                            const child = entry.decl.namespace orelse continue;
                            if (child.name != null or priorityOf(entry.decl) != priority) continue;
                            child.name = entry.name;
                            try queue.append(b.arena, child);
                        }
                    }
                    for (new_entries) |entry| {
                        if (entry.decl.namespace == null) continue;
                        switch (priorityOf(entry.decl)) {
                            .direct, .alias, .generic_wrapper => {},
                            .deprecated, .instantiation => try deferred.append(b.arena, entry),
                        }
                    }
                }
                const entry = nextDeferred(deferred.items) orelse return;
                const child = entry.decl.namespace.?;
                child.name = entry.name;
                try queue.append(b.arena, child);
            }
        }

        /// The first entry with the best priority whose namespace still has no name.
        fn nextDeferred(deferred: []const Entry) ?Entry {
            for ([_]Priority{ .deprecated, .instantiation }) |priority| {
                for (deferred) |entry| {
                    if (entry.decl.namespace.?.name == null and priorityOf(entry.decl) == priority) return entry;
                }
            }
            return null;
        }

        /// Creates the entries for the public members of `namespace`, which has a name.
        /// The result is valid until the next call.
        fn addEntries(b: *Self, namespace: *Namespace) Allocator.Error![]const Entry {
            const first = b.entries.items.len;
            for (namespace.members.values()) |decl| {
                if (!decl.is_pub) continue;
                try b.finish(decl);
                try b.entries.append(b.arena, .{
                    .name = try mem.concat(b.arena, u8, &.{ namespace.name.?, ".", decl.name }),
                    .decl = decl,
                });
            }
            return b.entries.items[first..];
        }

        /// How well a name describes the namespace that it reaches, best first. A deprecated
        /// generic type is still the definition, and an instantiation is only a use of one.
        const Priority = enum { direct, alias, generic_wrapper, deprecated, instantiation };

        fn priorityOf(decl: *const Decl) Priority {
            const target = decl.target.?;
            if (initExpression(target)) |init| {
                var call_buffer: [1]Node.Index = undefined;
                if (target.file.tree.fullCall(&call_buffer, init) != null) return .instantiation;
            }
            if (isDeprecated(decl)) return .deprecated;
            // The namespace belongs to another function: `return Aligned(T, null)`.
            if (typeFunctionResult(target)) |result| {
                var buffer: [2]Node.Index = undefined;
                if (target.file.tree.fullContainerDecl(&buffer, result) == null) return .generic_wrapper;
            }
            return if (target == decl) .direct else .alias;
        }

        /// Resolves everything about `decl` that later reads need.
        fn finish(b: *Self, decl: *Decl) Allocator.Error!void {
            _ = try b.namespaceOf(decl);
            const target = try b.followAliases(decl);
            decl.target = target;
            decl.doc = try docComment(b.arena, decl);
            if (decl.doc.len == 0) decl.doc = try docComment(b.arena, target);
            if (decl.doc.len == 0) if (decl.namespace) |namespace| {
                decl.doc = try containerDoc(b.arena, namespace);
            };
            if (decl.namespace == null) decl.condition = try b.conditionOf(target);
        }

        /// The declaration with a condition that keeps `start` from being followed, if
        /// that is the reason.
        fn conditionOf(b: *Self, start: *Decl) Allocator.Error!?*const Decl {
            var decl = start;
            // Like `followAliases`, this must also end for invalid code.
            for (0..32) |_| {
                if (hasConditionalValue(decl)) return decl;
                const tree = &decl.file.tree;
                var node = initExpression(decl) orelse return null;
                // `system.AF` is unknown because `system` is.
                const object = while (tree.nodeTag(node) == .field_access) {
                    node, _ = tree.nodeData(node).node_and_token;
                    if (try b.resolve(decl.parent, node)) |ref| break ref;
                } else return null;
                if (object != .decl) return null;
                decl = try b.followAliases(object.decl);
            }
            return null;
        }

        fn followAliases(b: *Self, start: *Decl) Allocator.Error!*Decl {
            var decl = start;
            // Valid code has no cycles, but this must also end for invalid code.
            for (0..32) |_| {
                const init = initExpression(decl) orelse return decl;
                switch (decl.file.tree.nodeTag(init)) {
                    .identifier, .field_access => {},
                    else => return decl,
                }
                const ref = try b.resolve(decl.parent, init) orelse return decl;
                if (ref != .decl) return decl;
                decl = ref.decl;
            }
            return decl;
        }

        /// The namespace that `decl.member` looks in, or null if it has none.
        fn namespaceOf(b: *Self, decl: *Decl) Allocator.Error!?*Namespace {
            switch (decl.state) {
                .done => return decl.namespace,
                .resolving => return null,
                .unresolved => {},
            }
            decl.state = .resolving;
            if (typeFunctionResult(decl) orelse initExpression(decl)) |expression| {
                decl.namespace = try b.namespaceOfRef(try b.resolve(decl.parent, expression));
            }
            decl.state = .done;
            return decl.namespace;
        }

        fn namespaceOfRef(b: *Self, ref: ?Ref) Allocator.Error!?*Namespace {
            return switch (ref orelse return null) {
                .decl => |decl| b.namespaceOf(decl),
                .namespace => |namespace| namespace,
            };
        }

        /// Finds what `node` refers to, if it is one of the supported expressions.
        /// `scope` is the namespace that contains the expression.
        fn resolve(b: *Self, scope: *Namespace, node: Node.Index) Allocator.Error!?Ref {
            const tree = &scope.file.tree;
            switch (tree.nodeTag(node)) {
                .identifier => {
                    const name = tree.tokenSlice(tree.nodeMainToken(node));
                    // Zig forbids shadowing, so the nearest match is the only one.
                    var current: ?*Namespace = scope;
                    while (current) |namespace| : (current = namespace.parent) {
                        if (namespace.members.get(name)) |decl| return .{ .decl = decl };
                    }
                    return null;
                },
                .field_access => {
                    const object, const field = tree.nodeData(node).node_and_token;
                    const namespace = try b.namespaceOfRef(try b.resolve(scope, object)) orelse return null;
                    const decl = namespace.members.get(tree.tokenSlice(field)) orelse return null;
                    return .{ .decl = decl };
                },
                else => {},
            }

            var call_buffer: [1]Node.Index = undefined;
            if (tree.fullCall(&call_buffer, node)) |call| {
                const callee = try b.resolve(scope, call.ast.fn_expr) orelse return null;
                if (callee != .decl) return null;
                const function = try b.followAliases(callee.decl);
                // For any other function, the result is a value and not a type.
                if (typeFunctionResult(function) == null) return null;
                return if (try b.namespaceOf(function)) |namespace| .{ .namespace = namespace } else null;
            }

            var builtin_buffer: [2]Node.Index = undefined;
            if (tree.builtinCallParams(&builtin_buffer, node)) |parameters| {
                const builtin = tree.tokenSlice(tree.nodeMainToken(node));
                if (mem.eql(u8, builtin, "@This")) return .{ .namespace = scope };
                if (!mem.eql(u8, builtin, "@import") or parameters.len != 1) return null;
                const quoted = tree.tokenSlice(tree.nodeMainToken(parameters[0]));
                const namespace = try b.import(scope.file.path, mem.trim(u8, quoted, "\"")) orelse return null;
                return .{ .namespace = namespace };
            }

            var container_buffer: [2]Node.Index = undefined;
            if (tree.fullContainerDecl(&container_buffer, node) != null) {
                return .{ .namespace = try b.createNamespace(scope.file, node, scope) };
            }
            return null;
        }

        fn import(b: *Self, from: []const u8, name: []const u8) Allocator.Error!?*Namespace {
            if (mem.eql(u8, name, "std")) return b.fileNamespace("std.zig");
            // Other names without an extension are modules, such as "builtin" and "root".
            if (!mem.endsWith(u8, name, ".zig")) return null;
            return b.fileNamespace(try joinImport(b.arena, from, name));
        }

        /// The namespace of a file. Each file is loaded once.
        fn fileNamespace(b: *Self, path: []const u8) Allocator.Error!?*Namespace {
            const slot = try b.files.getOrPut(b.arena, path);
            if (slot.found_existing) return slot.value_ptr.*;
            slot.value_ptr.* = null;

            const source = try b.loader.read(b.arena, path) orelse return null;
            const file = try b.arena.create(File);
            file.* = .{ .path = path, .tree = try Ast.parse(b.arena, source, .{}) };
            if (file.tree.errors.len != 0) {
                log.warn("skipped {s}: it has syntax errors", .{path});
                return null;
            }
            const namespace = try b.createNamespace(file, .root, null);
            slot.value_ptr.* = namespace;
            return namespace;
        }

        fn createNamespace(b: *Self, file: *const File, node: Node.Index, parent: ?*Namespace) Allocator.Error!*Namespace {
            const namespace = try b.arena.create(Namespace);
            namespace.* = .{ .file = file, .node = node, .parent = parent };

            const tree = &file.tree;
            var buffer: [2]Node.Index = undefined;
            for (containerMembers(tree, &buffer, node)) |member| {
                var fn_buffer: [1]Node.Index = undefined;
                const name_token, const is_pub = if (tree.fullVarDecl(member)) |variable|
                    .{ variable.ast.mut_token + 1, variable.visib_token != null }
                else if (tree.fullFnProto(&fn_buffer, member)) |function|
                    .{ function.name_token orelse continue, function.visib_token != null }
                else
                    continue;

                const decl = try b.arena.create(Decl);
                decl.* = .{
                    .name = tree.tokenSlice(name_token),
                    .file = file,
                    .node = member,
                    .parent = namespace,
                    .is_pub = is_pub,
                };
                try namespace.members.put(b.arena, decl.name, decl);
            }
            return namespace;
        }
    };
}

/// Resolves the path of an import against the importing file: `Io/Reader.zig` and
/// `../std.zig` give `std.zig`.
fn joinImport(arena: Allocator, from: []const u8, name: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var from_parts = mem.splitScalar(u8, from, '/');
    while (from_parts.next()) |part| try parts.append(arena, part);
    // The last part is the importing file itself.
    parts.items.len -= 1;
    var name_parts = mem.splitScalar(u8, name, '/');
    while (name_parts.next()) |part| {
        if (mem.eql(u8, part, ".")) continue;
        if (mem.eql(u8, part, "..") and parts.items.len > 0) {
            parts.items.len -= 1;
        } else {
            try parts.append(arena, part);
        }
    }
    return mem.join(arena, "/", parts.items);
}

/// The members of a file or container. `buffer` holds them if there are two or fewer.
fn containerMembers(tree: *const Ast, buffer: *[2]Node.Index, node: Node.Index) []const Node.Index {
    if (node == .root) return tree.rootDecls();
    return tree.fullContainerDecl(buffer, node).?.ast.members;
}

/// The value of a `const` or `var`. Null for a function.
fn initExpression(decl: *const Decl) ?Node.Index {
    const variable = decl.file.tree.fullVarDecl(decl.node) orelse return null;
    return variable.ast.init_node.unwrap();
}

/// Whether a condition decides the value, and that value can be a type.
fn hasConditionalValue(decl: *const Decl) bool {
    const tree = &decl.file.tree;
    const variable = tree.fullVarDecl(decl.node) orelse return false;
    switch (tree.nodeTag(variable.ast.init_node.unwrap() orelse return false)) {
        .if_simple, .@"if", .@"switch", .switch_comma, .@"orelse" => {},
        else => return false,
    }
    const type_node = variable.ast.type_node.unwrap() orelse return true;
    return mem.eql(u8, tree.getNodeSource(type_node), "type");
}

/// For a function that returns `type`, the operand of the `return` that ends it.
/// Earlier returns are special cases, such as the one in `std.array_list.Aligned`.
fn typeFunctionResult(decl: *const Decl) ?Node.Index {
    const tree = &decl.file.tree;
    if (tree.nodeTag(decl.node) != .fn_decl) return null;
    var fn_buffer: [1]Node.Index = undefined;
    const return_type = tree.fullFnProto(&fn_buffer, decl.node).?.ast.return_type.unwrap() orelse return null;
    if (!mem.eql(u8, tree.getNodeSource(return_type), "type")) return null;

    _, const body = tree.nodeData(decl.node).node_and_node;
    var body_buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&body_buffer, body) orelse return null;
    if (statements.len == 0) return null;
    const last = statements[statements.len - 1];
    if (tree.nodeTag(last) != .@"return") return null;
    return tree.nodeData(last).opt_node.unwrap();
}

/// The `///` lines before a declaration, without the slashes.
fn docComment(arena: Allocator, decl: *const Decl) Allocator.Error![]const u8 {
    const tree = &decl.file.tree;
    return joinDocTokens(arena, tree, firstDocToken(tree, decl.node), tree.firstToken(decl.node));
}

/// The first `///` line before `node`, or the start of `node` if there is none.
fn firstDocToken(tree: *const Ast, node: Node.Index) Ast.TokenIndex {
    var token = tree.firstToken(node);
    while (token > 0 and tree.tokenTag(token - 1) == .doc_comment) token -= 1;
    return token;
}

/// The `//!` lines at the start of a file or container, without the slashes.
fn containerDoc(arena: Allocator, namespace: *const Namespace) Allocator.Error![]const u8 {
    const tree = &namespace.file.tree;
    const start = if (namespace.node == .root) 0 else containerBrace(tree, namespace.node) + 1;
    var end = start;
    while (tree.tokenTag(end) == .container_doc_comment) end += 1;
    return joinDocTokens(arena, tree, start, end);
}

/// The `{` that opens the members of a container.
fn containerBrace(tree: *const Ast, node: Node.Index) Ast.TokenIndex {
    var token = tree.nodeMainToken(node);
    while (tree.tokenTag(token) != .l_brace) token += 1;
    return token;
}

fn joinDocTokens(arena: Allocator, tree: *const Ast, start: Ast.TokenIndex, end: Ast.TokenIndex) Allocator.Error![]const u8 {
    if (start == end) return "";
    var lines: std.ArrayList([]const u8) = .empty;
    for (start..end) |token| {
        const line = tree.tokenSlice(@intCast(token))["///".len..];
        try lines.append(arena, mem.trimEnd(u8, mem.cutPrefix(u8, line, " ") orelse line, " \r"));
    }
    return mem.join(arena, "\n", lines.items);
}

/// One word or two that say what a declaration is.
pub fn kind(decl: *const Decl) []const u8 {
    if (decl.condition != null) return "conditional const";
    const target = decl.target.?;
    const tree = &target.file.tree;
    var fn_buffer: [1]Node.Index = undefined;
    if (tree.fullFnProto(&fn_buffer, target.node) != null) {
        return if (target.namespace != null) "generic type" else "function";
    }
    const namespace = decl.namespace orelse return tree.tokenSlice(tree.fullVarDecl(target.node).?.ast.mut_token);
    if (namespace.node == .root) return "file";
    return namespace.file.tree.tokenSlice(namespace.file.tree.nodeMainToken(namespace.node));
}

/// Writes `file:line` relative to the `std` directory, or only `file` for a declaration
/// that stands for a whole file.
pub fn writeLocation(out: *Writer, decl: *const Decl) Writer.Error!void {
    if (decl.namespace) |namespace| {
        // A function that returns a file is still a function.
        if (namespace.node == .root and initExpression(decl) != null) return out.writeAll(namespace.file.path);
    }
    try writeNodeLocation(out, decl.file, decl.node);
}

fn writeNodeLocation(out: *Writer, file: *const File, node: Node.Index) Writer.Error!void {
    const start = file.tree.tokenStart(file.tree.firstToken(node));
    try out.print("{s}:{d}", .{ file.path, mem.countScalar(u8, file.tree.source[0..start], '\n') + 1 });
}

/// Writes a declaration on one line, without the body of a function or container.
pub fn writeSignature(out: *Writer, decl: *const Decl) Writer.Error!void {
    const tree = &decl.file.tree;
    var fn_buffer: [1]Node.Index = undefined;
    if (tree.fullFnProto(&fn_buffer, decl.node)) |function| {
        return writeOneLine(out, tree.getNodeSource(function.ast.proto_node));
    }
    const source = tree.getNodeSource(decl.node);
    if (initExpression(decl)) |init| {
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, init) != null) {
            const start = tree.tokenStart(tree.firstToken(decl.node));
            const brace = tree.tokenStart(containerBrace(tree, init));
            return writeOneLine(out, mem.trimEnd(u8, tree.source[start..brace], " "));
        }
    }
    const max_value_bytes = 160;
    if (source.len <= max_value_bytes) return writeOneLine(out, source);
    try writeOneLine(out, @import("langref.zig").truncateUtf8(source, max_value_bytes));
    try out.writeAll(" ...");
}

/// Like `writeSignature`, but for the alias of a function it writes how to call it: the
/// signature of the function, with the name of the alias.
pub fn writeUsage(out: *Writer, decl: *const Decl) Writer.Error!void {
    const target = decl.target.?;
    const tree = &target.file.tree;
    var fn_buffer: [1]Node.Index = undefined;
    const function = tree.fullFnProto(&fn_buffer, target.node) orelse return writeSignature(out, decl);
    const source = tree.getNodeSource(function.ast.proto_node);
    const name_token = function.name_token.?;
    const name_start = tree.tokenStart(name_token) - tree.tokenStart(tree.firstToken(function.ast.proto_node));
    try writeOneLine(out, source[0..name_start]);
    try out.print(" {s}", .{decl.name});
    try writeOneLine(out, source[name_start + tree.tokenSlice(name_token).len ..]);
}

/// Joins the lines of `source` with spaces and drops the lines that are comments.
fn writeOneLine(out: *Writer, source: []const u8) Writer.Error!void {
    var lines = mem.tokenizeScalar(u8, source, '\n');
    var first = true;
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or mem.startsWith(u8, trimmed, "//")) continue;
        if (!first) try out.writeByte(' ');
        try out.writeAll(trimmed);
        first = false;
    }
}

/// Writes everything about a declaration: where it is, its documentation, and either
/// its source or, if it has members, a list of them.
pub fn writeDecl(out: *Writer, name: []const u8, decl: *const Decl) Writer.Error!void {
    const target = decl.target.?;
    try out.print("{s} ({s}, ", .{ name, kind(decl) });
    try writeLocation(out, target);
    try out.writeAll(")\n");
    if (target != decl) {
        try out.writeAll("Alias: ");
        try writeSignature(out, decl);
        try out.writeByte('\n');
    }
    if (decl.doc.len != 0) try out.print("\n{s}\n", .{decl.doc});
    if (decl.condition) |condition| {
        try out.writeAll("\nThe value depends on a compile-time condition. If it is a type, its members are not listed here.\n");
        if (condition != target) {
            try out.writeAll("The condition is at ");
            try writeLocation(out, condition);
            try out.writeAll(": ");
            try writeSignature(out, condition);
            try out.writeByte('\n');
        }
    }

    const namespace = decl.namespace orelse {
        try out.writeByte('\n');
        try writeSource(out, &target.file.tree, target.node);
        return out.writeByte('\n');
    };

    try out.writeByte('\n');
    try writeSignature(out, target);
    try out.writeByte('\n');
    if (typeFunctionResult(target)) |result| {
        const tree = &target.file.tree;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, result) == null) {
            try out.writeAll("Returns: ");
            try writeOneLine(out, tree.getNodeSource(result));
            try out.writeByte('\n');
        }
    }
    try writeMembers(out, namespace);
}

/// Less than `show` prints, so that the public members of an enum with thousands of
/// tags still fit.
const max_field_bytes = 35_000;

fn writeMembers(out: *Writer, namespace: *const Namespace) Writer.Error!void {
    const tree = &namespace.file.tree;
    var buffer: [2]Node.Index = undefined;
    var has_fields = false;
    var fields_start: usize = 0;
    var hidden_fields: usize = 0;
    for (containerMembers(tree, &buffer, namespace.node)) |member| {
        if (tree.fullContainerField(member) == null) continue;
        const start = tree.tokenStart(firstDocToken(tree, member));
        // Fields have no declarations between them, so this is the size of those before.
        if (!has_fields) fields_start = start;
        if (start - fields_start > max_field_bytes) {
            hidden_fields += 1;
            continue;
        }
        if (!has_fields) try out.writeAll("\nFields:\n");
        has_fields = true;
        try writeFieldSource(out, tree, member, "    ");
        try out.writeAll(",\n");
    }

    if (hidden_fields != 0) {
        try out.print("    {d} more fields are not shown. Use show with the full name of a field.\n", .{hidden_fields});
    }

    var has_members = false;
    for (namespace.members.values()) |member| {
        if (!member.is_pub) continue;
        if (!has_members) try out.writeAll("\nPublic members:\n");
        has_members = true;
        try out.writeAll("    ");
        try writeUsage(out, member);
        const summary = firstLine(member.doc);
        if (summary.len != 0) try out.print("  // {s}", .{summary});
        try out.writeByte('\n');
    }
}

/// Writes the doc comment and the source of a field.
fn writeFieldSource(out: *Writer, tree: *const Ast, field: Node.Index, indent: []const u8) Writer.Error!void {
    var token = firstDocToken(tree, field);
    while (tree.tokenTag(token) == .doc_comment) : (token += 1) {
        try out.print("{s}{s}\n", .{ indent, mem.trimEnd(u8, tree.tokenSlice(token), "\r") });
    }
    try out.writeAll(indent);
    try writeSource(out, tree, field);
}

/// If the part of a name that was not found is a field, writes that field. Fields are
/// not declarations, so the index has no entries for them.
pub fn writeField(out: *Writer, found: Lookup) Writer.Error!bool {
    const decl = found.decl orelse return false;
    const namespace = decl.namespace orelse return false;
    const name, const rest = mem.cutScalar(u8, found.missing, '.') orelse .{ found.missing, "" };
    const field = findField(namespace, name) orelse return false;
    try out.print("{s}.{s} (field, ", .{ found.name, name });
    try writeNodeLocation(out, namespace.file, field);
    try out.writeAll(")\n\n");
    try writeFieldSource(out, &namespace.file.tree, field, "");
    try out.writeByte('\n');
    if (rest.len != 0) try out.print("\n\"{s}\" was not looked up, because it depends on the type of the field.\n", .{rest});
    return true;
}

fn findField(namespace: *const Namespace, name: []const u8) ?Node.Index {
    const tree = &namespace.file.tree;
    var buffer: [2]Node.Index = undefined;
    for (containerMembers(tree, &buffer, namespace.node)) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        // The parser cannot tell the enum tag `u8` from a tuple field of type `u8`.
        if (field.ast.tuple_like and
            (namespace.node == .root or tree.tokenTag(tree.nodeMainToken(namespace.node)) == .keyword_struct)) continue;
        if (mem.eql(u8, unquoted(tree.tokenSlice(field.ast.main_token)), unquoted(name))) return member;
    }
    return null;
}

/// `enum` for `@"enum"`.
fn unquoted(name: []const u8) []const u8 {
    const inner = mem.cutPrefix(u8, name, "@\"") orelse return name;
    return mem.trimEnd(u8, inner, "\"");
}

/// Writes the source of a node, moved left so that its first line has no indentation.
fn writeSource(out: *Writer, tree: *const Ast, node: Node.Index) Writer.Error!void {
    const source = tree.getNodeSource(node);
    const start = tree.tokenStart(tree.firstToken(node));
    const line_start = if (mem.findScalarLast(u8, tree.source[0..start], '\n')) |newline| newline + 1 else 0;
    const indent = tree.source[line_start..start];

    var lines = mem.splitScalar(u8, source, '\n');
    try out.writeAll(lines.first());
    while (lines.next()) |line| {
        try out.writeByte('\n');
        try out.writeAll(mem.cutPrefix(u8, line, indent) orelse line);
    }
}

pub fn firstLine(text: []const u8) []const u8 {
    return text[0 .. mem.findScalar(u8, text, '\n') orelse text.len];
}

/// A tiny standard library with the constructs that make the real one difficult.
pub const TestLoader = struct {
    const files: std.StaticStringMap([:0]const u8) = .initComptime(.{
        .{
            "std.zig",
            \\/// Deprecated; use `ArrayList`.
            \\pub const OldList = array_list.Aligned;
            \\/// A growable list.
            \\pub fn ArrayList(comptime T: type) type {
            \\    return array_list.Aligned(T, null);
            \\}
            \\pub const array_list = @import("array_list.zig");
            \\pub const Io = @import("Io.zig");
            \\pub const json = struct {
            \\    pub const Value = @import("json/dynamic.zig").Value;
            \\};
            \\pub const os = if (true) Io else json;
            \\pub const missing = @import("missing.zig");
            \\pub const loop = loop2;
            \\const loop2 = loop;
            \\const hidden = 1;
            \\/// Deprecated; use `Io.Reader`.
            \\pub const OldReader = @import("Io/Reader.zig");
            ,
        },
        .{
            "array_list.zig",
            \\const std = @import("std");
            \\const Renamed = Aligned;
            \\pub fn Bytes() type {
            \\    return Renamed(u8, null);
            \\}
            \\/// Sets the alignment.
            \\pub fn Aligned(comptime T: type, comptime alignment: ?u8) type {
            \\    if (alignment == 1) {
            \\        return Aligned(T, null);
            \\    }
            \\    return struct {
            \\        const Self = @This();
            \\        /// The contents.
            \\        items: []T,
            \\
            \\        /// Adds one item.
            \\        /// May allocate.
            \\        pub fn append(
            \\            self: *Self,
            \\            /// The new item.
            \\            item: T,
            \\        ) !void {
            \\            _ = .{ self, item };
            \\        }
            \\    };
            \\}
            ,
        },
        .{
            "Io.zig",
            \\//! Input and output.
            \\pub const Reader = @import("Io/Reader.zig");
            ,
        },
        .{
            "Io/Reader.zig",
            \\const Io = @import("../Io.zig");
            \\const std = @import("../std.zig");
            \\buffer: []u8,
            \\pub const Again = std.Io.Reader;
            \\pub fn read() void {}
            ,
        },
        .{
            "json/dynamic.zig",
            \\pub const Value = union(enum) {
            \\    //! Any JSON value.
            \\    null,
            \\    pub fn dump() void {}
            \\};
            ,
        },
    });

    pub fn read(_: TestLoader, _: Allocator, path: []const u8) Allocator.Error!?[:0]const u8 {
        return files.get(path);
    }
};

fn expectDecl(index: StdIndex, name: []const u8, expected: []const u8) !void {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeDecl(&out.writer, name, index.find(name) orelse return error.TestDeclNotFound);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "public names follow imports, aliases and generic types" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestLoader{});

    var names: std.ArrayList([]const u8) = .empty;
    for (index.entries) |entry| try names.append(arena.allocator(), entry.name);
    const expected = [_][]const u8{
        "std.OldList",         "std.ArrayList",        "std.array_list",         "std.Io",
        "std.json",            "std.os",               "std.missing",            "std.loop",
        "std.OldReader",
        // Members appear once, under the preferred name.
              "std.array_list.Bytes", "std.array_list.Aligned", "std.Io.Reader",
        "std.json.Value",      "std.ArrayList.append", "std.Io.Reader.Again",    "std.Io.Reader.read",
        "std.json.Value.dump",
    };
    try std.testing.expectEqual(expected.len, names.items.len);
    for (expected, names.items) |e, actual| try std.testing.expectEqualStrings(e, actual);

    // Lookup accepts every valid path to a declaration.
    const append = index.find("std.ArrayList.append").?;
    try std.testing.expectEqual(append, index.find("std.array_list.Aligned.append").?);
    try std.testing.expectEqual(append, index.find("std.OldList.append").?);
    try std.testing.expectEqual(append, index.find("std.array_list.Bytes.append").?);
    try std.testing.expect(index.find("std.Io.Reader.Again.Again.read") != null);
    for ([_][]const u8{ "std", "std.", "std.hidden", "std.nope", "std.loop.x", "std.os.Reader", "Io" }) |name| {
        try std.testing.expectEqual(null, index.find(name));
    }
}

test "writeDecl" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestLoader{});

    try expectDecl(index, "std.ArrayList",
        \\std.ArrayList (generic type, std.zig:4)
        \\
        \\A growable list.
        \\
        \\pub fn ArrayList(comptime T: type) type
        \\Returns: array_list.Aligned(T, null)
        \\
        \\Fields:
        \\    /// The contents.
        \\    items: []T,
        \\
        \\Public members:
        \\    pub fn append( self: *Self, item: T, ) !void  // Adds one item.
        \\
    );
    try expectDecl(index, "std.ArrayList.append",
        \\std.ArrayList.append (function, array_list.zig:18)
        \\
        \\Adds one item.
        \\May allocate.
        \\
        \\pub fn append(
        \\    self: *Self,
        \\    /// The new item.
        \\    item: T,
        \\) !void {
        \\    _ = .{ self, item };
        \\}
        \\
    );
    try expectDecl(index, "std.json.Value",
        \\std.json.Value (union, json/dynamic.zig:1)
        \\Alias: pub const Value = @import("json/dynamic.zig").Value
        \\
        \\Any JSON value.
        \\
        \\pub const Value = union(enum)
        \\
        \\Fields:
        \\    null,
        \\
        \\Public members:
        \\    pub fn dump() void
        \\
    );
    try expectDecl(index, "std.os",
        \\std.os (conditional const, std.zig:12)
        \\
        \\The value depends on a compile-time condition. If it is a type, its members are not listed here.
        \\
        \\pub const os = if (true) Io else json
        \\
    );
}

/// A library with only the files that one test needs.
pub const TestFiles = struct {
    files: []const struct { []const u8, [:0]const u8 },

    pub fn read(loader: TestFiles, _: Allocator, path: []const u8) Allocator.Error!?[:0]const u8 {
        for (loader.files) |file| if (mem.eql(u8, file[0], path)) return file[1];
        return null;
    }
};

test "a value that depends on a condition is marked, and so are its aliases" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{.{
        "std.zig",
        \\pub const system = if (true) struct {
        \\    pub const AF = u8;
        \\} else void;
        \\pub const AF = system.AF;
        \\pub const deep = system.a.b;
        \\pub const Again = AF;
        \\pub const State = system orelse void;
        \\const Mode = enum { fast };
        \\pub const mode = Mode.fast;
        \\pub const limit: usize = if (true) 1 else 2;
        \\pub const a = b.x;
        \\pub const b = a.y;
    }} });
    for ([_][]const u8{ "std.system", "std.AF", "std.deep", "std.Again", "std.State" }) |name| {
        try std.testing.expectEqualStrings("conditional const", kind(index.find(name).?));
    }
    for ([_][]const u8{ "std.mode", "std.limit", "std.a" }) |name| {
        try std.testing.expectEqualStrings("const", kind(index.find(name).?));
    }
    try expectDecl(index, "std.AF",
        \\std.AF (conditional const, std.zig:4)
        \\
        \\The value depends on a compile-time condition. If it is a type, its members are not listed here.
        \\The condition is at std.zig:1: pub const system = if (true) struct { pub const AF = u8; } else void
        \\
        \\pub const AF = system.AF
        \\
    );
}

test "lookup reports how far a name could be followed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestLoader{});

    const reader = index.lookup("std.Io.Reader.nope.x").?;
    try std.testing.expectEqual(index.find("std.Io.Reader").?, reader.decl.?);
    try std.testing.expectEqualStrings("std.Io.Reader", reader.name);
    try std.testing.expectEqualStrings("nope.x", reader.missing);
    const root = index.lookup("std.hidden").?;
    try std.testing.expectEqual(null, root.decl);
    try std.testing.expectEqualStrings("std", root.name);
    try std.testing.expectEqualStrings("", index.lookup("std.Io.Reader").?.missing);
    try std.testing.expectEqual(null, index.lookup("stdio.Reader"));
}

test "names of fields and members need no quotes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{.{
        "std.zig",
        \\pub const Type = union(enum) {
        \\    @"enum": u8,
        \\    pub const @"error" = 1;
        \\};
        \\pub const Pair = struct { u8, Type };
    }} });
    try std.testing.expect(index.find("std.Type.@\"error\"") != null);
    try std.testing.expectEqual(index.find("std.Type.@\"error\""), index.find("std.Type.error"));
    const namespace = index.find("std.Type").?.namespace.?;
    try std.testing.expect(findField(namespace, "enum") != null);
    try std.testing.expectEqual(findField(namespace, "enum"), findField(namespace, "@\"enum\""));
    // The fields of a tuple have no names, only types.
    try std.testing.expectEqual(null, findField(index.find("std.Pair").?.namespace.?, "u8"));
}

test "an alias of a function has the signature of the function" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{.{
        "std.zig",
        \\pub const start = impl.begin;
        \\pub const List = impl.List;
        \\pub const limit = impl.limit;
        \\pub const impl = struct {
        \\    pub inline fn begin(a: u8) void {
        \\        _ = a;
        \\    }
        \\    pub fn List(comptime T: type) type {
        \\        return struct { item: T };
        \\    }
        \\    pub const limit = 1;
        \\};
    }} });
    for ([_][2][]const u8{
        .{ "std.start", "pub inline fn start(a: u8) void" },
        .{ "std.List", "pub fn List(comptime T: type) type" },
        .{ "std.limit", "pub const limit = impl.limit" },
        .{ "std.impl.begin", "pub inline fn begin(a: u8) void" },
    }) |case| {
        var out: Writer.Allocating = .init(arena.allocator());
        try writeUsage(&out.writer, index.find(case[0]).?);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
    // `show` of the alias still says that it is one.
    try expectDecl(index, "std.start",
        \\std.start (function, std.zig:5)
        \\Alias: pub const start = impl.begin
        \\
        \\pub inline fn begin(a: u8) void {
        \\    _ = a;
        \\}
        \\
    );
}

test "members are listed under the generic type and not under a use of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{.{
        "std.zig",
        \\pub const HmacMd5 = Hmac(u8);
        \\pub const Strings = lists.Managed(u8);
        \\pub const Only = Private(u8);
        \\pub fn Hmac(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn update() void {}
        \\    };
        \\}
        \\fn Private(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn run() void {}
        \\    };
        \\}
        \\pub const lists = struct {
        \\    /// Deprecated.
        \\    pub fn Managed(comptime T: type) type {
        \\        return struct {
        \\            items: []T,
        \\            pub fn append() void {}
        \\        };
        \\    }
        \\};
    }} });
    for ([_][2][]const u8{
        .{ "std.HmacMd5.update", "std.Hmac.update" },
        .{ "std.Strings.append", "std.lists.Managed.append" },
        .{ "std.Only.run", "std.Only.run" },
    }) |case| {
        const decl = index.find(case[0]).?;
        const listed = for (index.entries) |entry| {
            if (entry.decl == decl) break entry.name;
        } else "nothing";
        try std.testing.expectEqualStrings(case[1], listed);
    }
}

test "the location of a file is the file and not its import" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{
        .{
            "std.zig",
            \\pub const Reader = @import("Io/Reader.zig");
            \\pub const Alias = Reader;
            \\pub const Nested = Reader.Nested;
            \\pub fn Generic() type {
            \\    return @import("Io/Reader.zig");
            \\}
            \\pub const missing = @import("missing.zig");
        },
        .{
            "Io/Reader.zig",
            \\pub const Self = @This();
            \\pub const Nested = struct {};
        },
    } });
    for ([_][2][]const u8{
        .{ "std.Reader", "Io/Reader.zig" },
        .{ "std.Alias", "Io/Reader.zig" },
        .{ "std.Reader.Self", "Io/Reader.zig" },
        .{ "std.Nested", "Io/Reader.zig:2" },
        .{ "std.Generic", "std.zig:4" },
        .{ "std.missing", "std.zig:7" },
    }) |case| {
        var out: Writer.Allocating = .init(arena.allocator());
        try writeLocation(&out.writer, index.find(case[0]).?.target.?);
        try std.testing.expectEqualStrings(case[1], out.written());
    }
}

test "@This, deprecated names, inherited doc comments and long values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestFiles{ .files = &.{
        .{
            "std.zig",
            \\pub fn List(comptime T: type) type {
            \\    return struct {
            \\        pub const Self = @This();
            \\        pub fn append(_: T) void {}
            \\    };
            \\}
            \\/// Deprecated; there is no other name.
            \\pub const old = @import("old.zig");
            \\pub const go = impl.go;
            \\const impl = struct {
            \\    /// Starts everything.
            \\    pub fn go() void {}
            \\};
            \\pub const long = "
            ++ @as([200]u8, @splat('x')) ++ "\";",
        },
        .{ "old.zig", "pub fn run() void {}" },
    } });

    const append = index.find("std.List.append").?;
    try std.testing.expectEqual(append, index.find("std.List.Self.append").?);

    const run = index.find("std.old.run").?;
    const listed = for (index.entries) |entry| {
        if (entry.decl == run) break entry.name;
    } else "nothing";
    try std.testing.expectEqualStrings("std.old.run", listed);

    try std.testing.expectEqualStrings("Starts everything.", index.find("std.go").?.doc);

    var out: Writer.Allocating = .init(arena.allocator());
    try writeSignature(&out.writer, index.find("std.long").?);
    try std.testing.expectEqualStrings("pub const long = \"" ++ @as([142]u8, @splat('x')) ++ " ...", out.written());
}

/// A library in which several declarations compete for the same query.
const SearchLoader = struct {
    const source =
        \\pub const list = struct {
        \\    pub const add = List.add;
        \\    pub const Reexport = names.Original;
        \\};
        \\pub const heap = struct {
        \\    pub const allocator = 1;
        \\    /// Deprecated; use the other one.
        \\    pub fn pageSize() void {}
        \\};
        \\pub const mem = struct {
        \\    pub const Allocator = struct {
        \\        pub fn alloc() void {}
        \\    };
        \\    pub fn splitScalar() void {}
        \\};
        \\pub const Deep = struct {
        \\    pub const List = struct {
        \\        pub fn insert() void {}
        \\    };
        \\};
        \\pub const BigList = struct {
        \\    pub fn append() void {}
        \\    pub fn addSlice() void {}
        \\};
        \\pub const List = struct {
        \\    pub fn append() void {}
        \\    pub fn add() void {}
        \\    /// Puts a string at a position.
        \\    pub fn insert() void {}
        \\};
        \\pub const process = struct {
        \\    pub fn pageSize() void {}
        \\};
        \\pub const names = struct {
        \\    pub fn Original() void {}
        \\    pub fn get() void {}
        \\    pub fn print() void {}
        \\    pub fn string() void {}
        \\    /// How to do it with a string, in a few words.
        \\    pub fn first() void {}
        \\    /// How to print a string to a file.
        \\    pub fn second() void {}
        \\    /// A string to print.
        \\    pub fn third() void {}
        \\};
        \\pub const File = struct {
        \\    pub fn stdout() void {}
        \\};
    ;

    pub fn read(_: SearchLoader, _: Allocator, path: []const u8) Allocator.Error!?[:0]const u8 {
        return if (mem.eql(u8, path, "std.zig")) source else null;
    }
};

fn expectBetter(index: StdIndex, query: []const u8, better: []const u8, worse: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const matches = try index.search(arena.allocator(), query, 100);
    try std.testing.expectEqualStrings(better, matches[0].entry.name);
    for (matches) |candidate| {
        if (mem.eql(u8, candidate.entry.name, worse)) return;
    }
    return error.TestCompetitorNotFound;
}

test "search order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), SearchLoader{});

    // In each case one rule decides, and without it the second name wins.
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        // A type wins over a value, in any case.
        .{ "allocator", "std.mem.Allocator", "std.heap.allocator" },
        // A current declaration wins over a deprecated one.
        .{ "pageSize", "std.process.pageSize", "std.heap.pageSize" },
        // A short name wins over a deep one.
        .{ "insert", "std.List.insert", "std.Deep.List.insert" },
        // A name that the query explains completely wins.
        .{ "add", "std.List.add", "std.BigList.addSlice" },
        .{ "List append", "std.List.append", "std.BigList.append" },
        // A rare word wins over a common one.
        .{ "split string", "std.mem.splitScalar", "std.names.string" },
        // Common words do not hide the name, and no word is required.
        .{ "how do I append to a List", "std.List.append", "std.names.first" },
        .{ "std.List(u8).append", "std.List.append", "std.BigList.append" },
        // The member wins over the type that contains the same letters.
        .{ "Allocator alloc", "std.mem.Allocator.alloc", "std.mem.Allocator" },
        // `std` is not a match for "stdout", although it is the start of it.
        .{ "print to stdout", "std.File.stdout", "std.names.print" },
        // A name that does not exist leads to a similar one through its parts.
        .{ "File.getStdOut", "std.File.stdout", "std.names.get" },
    };
    for (cases) |case| {
        errdefer std.debug.print("query: {s}\n", .{case[0]});
        try expectBetter(index, case[0], case[1], case[2]);
    }
}

test "search lists a declaration once, under the best name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), SearchLoader{});

    // The limit counts different declarations.
    const matches = try index.search(arena.allocator(), "List add", 2);
    try std.testing.expectEqual(2, matches.len);
    try std.testing.expectEqualStrings("std.List.add", matches[0].entry.name);
    try std.testing.expectEqualStrings("std.BigList.addSlice", matches[1].entry.name);
    // An alias is not hidden if the query asks for it.
    const alias = try index.search(arena.allocator(), "Reexport", 10);
    try std.testing.expectEqual(1, alias.len);
    try std.testing.expectEqualStrings("std.list.Reexport", alias[0].entry.name);
}

test "search finds names and doc comments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const index: StdIndex = try .build(arena.allocator(), TestLoader{});

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "append", "std.ArrayList.append" },
        .{ "ArrayList.append", "std.ArrayList.append" },
        .{ "arraylist", "std.ArrayList" },
        .{ "growable", "std.ArrayList" },
        .{ "array list", "std.ArrayList" },
        .{ "old list", "std.OldList" },
        .{ "reader zebra", "std.Io.Reader" },
    };
    for (cases) |case| {
        const matches = try index.search(arena.allocator(), case[0], 1);
        try std.testing.expectEqualStrings(case[1], matches[0].entry.name);
    }
    for ([_][]const u8{ "zebra", " . ", "_", "zebra_crossing" }) |query| {
        try std.testing.expectEqual(0, (try index.search(arena.allocator(), query, 5)).len);
    }
}

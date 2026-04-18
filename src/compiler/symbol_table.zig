const std = @import("std");
const Arena = std.heap.ArenaAllocator;
const ArrayList = std.ArrayList;
const StringHashMap = std.StringArrayHashMapUnmanaged;
const Allocator = std.mem.Allocator;

const Location = enum { global, local, register };

pub const Symbol = struct {
    offset: usize,
    location: Location,
};

pub const Resolved = struct {
    symbol: Symbol,
    depth: usize,
};

pub const Capture = struct {
    offset: usize,
    depth: usize,
};

pub const Scope = struct {
    table: StringHashMap(Symbol) = .empty,
    next_local_offset: usize = 0,
    captures: ArrayList(Capture) = .empty,
};

pub const SymbolTable = struct {
    arena: Arena,

    globals: StringHashMap(Symbol) = .empty,
    next_global_offset: usize = 0,

    scopes: ArrayList(Scope) = .empty,

    pub fn init(allocator: std.mem.Allocator) SymbolTable {
        return .{
            .arena = .init(allocator),
        };
    }

    pub fn deinit(self: *SymbolTable) void {
        self.arena.deinit();
    }

    pub fn enterScope(self: *SymbolTable) !void {
        try self.scopes.append(self.arena.allocator(), .{});
    }

    pub fn exitScope(self: *SymbolTable) void {
        _ = self.scopes.pop();
    }

    pub fn defineLocal(self: *SymbolTable, name: []const u8) !Symbol {
        const scope = &self.scopes.items[self.scopes.items.len - 1];

        const sym = Symbol{
            .offset = scope.next_local_offset,
            .location = .local,
        };

        scope.next_local_offset += 1;

        try scope.table.put(self.arena.allocator(), name, sym);
        return sym;
    }

    pub fn defineGlobal(self: *SymbolTable, name: []const u8) !Symbol {
        const sym = Symbol{
            .offset = self.next_global_offset,
            .location = .global,
        };

        self.next_global_offset += 1;

        try self.globals.put(self.arena.allocator(), name, sym);
        return sym;
    }

    pub fn resolve(self: *SymbolTable, name: []const u8) ?Resolved {
        var depth: usize = 0;

        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;

            const scope = &self.scopes.items[i];

            if (scope.table.get(name)) |sym| {
                return .{
                    .symbol = sym,
                    .depth = depth,
                };
            }

            depth += 1;
        }

        if (self.globals.get(name)) |sym| {
            return .{
                .symbol = sym,
                .depth = depth,
            };
        }

        return null;
    }

    pub fn addCapture(self: *SymbolTable, resolved: Resolved) !usize {
        const current = &self.scopes.items[self.scopes.items.len - 1];

        for (current.captures.items, 0..) |cap, i| {
            if (cap.offset == resolved.symbol.offset and cap.depth == resolved.depth) {
                return i;
            }
        }

        const index = current.captures.items.len;

        try current.captures.append(self.arena.allocator(), .{
            .offset = resolved.symbol.offset,
            .depth = resolved.depth,
        });

        return index;
    }
};

fn makeSymtab() SymbolTable {
    return SymbolTable.init(std.testing.allocator);
}

test "symbol table basic behavior" {
    var sym = makeSymtab();
    defer sym.deinit();

    // --- define and resolve local ---
    try sym.enterScope();
    _ = try sym.defineLocal("x");

    {
        const res = sym.resolve("x") orelse return error.TestFailed;
        try std.testing.expect(res.depth == 0);
        try std.testing.expect(res.symbol.location == .local);
        try std.testing.expect(res.symbol.offset == 0);
    }

    // --- nested scope resolution ---
    try sym.enterScope();

    {
        const res = sym.resolve("x") orelse return error.TestFailed;
        try std.testing.expect(res.depth == 1);
        try std.testing.expect(res.symbol.offset == 0);
    }

    // --- shadowing ---
    _ = try sym.defineLocal("x");

    {
        const res = sym.resolve("x") orelse return error.TestFailed;
        try std.testing.expect(res.depth == 0);
        try std.testing.expect(res.symbol.offset == 0); // inner x
    }

    // --- capture detection ---
    {
        // resolve outer x (after shadowing, need a new name)
        try sym.enterScope();
        _ = try sym.defineLocal("y");

        const res_outer = sym.resolve("x") orelse return error.TestFailed;
        try std.testing.expect(res_outer.depth >= 1);

        const cap_index = try sym.addCapture(res_outer);
        try std.testing.expect(cap_index == 0);

        const current = &sym.scopes.items[sym.scopes.items.len - 1];
        try std.testing.expect(current.captures.items.len == 1);

        const cap = current.captures.items[0];
        try std.testing.expect(cap.offset == res_outer.symbol.offset);
        try std.testing.expect(cap.depth == res_outer.depth);

        // --- capture deduplication ---
        const cap_index2 = try sym.addCapture(res_outer);
        try std.testing.expect(cap_index == cap_index2);
        try std.testing.expect(current.captures.items.len == 1);

        sym.exitScope();
    }

    // cleanup scopes
    sym.exitScope();
    sym.exitScope();
}

test "global definition and lookup" {
    var sym = makeSymtab();
    defer sym.deinit();

    _ = try sym.defineGlobal("g");

    const res = sym.resolve("g") orelse return error.TestFailed;

    try std.testing.expect(res.symbol.location == .global);
    try std.testing.expect(res.symbol.offset == 0);
}

test "resolve unknown symbol returns null" {
    var sym = makeSymtab();
    defer sym.deinit();

    try sym.enterScope();

    const res = sym.resolve("nope");
    try std.testing.expect(res == null);
}
